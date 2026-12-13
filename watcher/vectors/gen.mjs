// Writes rescue_ts.json: Rescue cipher and key-derivation vectors produced by Arcium's own
// TypeScript client (@arcium-hq/client 0.16.0, the code phones use to encrypt stops). The watcher's
// Rust port must reproduce every value (cargo test rescue_matches_ts_client).
//
//   cd watcher/vectors && npm ci && node gen.mjs
//
// Inputs come from a fixed SHA-256 counter stream, so rerunning gives the same file.
import { createHash } from "node:crypto";
import { writeFileSync } from "node:fs";
import { CURVE25519_BASE_FIELD, RescueCipher, RescuePrimeHash, x25519, deserializeLE } from "@arcium-hq/client";

const P = 2n ** 255n - 19n;
let counter = 0;
const bytes = (n) => {
  const out = [];
  while (out.length < n) {
    out.push(...createHash("sha256").update(`ion-watcher-vectors-v1/${counter++}`).digest());
  }
  return Uint8Array.from(out.slice(0, n));
};
const hex = (u8) => Buffer.from(u8).toString("hex");
const big = (n) => deserializeLE(bytes(n));

// Plaintext values that stress the field: 0, 1, u64 and u128 edges, p - 1, and random elements.
const edge = [0n, 1n, 2n ** 64n - 1n, 2n ** 64n, 2n ** 128n - 1n, P - 1n, P - 2n];
const value = (i) => (i < edge.length ? edge[i] : big(32) % P);

const kdf = [];
const cases = [];
for (let k = 0; k < 6; k++) {
  const priv = bytes(32);
  const peerPriv = bytes(32);
  const peerPub = x25519.getPublicKey(peerPriv);
  const shared = x25519.getSharedSecret(priv, peerPub);
  const cipher = new RescueCipher(shared);
  const key = cipher.cipher.desc.mode.key;
  kdf.push({ priv: hex(priv), peer_pub: hex(peerPub), shared: hex(shared), key: key.map(String) });

  // Lengths cross the 5-element block boundary: positions 5..11 use counter blocks 1 and 2.
  for (const len of [1, 2, 5, 6, 10, 12]) {
    const nonce = bytes(16);
    const plaintext = Array.from({ length: len }, (_, i) => (k === 0 ? value(i) : big(32) % P));
    const ciphertext = cipher.encrypt(plaintext, nonce).map((c) => hex(Uint8Array.from(c)));
    cases.push({ kdf: k, nonce: hex(nonce), plaintext: plaintext.map(String), ciphertext });
  }
}

// Rescue-Prime hash over messages of every length up to two absorb blocks plus one.
const hasher = new RescuePrimeHash(CURVE25519_BASE_FIELD);
const hashes = [];
for (let len = 0; len <= 15; len++) {
  const message = Array.from({ length: len }, () => big(32) % P);
  hashes.push({ message: message.map(String), digest: hasher.digest(message).map(String) });
}

const out = {
  source: "@arcium-hq/client 0.16.0 (RescueCipher, RescuePrimeHash, x25519)",
  note: "Field elements are decimal strings. Ciphertexts are 32-byte little-endian hex, as the client serializes them.",
  kdf,
  cases,
  hashes,
};
writeFileSync(new URL("./rescue_ts.json", import.meta.url), JSON.stringify(out, null, 1) + "\n");
console.log(`rescue_ts.json: ${kdf.length} keys, ${cases.length} cipher cases, ${hashes.length} hashes`);
