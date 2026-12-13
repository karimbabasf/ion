// Writes ../../IonTests/Vectors/stop_ts.json: StopData encrypted to the MXE by Arcium's own
// TypeScript client (@arcium-hq/client 0.16.0), the way relayer/src/ion.ts encryptForMxe does it,
// but with a fixed ephemeral key and nonce so Swift must reproduce every ciphertext byte.
//
//   (cd watcher/vectors && npm ci) && node ios/scripts/vectors/gen-stop.mjs
//
// The client is loaded from watcher/vectors/node_modules: relayer/src/ion.ts pulls in Anchor and
// web3.js, so stopValues is mirrored here (same order: key_id, coin, is_buy, above, reduce_only,
// trigger, size, cancel_key).
import { readFileSync, writeFileSync } from "node:fs";

const root = new URL("../../../", import.meta.url);
const arc = await import(new URL("watcher/vectors/node_modules/@arcium-hq/client/build/index.mjs", root));
const pcrs = JSON.parse(readFileSync(new URL("watcher/pcrs.json", root), "utf8"));

const hex = (u8) => Buffer.from(u8).toString("hex");
const u8 = (h) => Uint8Array.from(Buffer.from(h, "hex"));
const stopValues = (s) => [s.keyId, BigInt(s.coin), s.isBuy ? 1n : 0n, s.above ? 1n : 0n, s.reduceOnly ? 1n : 0n, s.trigger, s.size, s.cancelKey];

const u64max = 2n ** 64n - 1n;
const stops = [
  { keyId: 81985529216486895n, coin: 3, isBuy: false, above: false, reduceOnly: true, trigger: 9_650_000_000n, size: 150_000n, cancelKey: 0x0123456789abcdef0123456789abcdefn },
  { keyId: 1n, coin: 135, isBuy: true, above: true, reduceOnly: false, trigger: 1n, size: 1n, cancelKey: 0n },
  { keyId: u64max, coin: 255, isBuy: true, above: false, reduceOnly: true, trigger: u64max, size: u64max, cancelKey: 2n ** 128n - 1n },
];

const mxePub = u8(pcrs.mxe_x25519);
const cases = stops.map((s, i) => {
  const priv = new Uint8Array(32).fill(0x41 + i);
  // clientNonce(): 8 bytes in a 16-byte little-endian buffer, so below 2^64.
  const nonce = new Uint8Array(16);
  nonce.set(Uint8Array.from([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x80 + i]), 0);
  const shared = arc.x25519.getSharedSecret(priv, mxePub);
  const values = stopValues(s);
  const cts = new arc.RescueCipher(shared).encrypt(values, nonce).map((c) => hex(Uint8Array.from(c)));
  return {
    stop: { ...Object.fromEntries(Object.entries(s).map(([k, v]) => [k, typeof v === "bigint" ? String(v) : v])) },
    priv: hex(priv),
    pub: hex(arc.x25519.getPublicKey(priv)),
    mxe_pub: pcrs.mxe_x25519,
    shared: hex(shared),
    nonce: String(arc.deserializeLE(nonce)),
    values: values.map(String),
    ciphertexts: cts,
  };
});

const out = {
  source: "@arcium-hq/client 0.16.0 RescueCipher + x25519, encryptForMxe shape with a fixed key and nonce",
  note: "Integers are decimal strings; ciphertexts are 32-byte little-endian hex.",
  cases,
};
writeFileSync(new URL("ios/IonTests/Vectors/stop_ts.json", root), JSON.stringify(out, null, 1) + "\n");
console.log(`stop_ts.json: ${cases.length} stops`);
