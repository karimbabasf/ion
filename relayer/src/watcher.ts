// Watcher lifecycle on the relayer side: a new enclave key (hello or heartbeat) is attested,
// registered with `set_watcher`, given the seed (`store_secret` once, `seal_secret` every epoch)
// and every live stop (`reseal`). Heartbeats from the registered key keep the backstop off. Fire
// reports go to clients and the stop is retired.
import { createHash, randomBytes } from "node:crypto";
import type { Backstop } from "./backstop/index.ts";
import type { Chain } from "./chain.ts";
import type { Control, Fired, Heartbeat, Hello } from "./control.ts";
import { emit } from "./events.ts";
import { errText, record } from "./log.ts";
import { verifyAttestation, type StoreSecret } from "./attest.ts";

/** The program takes the offer's nonce as a u128 decimal; the enclave sends its 16 LE bytes in hex. */
const offerNonce = (o: StoreSecret) => BigInt("0x" + Buffer.from(o.nonce, "hex").reverse().toString("hex")).toString();

export class Watcher {
  readonly #chain: Chain;
  readonly #backstop: Backstop;
  control: Control | undefined;
  /** The key this relayer attested and registered in this process; heartbeats count only from it. */
  attestedKey: string | undefined;
  epoch = 0;
  lastDoc: string | undefined;
  lastPcr0: string | undefined;
  lastHb: Heartbeat | undefined;
  lastHbRecv = 0;
  #offsets: number[] = [];
  #onboarding: Promise<void> | undefined;
  #fired = new Set<string>();
  /** Stops whose retire_stop is in flight: never resealed to a new watcher meanwhile. */
  readonly pendingRetire = new Set<string>();
  #hello = new Map<string, Hello>();
  #latest: string | undefined;

  readonly #verify: typeof verifyAttestation;

  constructor(chain: Chain, backstop: Backstop, verify: typeof verifyAttestation = verifyAttestation) {
    this.#chain = chain;
    this.#backstop = backstop;
    this.#verify = verify;
  }

  /** Median of (relayer receive time - enclave hb.ts) over recent heartbeats: enclave to host clock. */
  /** Ids the watcher fired with an accepted order: the backstop and reseal skip them. */
  get firedIds(): ReadonlySet<string> { return this.#fired; }

  /** Ids a new watcher must not get: fired by the watcher, or being retired. */
  #skip(id: string): boolean { return this.#fired.has(id) || this.pendingRetire.has(id); }

  async retire(id: string): Promise<{ sig: string }> {
    this.pendingRetire.add(id);
    try { return await this.#chain.retireStop(id); } finally { this.pendingRetire.delete(id); }
  }

  get clockOffsetMs(): number | null {
    if (!this.#offsets.length) return null;
    const s = [...this.#offsets].sort((a, b) => a - b);
    return s[s.length >> 1];
  }

  hello(m: Hello): void {
    record("watcher_hello", { x25519: m.x25519, secret_state: m.secret_state, store_secret: !!m.store_secret });
    this.#hello.set(m.x25519, m);
    this.#latest = m.x25519;
    // The registered enclave re-offers its seed after a reset_secret: store and seal it again.
    if (m.x25519 === this.attestedKey && m.store_secret && !this.#onboarding) {
      this.#onboarding = this.#reseed(m)
        .catch((e) => record("reseed_error", { x25519: m.x25519, err: errText(e) }))
        .finally(() => { this.#onboarding = undefined; });
      return;
    }
    this.#maybeOnboard(m.x25519);
  }

  heartbeat(m: Heartbeat): void {
    const now = Date.now();
    this.lastHb = m;
    this.lastHbRecv = now;
    this.#offsets.push(now - m.ts);
    if (this.#offsets.length > 24) this.#offsets.shift();
    const ours = m.x25519 === this.attestedKey;
    emit("hb", { seq: m.seq, x25519: m.x25519, attested: ours, stops: m.ids ?? null, n_stops: m.stops, secret_state: m.secret_state, clock_offset_ms: this.clockOffsetMs });
    // Healthy means armed: the attested key with its seed in hand (secret_state "ready"). An
    // enclave that lost its seed cannot fire, so its heartbeats leave the backstop to take over.
    if (ours) {
      if (m.secret_state === "ready") this.#backstop.heartbeat();
      else this.#maybeSealSecret();
    } else this.#maybeOnboard(m.x25519);
  }

  #sealTriedAt = 0;

  /** A seed the admin stored after a reset (operator-only relayer): seal it to this epoch. */
  #maybeSealSecret(): void {
    if (this.#onboarding || Date.now() - this.#sealTriedAt < 15_000) return;
    this.#sealTriedAt = Date.now();
    this.#onboarding = (async () => {
      const st = await this.#chain.watcherState();
      if (st.x25519 !== this.attestedKey || st.secret !== "stored" || st.secretSealedEpoch === st.epoch) return;
      const ss = await this.#chain.sealSecret();
      record("secret_resealed", { x25519: st.x25519, epoch: st.epoch, sig: ss.callback_sig ?? "" });
    })()
      .catch((e) => record("seal_secret_error", { err: errText(e) }))
      .finally(() => { this.#onboarding = undefined; });
  }

  fired(m: Fired): void {
    record("watcher_fired", { id: m.id, ok: m.ok, oid: m.oid, err_kind: m.err_kind, recv_ms: m.recv_ms, sent_ms: m.sent_ms, ack_ms: m.ack_ms, recv_to_ack_us: m.recv_to_ack_us });
    emit("fired", { ...m, clock_offset_ms: this.clockOffsetMs });
    if (!m.ok || this.#fired.has(m.id)) return;
    this.#fired.add(m.id);
    this.retire(m.id)
      .then((r) => emit("retired", { id: m.id, sig: r.sig }))
      .catch((e) => record("retire_error", { id: m.id, err: errText(e) }));
  }

  disconnected(): void { emit("watcher", { connected: false }); }

  /** Closed stop accounts get no programSubscribe notification: tell the enclave to re-read. */
  refresh(reason: string): void {
    if (!this.control?.connected) return;
    this.control.request("refresh", {}, 5_000)
      .then(() => record("refresh_sent", { reason }))
      .catch((e) => record("refresh_error", { reason, err: errText(e) }));
  }

  /**
   * Attests the enclave with a fresh nonce and returns the store_secret offer its document binds in
   * user_data. The hello's copy is never stored: it passed through the host, which could swap in a
   * seed of its own (security review I5).
   */
  async #attestedOffer(x25519: string): Promise<{ offer: StoreSecret; doc: string }> {
    if (!this.control) throw new Error("no control channel");
    const nonce = randomBytes(32).toString("hex");
    const resp = await this.control.request<{ doc: string; store_secret?: StoreSecret }>("attest", { nonce });
    if (!resp.store_secret) throw new Error("the attested enclave offers no seed");
    const v = await this.#verify(resp.doc, nonce, x25519, resp.store_secret);
    if (v.publicKey !== x25519) throw new Error("attested public key differs from the enclave's key");
    return { offer: resp.store_secret, doc: resp.doc };
  }

  /** Stores an offer whose binding a verified document carries, and records both. */
  #storeOffer(x25519: string, offer: StoreSecret, doc: string) {
    // The document and the exact bytes stored: whoever audits the seed later checks one against the
    // other and against the store_secret transaction.
    record("secret_offer_attested", { x25519, attestation_sha256: createHash("sha256").update(Buffer.from(doc, "base64")).digest("hex"), doc, offer_pubkey: offer.pubkey, offer_nonce: offer.nonce, offer_cts: offer.cts });
    return this.#chain.storeSecret(offer.pubkey, offerNonce(offer), offer.cts);
  }

  async #reseed(m: Hello): Promise<void> {
    const st = await this.#chain.watcherState();
    if (st.secret !== "empty" || st.x25519 !== m.x25519) { record("reseed_skipped", { secret: st.secret }); return; }
    // Operator only: the admin stores the re-offered seed (scripts/admin.ts onboard); the
    // heartbeat path seals it once it is stored.
    if (!(await this.#chain.isAdmin())) { record("reseed_wait", { x25519: m.x25519, reason: "admin store_secret" }); return; }
    const t0 = Date.now();
    const { offer, doc } = await this.#attestedOffer(m.x25519);
    const store = await this.#storeOffer(m.x25519, offer, doc);
    const seal = await this.#chain.sealSecret();
    record("reseeded", { x25519: m.x25519, store_sig: store.callback_sig ?? "", seal_sig: seal.callback_sig ?? "", ms: Date.now() - t0 });
    emit("watcher", { reseeded: true, x25519: m.x25519 });
  }

  #failedAt = new Map<string, number>();

  #maybeOnboard(x25519: string): void {
    if (x25519 === this.attestedKey || this.#onboarding) return;
    // A key that just failed waits 15 s before the next try (heartbeats would retry every 5 s).
    if (Date.now() - (this.#failedAt.get(x25519) ?? 0) < 15_000) return;
    this.#onboarding = this.#onboard(x25519, this.#hello.get(x25519))
      .catch((e) => {
        // A dropped connection is not the key's fault: the reconnect's hello retries at once.
        if (!/disconnected/.test(errText(e))) this.#failedAt.set(x25519, Date.now());
        record("onboard_error", { x25519, err: errText(e) });
        emit("watcher", { onboarded: false, x25519, error: errText(e) });
      })
      .finally(() => {
        this.#onboarding = undefined;
        // A newer enclave may have said hello while this try ran: try it next.
        const next = this.#latest;
        if (next && next !== this.attestedKey) setTimeout(() => this.#maybeOnboard(next), 500).unref();
      });
  }

  #awaiting: string | undefined;

  /**
   * Operator-only relayer (staging, mainnet): the offline admin attests the enclave itself, then
   * runs set_watcher and store_secret (scripts/admin.ts onboard). This side waits until the chain
   * names the key with a stored seed, attests it again, and does the operator part: seal_secret
   * and reseal. Waiting is not a failure: every heartbeat looks again (two account reads).
   */
  async #onboardAsOperator(x25519: string, before: Awaited<ReturnType<Chain["watcherState"]>>): Promise<void> {
    if (!this.control) throw new Error("no control channel");
    if (before.x25519 !== x25519 || before.secret !== "stored") {
      if (this.#awaiting !== x25519) {
        this.#awaiting = x25519;
        record("onboard_wait", { x25519, reason: "admin", chain_x25519: before.x25519, secret: before.secret });
        emit("watcher", { onboarded: false, awaiting_admin: true, x25519 });
      }
      return;
    }
    const t0 = Date.now();
    const nonce = randomBytes(32).toString("hex");
    const resp = await this.control.request<{ doc: string }>("attest", { nonce });
    const v = await this.#verify(resp.doc, nonce, x25519);
    if (v.publicKey !== x25519) throw new Error("attested public key differs from the enclave's key");
    this.lastDoc = resp.doc;
    this.lastPcr0 = v.pcr0;
    this.epoch = before.epoch;
    const ss = before.secretSealedEpoch === before.epoch ? undefined : await this.#chain.sealSecret();
    const live = (await this.#chain.stops()).filter((s) => s.status === "live" && s.sealedEpoch !== before.epoch && !this.#skip(s.id)).map((s) => s.id);
    const rs = live.length ? await this.#chain.reseal(live) : [];
    this.attestedKey = x25519;
    this.#awaiting = undefined;
    const row = {
      x25519, epoch: this.epoch, pcr0: v.pcr0, mode: "operator", seal_secret_sig: ss?.callback_sig ?? "",
      live_resealed: live.length, reseal_sigs: rs.map((r) => r.callback_sig ?? ""), total_ms: Date.now() - t0,
    };
    record("watcher_onboarded", row);
    emit("watcher", { onboarded: true, ...row, live_ids: live });
    this.#backstop.heartbeat();
  }

  async #onboard(x25519: string, hello?: Hello): Promise<void> {
    if (!this.control) throw new Error("no control channel");
    const t0 = Date.now();
    const before = await this.#chain.watcherState();
    if (!(await this.#chain.isAdmin())) return this.#onboardAsOperator(x25519, before);
    // Fresh Secret: the enclave's hello carries the seed to store. A heartbeat can arrive first
    // (relayer restart); wait for the hello without counting it as a failure.
    if (before.secret === "empty" && !hello?.store_secret) { record("onboard_wait", { x25519, reason: "hello with store_secret" }); return; }
    if (before.secret !== "empty" && before.secret !== "stored") throw new Error(`Secret is ${before.secret}; run reset_secret`);
    const nonce = randomBytes(32).toString("hex");
    const resp = await this.control.request<{ doc: string; store_secret?: StoreSecret }>("attest", { nonce });
    // An empty Secret gets only the offer this document binds in user_data, checked before anything
    // reaches the chain (security review I5).
    const offer = before.secret === "empty" ? resp.store_secret : undefined;
    if (before.secret === "empty" && !offer) throw new Error("Secret is empty and the attested enclave offers no seed");
    const v = await this.#verify(resp.doc, nonce, x25519, offer);
    if (v.publicKey !== x25519) throw new Error("attested public key differs from the enclave's key");
    const tAttest = Date.now();
    const sha = createHash("sha256").update(Buffer.from(resp.doc, "base64")).digest("hex");
    this.lastDoc = resp.doc;
    this.lastPcr0 = v.pcr0;
    // Relayer restart with the enclave still up: the key is already registered and the seed is
    // sealed to this epoch. Adopt it and reseal only stops not sealed at this epoch.
    if (before.x25519 === x25519 && before.secret === "stored" && before.secretSealedEpoch === before.epoch) {
      this.epoch = before.epoch;
      const stale = (await this.#chain.stops()).filter((s) => s.status === "live" && s.sealedEpoch !== before.epoch && !this.#skip(s.id)).map((s) => s.id);
      if (stale.length) await this.#chain.reseal(stale);
      this.attestedKey = x25519;
      record("watcher_adopted", { x25519, epoch: this.epoch, pcr0: v.pcr0, attestation_sha256: sha, resealed: stale.length, total_ms: Date.now() - t0 });
      emit("watcher", { onboarded: true, adopted: true, x25519, epoch: this.epoch });
      this.#backstop.heartbeat();
      return;
    }
    const sw = await this.#chain.setWatcher(x25519, sha, v.pcr0);
    const st = await this.#chain.watcherState();
    this.epoch = st.epoch;
    const tSet = Date.now();
    if (st.secret === "empty") {
      if (!offer) throw new Error("Secret became empty during onboarding; the next hello retries");
      await this.#storeOffer(x25519, offer, resp.doc);
    } else if (st.secret !== "stored") {
      throw new Error(`Secret is ${st.secret}; run reset_secret`);
    }
    const ss = await this.#chain.sealSecret();
    const tSecret = Date.now();
    const live = (await this.#chain.liveStopIds()).filter((id) => !this.#skip(id));
    const rs = await this.#chain.reseal(live);
    this.attestedKey = x25519;
    const row = {
      x25519, epoch: this.epoch, pcr0: v.pcr0, attestation_sha256: sha, set_watcher_sig: sw.sig, seal_secret_sig: ss.callback_sig ?? "",
      live_resealed: live.length, reseal_sigs: rs.map((r) => r.callback_sig ?? ""),
      attest_ms: tAttest - t0, set_ms: tSet - tAttest, secret_ms: tSecret - tSet, reseal_ms: Date.now() - tSecret, total_ms: Date.now() - t0,
    };
    record("watcher_onboarded", row);
    emit("watcher", { onboarded: true, ...row, live_ids: live });
    this.#backstop.heartbeat();
  }
}
