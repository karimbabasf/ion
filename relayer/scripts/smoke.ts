// Devnet smoke test for every ion instruction. Appends one JSON line per step, with every
// signature, to program/results/smoke.jsonl, claims every computation's rent, and leaves the
// watcher fixture (one live stop and the Secret sealed to a published TEST key) in
// program/deploy.json.
//
//   node scripts/smoke.ts
//
// Steps: clean old stops; set_watcher(TEST key); add_stop x3; seal_stop + decrypt; reseal of 2
// (padded to 5) + decrypt both; cancel with a wrong then the right key; store_secret +
// seal_secret + decrypt; post_window from two real Pyth BTC updates, check (one fires, one
// does not), replayed window rejected; retire the fired stop; claim rent.
import os from "node:os";
import { createHash, randomBytes } from "node:crypto";
import * as arc from "@arcium-hq/client";
import type { PublicKey } from "@solana/web3.js";
import {
  appendResult,
  BN,
  COINS,
  encryptForMxe,
  fromLE,
  hermesLatest,
  hex,
  Ion,
  keychain,
  loadKeypair,
  PROGRAM_ID,
  SECRET_STATUS,
  sleep,
  STOP_STATUS,
  stopValues,
  writeDeployJson,
  type CallbackResult,
  type StopData,
} from "../src/ion.ts";

const WALLET = `${os.homedir()}/.config/solana/ion-g2.json`;
// smoke registers a TEST watcher key and stores a test seed in the write-once-per-reset Secret:
// never on a deployment a production watcher uses. Opt in per program id.
if (process.env.ION_ALLOW_SMOKE !== PROGRAM_ID.toBase58()) {
  console.error(`refusing: smoke.ts writes test keys and a test seed; set ION_ALLOW_SMOKE=${PROGRAM_ID.toBase58()} only for a throwaway deployment`);
  process.exit(2);
}
const payer = loadKeypair(WALLET);
const ion = new Ion(keychain("ion-solana-devnet-rpc"), payer);
const pythKey = keychain("ion-pyth-api-key");
const run = new Date().toISOString();
const me = payer.publicKey;
const WEIGHTS: Record<string, number> = {
  add_stop: 404_713_516,
  seal_to_watcher: 373_824_184,
  reseal_all: 637_085_640,
  check: 537_597_864,
  cancel_stop: 355_525_274,
  store_secret: 353_189_950,
  seal_secret: 353_189_950,
};

type Comp = { step: string; circuit: string; offset: InstanceType<typeof BN>; cb: CallbackResult; extra_rent: number };
const comps: Comp[] = [];
let failures = 0;

function record(step: string, ok: boolean, data: Record<string, unknown>) {
  if (!ok) failures++;
  appendResult("smoke.jsonl", { run, step, ok, at: new Date().toISOString(), ...data });
  console.log(`${ok ? "ok  " : "FAIL"} ${step}`);
}

const cbSummary = (c: CallbackResult) => ({
  comp_offset: c.comp_offset,
  queue_sig: c.queue.sig,
  queue_fee: c.queue.fee,
  queue_cu: c.queue.cu,
  callback_sig: c.callback_sig,
  callback_err: c.callback_err,
  queue_to_callback_ms: c.queue_to_callback_ms,
  events: c.events.map((e) => ({ name: e.name, data: plain(e.data) })),
  logs: c.logs,
});

function plain(v: any): any {
  if (v === null || v === undefined) return v;
  if (typeof v === "bigint") return v.toString();
  if (BN.isBN(v)) return v.toString(10);
  if (v?.toBase58) return v.toBase58();
  if (v instanceof Uint8Array || Buffer.isBuffer(v)) return hex(v);
  if (Array.isArray(v)) return v.every((x) => typeof x === "number") && v.length >= 16 ? hex(v) : v.map(plain);
  if (typeof v === "object") return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, plain(x)]));
  return v;
}

const meta = (pubkey: PublicKey, isWritable = false) => ({ pubkey, isWritable, isSigner: false });

/** Queues one computation, waits for its callback, and remembers it for the rent claim. */
async function compute(
  step: string,
  circuit: string,
  build: (offset: InstanceType<typeof BN>, accts: ReturnType<Ion["queueAccounts"]>) => any,
  extraRent = 0,
): Promise<CallbackResult> {
  const q = await ion.queue(circuit, async (offset, accts) => build(offset, accts).instruction());
  const cb = await ion.awaitCallback(q);
  comps.push({ step, circuit, offset: q.offset, cb, extra_rent: extraRent });
  if (cb.callback_err || !cb.callback_sig) throw new Error(`${circuit} callback failed: ${JSON.stringify(cb.callback_err)} ${cb.logs.join(" | ")}`);
  return cb;
}

const ev = (c: CallbackResult, name: string) => c.events.filter((e) => e.name === name);
const sameStop = (a: StopData, b: StopData) =>
  a.keyId === b.keyId && a.coin === b.coin && a.isBuy === b.isBuy && a.above === b.above && a.reduceOnly === b.reduceOnly && a.trigger === b.trigger && a.size === b.size;
const stopJson = (s: StopData) => ({
  key_id: s.keyId.toString(),
  coin: s.coin,
  is_buy: s.isBuy,
  above: s.above,
  reduce_only: s.reduceOnly,
  trigger: s.trigger.toString(),
  size: s.size.toString(),
});
const rand64 = () => fromLE(randomBytes(8));
const rand128 = () => fromLE(randomBytes(16));

async function sendIx(builder: any) {
  return ion.send([await builder.instruction()], [], 200_000);
}

async function expectError(builder: any, code: string) {
  try {
    await ion.send([await builder.instruction()], [], 200_000);
    return { rejected: false, error: null };
  } catch (e: any) {
    const text = [String(e?.message ?? e), ...(e?.logs ?? []), ...(e?.transactionLogs ?? [])].join("\n");
    return { rejected: text.includes(code), error: (text.match(/Error Code: \w+|custom program error: 0x[0-9a-f]+/) ?? [text.slice(0, 160)])[0] };
  }
}

const balanceStart = await ion.connection.getBalance(me, "confirmed");
const mxePub = await ion.mxePublicKey();
const stopRent = await ion.connection.getMinimumBalanceForRentExemption(391);

try {
  // ---------------------------------------------------------------- 0. clean slate
  const old = await ion.connection.getProgramAccounts(PROGRAM_ID, { filters: [{ dataSize: 391 }] });
  const retired = [];
  for (const a of old) {
    const r = await sendIx(ion.program.methods.retireStop().accountsPartial({ operator: me, config: ion.configPda, stop: a.pubkey }));
    retired.push({ stop: a.pubkey.toBase58(), sig: r.sig });
  }
  const sec0 = await ion.secret();
  let reset = null;
  if (SECRET_STATUS[sec0.status] !== "empty") {
    reset = (await sendIx(ion.program.methods.resetSecret().accountsPartial({ admin: me, config: ion.configPda, secret: ion.secretPda }))).sig;
  }
  record("clean", true, { retired, reset_secret_sig: reset });

  // ---------------------------------------------------------------- set_watcher(TEST key)
  const testPriv = arc.x25519.utils.randomSecretKey();
  const testPub = arc.x25519.getPublicKey(testPriv);
  const attestation = createHash("sha256").update("ion-g2 smoke TEST key, no attestation").digest();
  const sw = await sendIx(
    ion.program.methods
      .setWatcher(Array.from(testPub), Array.from(attestation), Array(48).fill(0))
      .accountsPartial({ admin: me, config: ion.configPda }),
  );
  const epoch = (await ion.config()).watcherEpoch;
  record("set_watcher", true, { sig: sw.sig, epoch, test_x25519_pub: hex(testPub) });

  // ---------------------------------------------------------------- add_stop x3
  const btc = await hermesLatest(COINS[0].pythFeed, pythKey);
  const stops: { name: string; id: Buffer; data: StopData }[] = [
    // Fixture: a BTC long's stop far below the market; never fires in this run.
    { name: "S1", id: randomBytes(16), data: { keyId: rand64(), coin: 0, isBuy: false, above: false, reduceOnly: true, trigger: btc.priceE8 / 2n, size: 100_000n, cancelKey: rand128() } },
    // Fires in step 5: above 90% of the market.
    { name: "S2", id: randomBytes(16), data: { keyId: rand64(), coin: 0, isBuy: false, above: true, reduceOnly: true, trigger: (btc.priceE8 * 9n) / 10n, size: 200_000n, cancelKey: rand128() } },
    // Cancelled in step 3: an ETH buy.
    { name: "S3", id: randomBytes(16), data: { keyId: rand64(), coin: 1, isBuy: true, above: true, reduceOnly: false, trigger: 5_000n * 100_000_000n, size: 10_000_000n, cancelKey: rand128() } },
  ];
  const queued = [];
  for (const s of stops) {
    const enc = encryptForMxe(stopValues(s.data), mxePub);
    queued.push(
      await ion.queue("add_stop", async (offset, accts) =>
        ion.program.methods
          .addStop(offset, Array.from(s.id), enc.pub, enc.nonce, enc.cts)
          .accountsPartial({ operator: me, config: ion.configPda, stop: ion.stopPda(s.id), ...accts })
          .instruction(),
      ),
    );
  }
  const added = await Promise.all(queued.map((q) => ion.awaitCallback(q)));
  for (let i = 0; i < stops.length; i++) {
    comps.push({ step: "add_stop", circuit: "add_stop", offset: queued[i].offset, cb: added[i], extra_rent: stopRent });
  }
  for (let i = 0; i < stops.length; i++) {
    const st = await ion.stop(stops[i].id);
    const ok =
      !added[i].callback_err && ev(added[i], "StopStored").some((e) => hex(e.data.id) === hex(stops[i].id)) && STOP_STATUS[st?.status] === "live";
    record(`add_stop ${stops[i].name}`, ok, { stop_id: hex(stops[i].id), stop_pda: ion.stopPda(stops[i].id).toBase58(), status: STOP_STATUS[st?.status], ...cbSummary(added[i]) });
    if (!ok) throw new Error(`add_stop ${stops[i].name} failed`);
  }
  const [S1, S2, S3] = stops;

  // ---------------------------------------------------------------- 1. seal_stop + decrypt
  {
    const cb = await compute("seal_stop", "seal_to_watcher", (offset, accts) =>
      ion.program.methods.sealStop(offset).accountsPartial({ operator: me, config: ion.configPda, stop: ion.stopPda(S1.id), ...accts }),
    );
    const got = await ion.readSealedStop(S1.id, testPriv);
    const ok = ev(cb, "StopSealed").length === 1 && got.sealedIndex === 0 && got.sealedEpoch === epoch && sameStop(got.stop, S1.data);
    record("1 seal_stop S1 to TEST key, decrypt", ok, { decrypted: stopJson(got.stop), expected: stopJson(S1.data), sealed_index: got.sealedIndex, sealed_epoch: got.sealedEpoch, ...cbSummary(cb) });
  }

  // ---------------------------------------------------------------- 2. reseal 2 (padded to 5)
  {
    const cb = await compute("reseal", "reseal_all", (offset, accts) =>
      ion.program.methods
        .reseal(offset)
        .accountsPartial({ operator: me, config: ion.configPda, ...accts })
        .remainingAccounts([meta(ion.stopPda(S1.id)), meta(ion.stopPda(S2.id))]),
    );
    const g1 = await ion.readSealedStop(S1.id, testPriv);
    const g2 = await ion.readSealedStop(S2.id, testPriv);
    const ok = ev(cb, "StopSealed").length === 2 && g1.sealedIndex === 0 && g2.sealedIndex === 2 && sameStop(g1.stop, S1.data) && sameStop(g2.stop, S2.data);
    record("2 reseal S1,S2 (3 padded slots), decrypt both", ok, {
      s1: { sealed_index: g1.sealedIndex, decrypted: stopJson(g1.stop), matches: sameStop(g1.stop, S1.data) },
      s2: { sealed_index: g2.sealedIndex, decrypted: stopJson(g2.stop), matches: sameStop(g2.stop, S2.data) },
      ...cbSummary(cb),
    });
  }

  // ---------------------------------------------------------------- 3. cancel: wrong key, then right key
  {
    const cancel = (key: bigint) => {
      const enc = encryptForMxe([key], mxePub);
      return (offset: any, accts: any) =>
        ion.program.methods.cancelStop(offset, enc.pub, enc.nonce, enc.cts[0]).accountsPartial({ operator: me, config: ion.configPda, stop: ion.stopPda(S3.id), ...accts });
    };
    const bad = await compute("cancel_stop wrong key", "cancel_stop", cancel(S3.data.cancelKey ^ 1n));
    const after = await ion.stop(S3.id);
    const okBad = ev(bad, "CancelRejected").length === 1 && ev(bad, "StopCancelled").length === 0 && STOP_STATUS[after?.status] === "live";
    record("3a cancel_stop S3 wrong key", okBad, { status_after: STOP_STATUS[after?.status], ...cbSummary(bad) });
    const good = await compute("cancel_stop right key", "cancel_stop", cancel(S3.data.cancelKey));
    const gone = (await ion.connection.getAccountInfo(ion.stopPda(S3.id), "confirmed")) === null;
    const okGood = ev(good, "StopCancelled").length === 1 && gone;
    record("3b cancel_stop S3 right key", okGood, { account_closed: gone, ...cbSummary(good) });
  }

  // ---------------------------------------------------------------- 4. store_secret + seal_secret
  let seed: Buffer;
  {
    seed = randomBytes(32);
    const enc = encryptForMxe([fromLE(seed.subarray(0, 16)), fromLE(seed.subarray(16, 32))], mxePub);
    const st = await compute("store_secret", "store_secret", (offset, accts) =>
      ion.program.methods.storeSecret(offset, enc.pub, enc.nonce, enc.cts).accountsPartial({ admin: me, config: ion.configPda, secret: ion.secretPda, ...accts }),
    );
    const se = await compute("seal_secret", "seal_secret", (offset, accts) =>
      ion.program.methods.sealSecret(offset).accountsPartial({ operator: me, config: ion.configPda, secret: ion.secretPda, ...accts }),
    );
    const got = Buffer.from(await ion.readSealedSecret(testPriv));
    const sec = await ion.secret();
    const ok = ev(st, "SecretStored").length === 1 && ev(se, "SecretSealed").length === 1 && got.equals(seed) && sec.sealedEpoch === epoch;
    record("4 store_secret + seal_secret, decrypt seed", ok, { seed_matches: got.equals(seed), status: SECRET_STATUS[sec.status], sealed_epoch: sec.sealedEpoch, store: cbSummary(st), seal: cbSummary(se) });
  }

  // ---------------------------------------------------------------- 5. post_window + check + replay
  {
    const u1 = await hermesLatest(COINS[0].pythFeed, pythKey);
    let u2 = u1;
    for (let i = 0; i < 10 && u2.publishTime <= u1.publishTime; i++) {
      await sleep(2000);
      u2 = await hermesLatest(COINS[0].pythFeed, pythKey);
    }
    const [hi, lo] = u2.priceE8 >= u1.priceE8 ? [u2, u1] : [u1, u2];
    const pHi = await ion.postPythUpdate(hi.base64, COINS[0].pythFeed);
    const pLo = await ion.postPythUpdate(lo.base64, COINS[0].pythFeed);
    const pw = await sendIx(
      ion.program.methods
        .postWindow()
        .accountsPartial({ operator: me, config: ion.configPda, window: ion.windowPda })
        .remainingAccounts([meta(pHi.account), meta(pLo.account)]),
    );
    const w = await ion.window();
    const wOk = w.coins[0].high.toString() === hi.priceE8.toString() && w.coins[0].low.toString() === lo.priceE8.toString() && w.coins[1].high.toString() === "0";
    record("5a post_window BTC high/low (Pyth, Full)", wOk, {
      sig: pw.sig,
      round: w.round.toString(),
      high: { price_e8: hi.priceE8.toString(), publish_time: hi.publishTime, account: pHi.account.toBase58(), post_sigs: pHi.sigs },
      low: { price_e8: lo.priceE8.toString(), publish_time: lo.publishTime, account: pLo.account.toBase58(), post_sigs: pLo.sigs },
      s1_trigger_below: S1.data.trigger.toString(),
      s2_trigger_above: S2.data.trigger.toString(),
    });
    const cb = await compute("check", "check", (offset, accts) =>
      ion.program.methods
        .check(offset)
        .accountsPartial({ operator: me, config: ion.configPda, window: ion.windowPda, ...accts })
        .remainingAccounts([meta(ion.stopPda(S1.id)), meta(ion.stopPda(S2.id))]),
    );
    const fired = ev(cb, "StopsFired")[0]?.data;
    const ids = (fired?.ids ?? []).map((x: number[]) => hex(x));
    const s1 = await ion.stop(S1.id);
    const s2 = await ion.stop(S2.id);
    const ok = ids.length === 1 && ids[0] === hex(S2.id) && STOP_STATUS[s2?.status] === "fired" && STOP_STATUS[s1?.status] === "live";
    record("5b check S1,S2: only S2 fires", ok, { fired_ids: ids, expected: [hex(S2.id)], round: fired?.round?.toString(), s1_status: STOP_STATUS[s1?.status], s2_status: STOP_STATUS[s2?.status], ...cbSummary(cb) });
    const replay = await expectError(
      ion.program.methods
        .postWindow()
        .accountsPartial({ operator: me, config: ion.configPda, window: ion.windowPda })
        .remainingAccounts([meta(pHi.account), meta(pLo.account)]),
      "StalePrice",
    );
    record("5c replayed window rejected", replay.rejected, replay);
    const closeSigs = await ion.closePythAccounts([pHi.account, pLo.account]);
    record("5d close Pyth accounts", true, { sigs: closeSigs });
  }

  // ---------------------------------------------------------------- 6. retire the fired stop
  {
    const r = await ion.send(
      [await ion.program.methods.retireStop().accountsPartial({ operator: me, config: ion.configPda, stop: ion.stopPda(S2.id) }).instruction()],
      [],
      200_000,
    );
    const logs = (await ion.txResult(r.sig, true)).logs ?? [];
    const gone = (await ion.connection.getAccountInfo(ion.stopPda(S2.id), "confirmed")) === null;
    const ok = gone && ion.decodeEvents(logs).some((e) => e.name === "StopRetired" && hex(e.data.id) === hex(S2.id));
    record("6 retire_stop S2", ok, { sig: r.sig, account_closed: gone, payer_delta: r.payer_delta });
  }

  // ---------------------------------------------------------------- fixture
  {
    const cfg = await ion.config();
    const s1 = await ion.readSealedStop(S1.id, testPriv);
    writeDeployJson({
      fixture: {
        note: "Public TEST material for the watcher agent; the real watcher registers its own key (set_watcher) and the Secret must be reset before real use.",
        created_by_run: run,
        test_x25519_priv_hex: hex(testPriv),
        test_x25519_pub_hex: hex(testPub),
        watcher_epoch: cfg.watcherEpoch,
        stop_pda: ion.stopPda(S1.id).toBase58(),
        stop_id: hex(S1.id),
        sealed_index: s1.sealedIndex,
        expected_stop: stopJson(S1.data),
        expected_seed_hex: hex(seed),
        secret_pda: ion.secretPda.toBase58(),
      },
    });
    record("fixture", sameStop(s1.stop, S1.data) && s1.status === "live", { stop_pda: ion.stopPda(S1.id).toBase58(), watcher_epoch: cfg.watcherEpoch, live_stops: cfg.liveStops });
  }
} catch (e: any) {
  record("aborted", false, { error: String(e?.message ?? e).slice(0, 800), logs: (e?.logs ?? []).slice(-12) });
} finally {
  // ---------------------------------------------------------------- rent claims and cost
  const finished = comps.filter((c) => c.cb.rent_held > 0);
  let claims: Awaited<ReturnType<Ion["claimRent"]>> = [];
  try {
    claims = await ion.claimRent(finished.map((c) => c.offset));
  } catch (e: any) {
    record("claim_computation_rent", false, { error: String(e?.message ?? e).slice(0, 400) });
  }
  const claimFee = claims.reduce((a, c) => a + c.fee, 0);
  const share = finished.length ? claimFee / finished.length : 0;
  const per = comps.map((c) => {
    const arciumFee = 10_000 + Math.ceil(WEIGHTS[c.circuit] / 1_000_000);
    // Net = what the queue tx took, minus rent that comes back (computation account via the claim,
    // the stop account when it is closed later), plus this computation's share of the claim fees.
    const net = -c.cb.queue.payer_delta - c.cb.rent_held - c.extra_rent + share;
    return { step: c.step, circuit: c.circuit, comp_offset: c.offset.toString(), queue_payer_delta: c.cb.queue.payer_delta, rent_held: c.cb.rent_held, net_lamports: Math.round(net), expected_net: 5_000 + arciumFee + Math.round(share) };
  });
  const remaining = [];
  for (const c of comps) {
    const info = await ion.connection.getAccountInfo(arc.getComputationAccAddress(456, c.offset), "confirmed");
    if (info && info.lamports > 0) remaining.push(c.offset.toString());
  }
  const balanceEnd = await ion.connection.getBalance(me, "confirmed");
  record("claim_computation_rent", remaining.length === 0 && claims.reduce((a, c) => a + c.claims, 0) === finished.length, {
    claims,
    computations: comps.length,
    unclaimed: remaining,
    per_computation: per,
    run_spent_lamports: balanceStart - balanceEnd,
    balance_end_lamports: balanceEnd,
  });
  console.log(`${comps.length} computations, ${failures} failed checks, spent ${balanceStart - balanceEnd} lamports`);
  process.exit(failures ? 1 : 0);
}
