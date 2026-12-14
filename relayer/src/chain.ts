// The relayer's program calls on devnet, on top of the program agent's library (ion.ts): queue,
// wait for the callback, emit its events, then reclaim the computation rent. Storage gets ids,
// signatures and timings; never a ciphertext, a price or a size.
import { PublicKey, type Keypair } from "@solana/web3.js";
import { emit } from "./events.ts";
import { errText, record } from "./log.ts";
import { BN, Ion, PROGRAM_ID, SECRET_STATUS, STOP_STATUS, hex, sleep, type CallbackResult } from "./ion.ts";
import type { Windows } from "./backstop/index.ts";

type BNType = InstanceType<typeof BN>;

export const RESEAL_BATCH = 5;
export const CHECK_BATCH = 8;
/** Callback wait before a call answers with an error; then a background wait to claim the rent. */
export const CALLBACK_WAIT_MS = 240_000;
export const LATE_CALLBACK_MS = 900_000;

const unhex = (h: string, bytes: number): number[] => {
  const b = Buffer.from(h.replace(/^0x/, ""), "hex");
  if (b.length !== bytes) throw new Error(`expected ${bytes} bytes of hex`);
  return Array.from(b);
};
const idHex = (id: Uint8Array | number[]) => hex(id);
/** The Anchor coder names events in camelCase (stopStored); the design and events use PascalCase. */
const pascal = <T extends { name: string }>(e: T): T => ({ ...e, name: e.name.charAt(0).toUpperCase() + e.name.slice(1) });

/** Event payloads with byte arrays turned into hex and numbers into plain JSON. */
function plainEvent(e: { name: string; data: any }): Record<string, unknown> {
  const out: Record<string, unknown> = { name: e.name };
  for (const [k, v] of Object.entries(e.data ?? {})) {
    if (k === "ids") out.ids = (v as number[][]).map((x) => idHex(x));
    else if (Array.isArray(v)) out[k] = idHex(v as number[]);
    else if (v && typeof v === "object" && "toString" in v) out[k] = (v as { toString(): string }).toString();
    else out[k] = v as unknown;
  }
  return out;
}

export class Chain {
  readonly ion: Ion;
  /** Called for every decoded program event (after the SSE emit). */
  onEvent: ((e: Record<string, unknown>) => void) | undefined;
  #claims: BNType[] = [];
  #claimTimer: ReturnType<typeof setInterval>;

  constructor(rpcUrl: string, payer: Keypair) {
    this.ion = new Ion(rpcUrl, payer);
    this.#claimTimer = setInterval(() => void this.flushClaims(), 3_000);
  }

  get payer(): PublicKey { return this.ion.payer.publicKey; }

  stopPda(idHexStr: string): PublicKey { return this.ion.stopPda(Uint8Array.from(unhex(idHexStr, 16))); }

  /** Rent claims, batched up to 8 per transaction (G0: the claim decides the kill line). */
  async flushClaims(): Promise<void> {
    if (!this.#claims.length) return;
    const batch = this.#claims.splice(0, 8);
    try {
      const r = await this.ion.claimRent(batch);
      for (const c of r) record("rent_claimed", { sig: c.sig, claims: c.claims, payer_delta: c.payer_delta });
    } catch (e) {
      record("rent_claim_error", { claims: batch.length, err: errText(e) });
      this.#claims.push(...batch);
    }
  }

  /** Queue one computation, wait for its callback, emit its events, schedule the rent claim. */
  async compute(circuit: string, label: Record<string, string | number>, build: (offset: BNType, accts: any) => Promise<any>): Promise<CallbackResult> {
    const t0 = Date.now();
    const q = await this.ion.queue(circuit, build);
    record("queued", { circuit, ...label, sig: q.queue.sig, ms: Date.now() - t0 });
    const cb = await this.ion.awaitCallback(q, CALLBACK_WAIT_MS);
    if (cb.callback_err === "timeout") {
      // The cluster can still finalize it (devnet once took 125 s): keep watching so its rent is
      // claimed, but answer the caller now.
      this.ion.awaitCallback(q, LATE_CALLBACK_MS)
        .then((late) => {
          record("late_callback", { circuit, ...label, sig: late.callback_sig, queue_to_callback_ms: late.queue_to_callback_ms, ok: !late.callback_err });
          if (late.rent_held > 0) this.#claims.push(q.offset);
          // Its program events (a StopStored the caller gave up on) still reach clients.
          for (const e of late.events.map(pascal).map(plainEvent)) { emit("chain", e); this.onEvent?.(e); }
        })
        .catch((e) => record("late_callback_error", { circuit, err: errText(e) }));
    }
    cb.events = cb.events.map(pascal);
    if (cb.rent_held > 0) this.#claims.push(q.offset);
    const events = cb.events.map(plainEvent);
    record("callback", {
      circuit, ...label, sig: cb.callback_sig, queue_to_callback_ms: cb.queue_to_callback_ms,
      ok: !cb.callback_err, err: cb.callback_err ? errText(JSON.stringify(cb.callback_err)) : undefined,
      events: events.map((e) => String(e.name)),
    });
    for (const e of events) { emit("chain", e); this.onEvent?.(e); }
    if (cb.callback_err) throw new Error(`${circuit} callback: ${errText(JSON.stringify(cb.callback_err))}`);
    return cb;
  }

  /** A plain (non-queue) instruction, its events decoded from the confirmed logs. */
  async plain(name: string, label: Record<string, string | number>, ix: any): Promise<{ sig: string; events: Record<string, unknown>[] }> {
    const t0 = Date.now();
    const r = await this.ion.send([await ix.instruction()], [], 300_000);
    const full = await this.ion.txResult(r.sig, true);
    const events = this.ion.decodeEvents(full.logs ?? []).map(pascal).map(plainEvent);
    record("tx", { ix: name, ...label, sig: r.sig, ms: Date.now() - t0, fee: r.fee });
    for (const e of events) { emit("chain", e); this.onEvent?.(e); }
    return { sig: r.sig, events };
  }

  // -------------------------------------------------------------- stops

  async addStop(id: string, pubkey: string, nonce: string, cts: string[]): Promise<CallbackResult> {
    if (cts.length !== 8) throw new Error("add_stop needs 8 ciphertexts");
    if (BigInt(nonce) >= 1n << 64n) throw new Error("client nonces must stay below 2^64");
    return this.compute("add_stop", { id }, (offset, accts) =>
      this.ion.program.methods
        .addStop(offset, unhex(id, 16), unhex(pubkey, 32), new BN(nonce), cts.map((c) => unhex(c, 32)))
        .accountsPartial({ operator: this.payer, config: this.ion.configPda, ...accts })
        .instruction());
  }

  async sealStop(id: string): Promise<CallbackResult> {
    return this.compute("seal_to_watcher", { id }, (offset, accts) =>
      this.ion.program.methods.sealStop(offset).accountsPartial({ operator: this.payer, config: this.ion.configPda, stop: this.stopPda(id), ...accts }).instruction());
  }

  async reseal(ids: string[]): Promise<CallbackResult[]> {
    const out = [];
    for (let i = 0; i < ids.length; i += RESEAL_BATCH) {
      const batch = ids.slice(i, i + RESEAL_BATCH);
      out.push(await this.compute("reseal_all", { stops: batch.length }, (offset, accts) =>
        this.ion.program.methods.reseal(offset).accountsPartial({ operator: this.payer, config: this.ion.configPda, ...accts })
          .remainingAccounts(batch.map((id) => ({ pubkey: this.stopPda(id), isSigner: false, isWritable: false })))
          .instruction()));
    }
    return out;
  }

  async cancelStop(id: string, pubkey: string, nonce: string, ct: string): Promise<CallbackResult> {
    if (BigInt(nonce) >= 1n << 64n) throw new Error("client nonces must stay below 2^64");
    return this.compute("cancel_stop", { id }, (offset, accts) =>
      this.ion.program.methods.cancelStop(offset, unhex(pubkey, 32), new BN(nonce), unhex(ct, 32))
        .accountsPartial({ operator: this.payer, config: this.ion.configPda, stop: this.stopPda(id), ...accts }).instruction());
  }

  async retireStop(id: string) {
    return this.plain("retire_stop", { id }, this.ion.program.methods.retireStop().accountsPartial({ operator: this.payer, config: this.ion.configPda, stop: this.stopPda(id) }));
  }

  /** Every stop account the program owns, with status and seal epoch (no ciphertexts kept). */
  async stops(): Promise<Array<{ id: string; status: string; sealedEpoch: number; createdAt: number }>> {
    const all = await this.ion.program.account.stop.all();
    return all.map((a: any) => ({ id: idHex(a.account.id), status: STOP_STATUS[a.account.status], sealedEpoch: a.account.sealedEpoch, createdAt: Number(a.account.createdAt.toString()) }));
  }

  async liveStopIds(): Promise<string[]> {
    return (await this.stops()).filter((s) => s.status === "live").map((s) => s.id);
  }

  // -------------------------------------------------------------- watcher and secret

  async watcherState(): Promise<{ x25519: string; epoch: number; liveStops: number; secret: string; secretSealedEpoch: number }> {
    const [c, s] = await Promise.all([this.ion.config(), this.ion.secret()]);
    return { x25519: hex(c.watcherX25519), epoch: c.watcherEpoch, liveStops: c.liveStops, secret: SECRET_STATUS[s.status], secretSealedEpoch: s.sealedEpoch };
  }

  /** True when this relayer's key holds the admin role (devnet). On staging and mainnet the admin
   * is an offline key: set_watcher, store_secret and reset_secret come from scripts/admin.ts. */
  async isAdmin(): Promise<boolean> {
    return (await this.ion.config()).admin.equals(this.payer);
  }

  async setWatcher(x25519: string, attestationSha256: string, pcr0: string) {
    return this.plain("set_watcher", {}, this.ion.program.methods
      .setWatcher(unhex(x25519, 32), unhex(attestationSha256, 32), unhex(pcr0, 48)).accountsPartial({ admin: this.payer, config: this.ion.configPda }));
  }

  async setRoles(admin: PublicKey, operator: PublicKey) {
    return this.plain("set_roles", {}, this.ion.program.methods.setRoles(admin, operator).accountsPartial({ admin: this.payer, config: this.ion.configPda }));
  }

  async resetSecret() {
    return this.plain("reset_secret", {}, this.ion.program.methods.resetSecret().accountsPartial({ admin: this.payer, config: this.ion.configPda, secret: this.ion.secretPda }));
  }

  async storeSecret(pubkey: string, nonce: string, cts: string[]): Promise<CallbackResult> {
    if (BigInt(nonce) >= 1n << 64n) throw new Error("client nonces must stay below 2^64");
    return this.compute("store_secret", {}, (offset, accts) =>
      this.ion.program.methods.storeSecret(offset, unhex(pubkey, 32), new BN(nonce), cts.map((c) => unhex(c, 32)))
        .accountsPartial({ admin: this.payer, config: this.ion.configPda, secret: this.ion.secretPda, ...accts }).instruction());
  }

  async sealSecret(): Promise<CallbackResult> {
    return this.compute("seal_secret", {}, (offset, accts) =>
      this.ion.program.methods.sealSecret(offset).accountsPartial({ operator: this.payer, config: this.ion.configPda, secret: this.ion.secretPda, ...accts }).instruction());
  }

  // -------------------------------------------------------------- backstop check

  /**
   * Posts the window's Pyth updates (one PriceUpdateV2 per distinct payload, in parallel),
   * `post_window`, then `check` over every live stop in batches of 8, then closes the Pyth
   * accounts. Returns the fired ids.
   */
  async backstopCheck(windows: Windows, reason: string, skip: ReadonlySet<string> = new Set(), onPosted: () => void = () => {}): Promise<string[]> {
    const t0 = Date.now();
    // The program rejects a batch (WindowBeforeStop) unless every posted update is at or after
    // each stop's created_at: a stop is checked only against prices from its own lifetime.
    const oldest = Math.min(...windows.flatMap((w) => [w.high.publishTime, w.low.publishTime]));
    // Stops the watcher already fired (retire pending) are not checked again.
    const all = (await this.stops()).filter((s) => s.status === "live" && !skip.has(s.id));
    const live = all.filter((s) => s.createdAt <= oldest).map((s) => s.id);
    if (!live.length) { record("check_skipped", { reason, live: all.length, eligible: 0 }); return []; }
    const posted = new Map<string, Promise<{ account: PublicKey; sigs: string[] }>>();
    const post = (payload: string, feed: string) => {
      if (!posted.has(payload)) posted.set(payload, this.ion.postPythUpdate(payload, feed));
      return posted.get(payload)!;
    };
    const pairs = await Promise.all(windows.map(async (w) => [await post(w.high.payload, w.feed), await post(w.low.payload, w.feed)] as const));
    const tPosted = Date.now();
    const accounts = [...new Set([...posted.values()])];
    const fired: string[] = [];
    try {
      await this.plain("post_window", { reason, coins: windows.length }, this.ion.program.methods.postWindow()
        .accountsPartial({ operator: this.payer, config: this.ion.configPda, window: this.ion.windowPda })
        .remainingAccounts(pairs.flatMap(([h, l]) => [
          { pubkey: h.account, isSigner: false, isWritable: false },
          { pubkey: l.account, isSigner: false, isWritable: false },
        ])));
      onPosted();
      const tWindow = Date.now();
      for (let i = 0; i < live.length; i += CHECK_BATCH) {
        const batch = live.slice(i, i + CHECK_BATCH);
        const cb = await this.compute("check", { stops: batch.length }, (offset, accts) =>
          this.ion.program.methods.check(offset).accountsPartial({ operator: this.payer, config: this.ion.configPda, window: this.ion.windowPda, ...accts })
            .remainingAccounts(batch.map((id) => ({ pubkey: this.stopPda(id), isSigner: false, isWritable: false })))
            .instruction());
        for (const e of cb.events) if (e.name === "StopsFired") fired.push(...(e.data.ids as number[][]).map((x) => idHex(x)));
      }
      record("check_done", {
        reason, live: all.length, checked: live.length, fired: fired.length, posts: posted.size,
        post_ms: tPosted - t0, window_ms: tWindow - tPosted, total_ms: Date.now() - t0, fired_ids: fired,
      });
    } finally {
      const resolved = await Promise.all(accounts);
      this.ion.closePythAccounts(resolved.map((r) => r.account))
        .then((sigs) => record("pyth_closed", { accounts: resolved.length, txs: sigs.length }))
        .catch((e) => record("pyth_close_error", { err: errText(e) }));
    }
    return fired;
  }

  close(): void { clearInterval(this.#claimTimer); }
}

export { PROGRAM_ID, sleep };
