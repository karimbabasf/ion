// The relayer side of the enclave lifecycle against a fake enclave on TCP and a fake chain:
// attest -> set_watcher -> store_secret (empty Secret) -> seal_secret -> reseal; heartbeats from
// the registered key only; a fire report retires the stop once.
import { test } from "node:test";
import assert from "node:assert/strict";
import { connect } from "node:net";
import { Control } from "../src/control.ts";
import { Watcher } from "../src/watcher.ts";
import type { StoreSecret } from "../src/attest.ts";

// Loaded by URL, as src/attest.ts does, so the typecheck stays inside relayer/ and client/.
const { storeSecretBinding } = await import(new URL("../../watcher/verify/attestation.ts", import.meta.url).href);

const K1 = "11".repeat(32), K2 = "22".repeat(32);
const hex = (b: Uint8Array) => Buffer.from(b).toString("hex");
/** What store_secret receives for an offer: the nonce as the decimal of its 16 little-endian bytes. */
const asStored = (o: StoreSecret) => ({ ...o, nonce: BigInt("0x" + Buffer.from(o.nonce, "hex").reverse().toString("hex")).toString() });

/** A stand-in attestation document: the key and the user_data an enclave would sign into it. */
const fakeDoc = (pk: string, offer?: StoreSecret) => Buffer.from(JSON.stringify({ pk, ud: offer ? hex(storeSecretBinding(offer)) : null })).toString("base64");

/** A stand-in verifier that applies the real offer rule: with `offer`, user_data must bind it. */
const fakeVerify = (verified: string[] = []) => async (doc: string, nonce: string, _k: string, offer?: StoreSecret) => {
  verified.push(nonce);
  const d = JSON.parse(Buffer.from(doc, "base64").toString());
  if (offer && d.ud !== hex(storeSecretBinding(offer))) throw new Error("user_data mismatch");
  return { publicKey: d.pk, pcr0: "ab".repeat(48) };
};

/** An enclave's attest answer: the document, plus the offer it binds while one stands. */
const attestAnswer = (m: any, pk: string, offer?: StoreSecret) => ({ type: "resp", rid: m.rid, doc: fakeDoc(pk, offer), ...(offer ? { store_secret: offer } : {}) });

function fakeChain(isAdmin = true) {
  const calls: string[] = [];
  const st = { x25519: "00".repeat(32), epoch: 0, liveStops: 6, secret: "empty", secretSealedEpoch: 0 };
  const chain: any = {
    calls,
    st,
    isAdmin: async () => isAdmin,
    watcherState: async () => ({ ...st }),
    setWatcher: async (x: string) => { calls.push("set_watcher"); st.x25519 = x; st.epoch++; return { sig: "s1" }; },
    stored: [] as StoreSecret[],
    storeSecret: async (pubkey: string, nonce: string, cts: string[]) => { calls.push("store_secret"); chain.stored.push({ pubkey, nonce, cts }); st.secret = "stored"; return { callback_sig: "s2", events: [] }; },
    sealSecret: async () => { calls.push("seal_secret"); st.secretSealedEpoch = st.epoch; return { callback_sig: "s3", events: [] }; },
    liveStopIds: async () => ["aa", "bb", "cc", "dd", "ee", "ff"],
    stops: async () => ["aa", "bb"].map((id) => ({ id, status: "live", sealedEpoch: st.epoch })),
    reseal: async (ids: string[]) => { calls.push(`reseal:${ids.length}`); return [{ callback_sig: "r1" }, { callback_sig: "r2" }]; },
    retireStop: async (id: string) => { calls.push(`retire:${id}`); return { sig: "rt" }; },
    resetSecret: () => { st.secret = "empty"; },
  };
  return chain;
}

function fakeBackstop() { const b: any = { beats: 0, heartbeat() { b.beats++; } }; return b; }

async function enclave(port: number, onMsg: (m: any, send: (o: object) => void) => void) {
  const sock = connect(port, "127.0.0.1");
  await new Promise<void>((r) => sock.once("connect", () => r()));
  const send = (o: object) => sock.write(JSON.stringify(o) + "\n");
  let buf = "";
  sock.setEncoding("utf8");
  sock.on("data", (c: string) => { buf += c; let i; while ((i = buf.indexOf("\n")) >= 0) { const l = buf.slice(0, i); buf = buf.slice(i + 1); onMsg(JSON.parse(l), send); } });
  return { send, sock };
}

const until = async (f: () => boolean, ms = 3000) => { const t = Date.now(); while (!f()) { if (Date.now() - t > ms) throw new Error("timeout"); await new Promise((r) => setTimeout(r, 10)); } };

test("new enclave: attest, register, store and seal the seed, reseal every live stop", async () => {
  const chain = fakeChain(), backstop = fakeBackstop();
  const verified: string[] = [];
  const w = new Watcher(chain, backstop, fakeVerify(verified));
  const port = 17000 + Math.floor(Math.random() * 1000);
  w.control = new Control({ hello: (m) => w.hello(m), heartbeat: (m) => w.heartbeat(m), fired: (m) => w.fired(m), disconnected: () => w.disconnected() });
  await w.control.listen(port);
  try {
  let offer: StoreSecret | undefined = { pubkey: "33".repeat(32), nonce: "05".padEnd(32, "0"), cts: ["44".repeat(32), "55".repeat(32)] };
  const e = await enclave(port, (m, send) => {
    if (m.type === "attest") send(attestAnswer(m, K1, offer));
    if (m.type === "refresh") send({ type: "resp", rid: m.rid, ok: true });
  });
  e.send({ type: "hb", seq: 0, ts: Date.now(), x25519: K1, stops: 0, ids: [], secret_state: "empty" });
  await new Promise((r) => setTimeout(r, 50));
  assert.equal(backstop.beats, 0, "a heartbeat from an unregistered key does not count");
  await new Promise((r) => setTimeout(r, 50));
  e.send({ type: "hello", x25519: K1, secret_state: "empty", store_secret: offer });
  await until(() => w.attestedKey === K1);
  assert.deepEqual(chain.calls, ["set_watcher", "store_secret", "seal_secret", "reseal:6"]);
  assert.equal(verified.length, 1, "the heartbeat before the hello waits without attesting or sending anything");
  assert.match(verified[0], /^[0-9a-f]{64}$/);
  assert.deepEqual(chain.stored, [asStored(offer)]);
  offer = undefined;
  const beats = backstop.beats;
  e.send({ type: "hb", seq: 1, ts: Date.now(), x25519: K1, stops: 1, ids: ["aa"], secret_state: "awaiting_seal" });
  e.send({ type: "hb", seq: 2, ts: Date.now(), x25519: K1, stops: 1, ids: ["aa"], secret_state: "ready" });
  await until(() => backstop.beats === beats + 1);
  await new Promise((r) => setTimeout(r, 50));
  assert.equal(backstop.beats, beats + 1, "a heartbeat without a ready seed does not count as healthy");
  e.send({ type: "fired", id: "aa", recv_ms: 1, sent_ms: 2, ack_ms: 3, recv_to_ack_us: 2000, ok: true, oid: 9 });
  e.send({ type: "fired", id: "aa", recv_ms: 1, sent_ms: 2, ack_ms: 3, recv_to_ack_us: 2000, ok: true, oid: 9 });
  e.send({ type: "fired", id: "bb", recv_ms: 1, sent_ms: 2, ack_ms: 3, recv_to_ack_us: 2000, ok: false, err_kind: "rejected" });
  await until(() => chain.calls.includes("retire:aa"));
  // A refresh request reaches the enclave and its answer resolves.
  w.refresh("StopRetired");
  // After a reset_secret the registered enclave re-offers its seed: stored and sealed again.
  chain.calls.length = 0;
  chain.resetSecret();
  offer = { pubkey: "33".repeat(32), nonce: "06".padEnd(32, "0"), cts: ["44".repeat(32), "55".repeat(32)] };
  // The host rewrites the re-offer it relays; the reseed stores the attested offer anyway.
  e.send({ type: "hello", x25519: K1, secret_state: "offered", store_secret: { ...offer, pubkey: "99".repeat(32) } });
  await until(() => chain.calls.includes("seal_secret"));
  assert.deepEqual(chain.calls, ["store_secret", "seal_secret"]);
  assert.deepEqual(chain.stored[1], asStored(offer));
  offer = undefined;
  chain.calls.length = 0;
  chain.calls.push("retire:aa");
  await new Promise((r) => setTimeout(r, 50));
  assert.equal(chain.calls.filter((c: string) => c.startsWith("retire")).length, 1, "retired once, failed fire not retired");
  // Restart: a new key in a heartbeat triggers onboarding with the stored seed (no store_secret).
  e.send({ type: "hb", seq: 0, ts: Date.now(), x25519: K2, stops: 0, ids: [], secret_state: "stored" });
  e.sock.destroy();
  const e2 = await enclave(port, (m, send) => { if (m.type === "attest") send(attestAnswer(m, K2)); });
  e2.send({ type: "hello", x25519: K2, secret_state: "stored" });
  await until(() => w.attestedKey === K2);
  // "aa" was fired by the old watcher: the new one never gets it.
  assert.deepEqual(chain.calls.slice(-3), ["set_watcher", "seal_secret", "reseal:5"]);
  assert.ok(w.firedIds.has("aa") && !w.firedIds.has("bb"), "only accepted fires are skipped");
  e2.sock.destroy();
  } finally { w.control.close(); }
});

test("operator-only relayer: never registers or stores; seals and reseals once the admin did", async () => {
  const chain = fakeChain(false), backstop = fakeBackstop();
  const verified: string[] = [];
  const w = new Watcher(chain, backstop, fakeVerify(verified));
  const port = 17000 + Math.floor(Math.random() * 1000);
  w.control = new Control({ hello: (m) => w.hello(m), heartbeat: (m) => w.heartbeat(m), fired: (m) => w.fired(m), disconnected: () => w.disconnected() });
  await w.control.listen(port);
  try {
    const offer: StoreSecret = { pubkey: "33".repeat(32), nonce: "05".padEnd(32, "0"), cts: ["44".repeat(32), "55".repeat(32)] };
    const e = await enclave(port, (m, send) => { if (m.type === "attest") send(attestAnswer(m, K1, offer)); });
    e.send({ type: "hello", x25519: K1, secret_state: "empty", store_secret: offer });
    e.send({ type: "hb", seq: 0, ts: Date.now(), x25519: K1, stops: 0, ids: [], secret_state: "offered" });
    await new Promise((r) => setTimeout(r, 100));
    assert.deepEqual(chain.calls, [], "no set_watcher and no store_secret from the operator key");
    assert.equal(verified.length, 0, "no attestation round while the chain does not name the key");
    assert.equal(w.attestedKey, undefined);
    // The admin (scripts/admin.ts onboard) registers the key and stores the attested seed.
    chain.st.x25519 = K1; chain.st.epoch = 1; chain.st.secret = "stored";
    chain.stops = async () => ["aa", "bb"].map((id) => ({ id, status: "live", sealedEpoch: 0 }));
    e.send({ type: "hb", seq: 1, ts: Date.now(), x25519: K1, stops: 0, ids: [], secret_state: "awaiting_seal" });
    await until(() => w.attestedKey === K1);
    assert.equal(verified.length, 1, "the relayer attests the key itself before sealing to it");
    assert.deepEqual(chain.calls, ["seal_secret", "reseal:2"]);
    assert.equal(chain.stored.length, 0);
    e.sock.destroy();
  } finally { w.control.close(); }
});

test("I5: only the offer the attested document binds is stored, never the copy the host relayed", async () => {
  const real: StoreSecret = { pubkey: "33".repeat(32), nonce: "05".padEnd(32, "0"), cts: ["44".repeat(32), "55".repeat(32)] };
  const swapped: StoreSecret = { pubkey: "66".repeat(32), nonce: "07".padEnd(32, "0"), cts: ["77".repeat(32), "88".repeat(32)] };
  for (const hostSwapsTheAnswerToo of [false, true]) {
    const chain = fakeChain(), backstop = fakeBackstop();
    const w = new Watcher(chain, backstop, fakeVerify());
    const port = 19000 + Math.floor(Math.random() * 1000);
    w.control = new Control({ hello: (m) => w.hello(m), heartbeat: (m) => w.heartbeat(m), fired: (m) => w.fired(m), disconnected: () => w.disconnected() });
    await w.control.listen(port);
    try {
      // The enclave binds its real offer; the host rewrites the hello it relays (and, in the second
      // round, the store_secret field of the attest answer as well; it cannot touch the document).
      const e = await enclave(port, (m, send) => {
        if (m.type === "attest") send(hostSwapsTheAnswerToo ? { ...attestAnswer(m, K1, real), store_secret: swapped } : attestAnswer(m, K1, real));
      });
      e.send({ type: "hello", x25519: K1, secret_state: "offered", store_secret: swapped });
      if (hostSwapsTheAnswerToo) {
        await new Promise((r) => setTimeout(r, 300));
        assert.deepEqual(chain.stored, [], "an offer the document does not bind is never stored");
        assert.deepEqual(chain.calls, [], "refused before set_watcher: nothing reaches the chain");
        assert.equal(w.attestedKey, undefined);
      } else {
        await until(() => w.attestedKey === K1);
        assert.deepEqual(chain.stored, [asStored(real)], "the attested offer, not the hello's");
      }
      e.sock.destroy();
    } finally { w.control.close(); }
  }
});

test("attested key mismatch is refused", async () => {
  const chain = fakeChain(), backstop = fakeBackstop();
  const w = new Watcher(chain, backstop, async () => ({ publicKey: K2, pcr0: "00".repeat(48) }));
  const port = 18000 + Math.floor(Math.random() * 1000);
  w.control = new Control({ hello: (m) => w.hello(m), heartbeat: (m) => w.heartbeat(m), fired: (m) => w.fired(m), disconnected: () => w.disconnected() });
  await w.control.listen(port);
  const e = await enclave(port, (m, send) => { if (m.type === "attest") send({ type: "resp", rid: m.rid, doc: "eA==" }); });
  e.send({ type: "hello", x25519: K1, secret_state: "stored" });
  await new Promise((r) => setTimeout(r, 200));
  assert.equal(w.attestedKey, undefined);
  assert.deepEqual(chain.calls, []);
  e.sock.destroy();
  w.control.close();
});
