// Client side of the watcher's trade_key request, with no npm dependencies. The phone (and the
// relayer's test client) asks the enclave for the agent address of a secret key_id without the
// relayer learning the key_id, then checks the attested answer before approving that address.
//
// Request: box = ChaCha20-Poly1305(key = HKDF-SHA256(X25519(client, watcher), salt "ion-trade-key-v1"),
//          nonce = box_nonce, plaintext = key_id_le8 || challenge16), sent as
//          {type: "trade_key", rid, client_pub, box_nonce, box} (hex fields).
// Answer:  {address, doc}: doc must verify (attestation.ts) with nonce = challenge,
//          public_key = the watcher's attested X25519 key, and
//          user_data = HKDF-SHA256(X25519(client, watcher), salt "ion-trade-key-v1",
//          info "user_data" || key_id_le8 || address20): keyed, so the relayer, which sees the
//          address and the document, cannot test key_id guesses against it.
//
//   node verify/trade-key.ts --self-test
import { createCipheriv, createPrivateKey, createPublicKey, diffieHellman, generateKeyPairSync, hkdfSync, randomBytes } from "node:crypto";
import type { KeyObject } from "node:crypto";
import { readFileSync } from "node:fs";
import { verifyAttestation } from "./attestation.ts";
import type { Pcrs } from "./attestation.ts";

const LABEL = Buffer.from("ion-trade-key-v1");
const b64url = (b: Uint8Array) => Buffer.from(b).toString("base64url");

function x25519Public(raw: Uint8Array): KeyObject {
  if (raw.length !== 32) throw new Error("x25519 key must be 32 bytes");
  return createPublicKey({ key: { kty: "OKP", crv: "X25519", x: b64url(raw) }, format: "jwk" });
}

/** A raw 32-byte X25519 private key, wrapped in its fixed PKCS#8 prefix (RFC 8410). */
function x25519Private(raw: Uint8Array): KeyObject {
  if (raw.length !== 32) throw new Error("x25519 key must be 32 bytes");
  const der = Buffer.concat([Buffer.from("302e020100300506032b656e04220420", "hex"), raw]);
  return createPrivateKey({ key: der, format: "der", type: "pkcs8" });
}

function rawPublic(k: KeyObject): Uint8Array {
  return Buffer.from(k.export({ format: "jwk" }).x as string, "base64url");
}

function keyIdLe(keyId: bigint): Buffer {
  const b = Buffer.alloc(8);
  b.writeBigUInt64LE(keyId);
  return b;
}

/** `shared` is X25519(client, watcher) of the request (buildRequest returns it). */
export function userData(shared: Uint8Array, keyId: bigint, address: Uint8Array): Uint8Array {
  const info = Buffer.concat([Buffer.from("user_data"), keyIdLe(keyId), address]);
  return new Uint8Array(hkdfSync("sha256", shared, LABEL, info, 32));
}

export type TradeKeyRequest = { type: "trade_key"; rid: string; client_pub: string; box_nonce: string; box: string };

/** Builds the request. Keep `challenge`, `keyId` and `shared` (secret) to check the answer. */
export function buildRequest(watcherPub: Uint8Array, keyId: bigint, opts: { clientPriv?: Uint8Array; boxNonce?: Uint8Array; challenge?: Uint8Array; rid?: string } = {}) {
  const client = opts.clientPriv ? x25519Private(opts.clientPriv) : generateKeyPairSync("x25519").privateKey;
  const shared = diffieHellman({ privateKey: client, publicKey: x25519Public(watcherPub) });
  if (shared.every((b) => b === 0)) throw new Error("watcher key is a low-order point");
  const key = Buffer.from(hkdfSync("sha256", shared, LABEL, Buffer.alloc(0), 32));
  const boxNonce = opts.boxNonce ?? randomBytes(12);
  const challenge = opts.challenge ?? randomBytes(16);
  const cipher = createCipheriv("chacha20-poly1305", key, boxNonce, { authTagLength: 16 });
  const sealed = Buffer.concat([cipher.update(Buffer.concat([keyIdLe(keyId), challenge])), cipher.final(), cipher.getAuthTag()]);
  const request: TradeKeyRequest = {
    type: "trade_key",
    rid: opts.rid ?? randomBytes(8).toString("hex"),
    client_pub: Buffer.from(rawPublic(createPublicKey(client))).toString("hex"),
    box_nonce: Buffer.from(boxNonce).toString("hex"),
    box: sealed.toString("hex"),
  };
  return { request, challenge: Uint8Array.from(challenge), keyId, shared: Uint8Array.from(shared) };
}

/** Checks the enclave's answer and returns the agent address to approve. Throws on any mismatch. */
export function checkResponse(
  resp: { address?: string; doc?: string; err?: string },
  ctx: { watcherPub: Uint8Array; keyId: bigint; challenge: Uint8Array; shared: Uint8Array; pcrs: Pcrs; maxAgeMs?: number },
): string {
  if (resp.err) throw new Error(`watcher error: ${resp.err}`);
  if (!resp.address || !/^0x[0-9a-f]{40}$/.test(resp.address)) throw new Error("address missing or not lowercase hex");
  if (!resp.doc) throw new Error("doc missing");
  const address = Buffer.from(resp.address.slice(2), "hex");
  verifyAttestation(Buffer.from(resp.doc, "base64"), {
    pcrs: ctx.pcrs,
    nonce: ctx.challenge,
    publicKey: ctx.watcherPub,
    userData: userData(ctx.shared, ctx.keyId, address),
    maxAgeMs: ctx.maxAgeMs ?? 300_000,
  });
  return resp.address;
}

function selfTest(dir: URL) {
  // The Rust side's vector (cargo test trade_key_box_vector writes the same values): the box built
  // here must be byte-identical, so the enclave opens what the phone seals.
  const v = JSON.parse(readFileSync(new URL("fixtures/trade-key-vector.json", dir), "utf8"));
  const h = (s: string) => Buffer.from(s, "hex");
  const { request, shared } = buildRequest(h(v.watcher_pub), BigInt(v.key_id), { clientPriv: h(v.client_priv), boxNonce: h(v.box_nonce), challenge: h(v.challenge), rid: "t" });
  if (request.box !== v.box) throw new Error(`box differs from the Rust vector:\n ts   ${request.box}\n rust ${v.box}`);
  if (request.client_pub !== v.client_pub) throw new Error("client_pub differs");
  console.log("pass: TS box is byte-identical to the Rust vector");
  if (Buffer.from(userData(shared, BigInt(v.key_id), h(v.address.slice(2)))).toString("hex") !== v.user_data) throw new Error("user_data differs");
  console.log("pass: user_data matches the Rust vector");

  // Binding checks against a real attestation document: it has no user_data and another nonce, so
  // a forged trade_key answer built from it must fail.
  const fx = JSON.parse(readFileSync(new URL("fixtures/attestation.json", dir), "utf8"));
  const pcrs = JSON.parse(readFileSync(new URL("../pcrs.json", dir), "utf8")).measurements;
  const ctx = { watcherPub: h(fx.x25519), keyId: 7n, challenge: h(fx.nonce).subarray(0, 16), shared: randomBytes(32), pcrs, maxAgeMs: Number.MAX_SAFE_INTEGER };
  for (const [what, resp] of [
    ["an attest document replayed as a trade_key answer", { address: "0x" + "11".repeat(20), doc: fx.doc_b64 }],
    ["an uppercase address", { address: "0x" + "AB".repeat(20), doc: fx.doc_b64 }],
    ["a watcher error", { err: "seed_not_ready" }],
  ] as const) {
    let failed = false;
    try {
      checkResponse(resp, ctx);
    } catch (e) {
      failed = true;
      console.log(`pass: rejects ${what} (${(e as Error).message})`);
    }
    if (!failed) throw new Error(`accepted ${what}`);
  }
  console.log("self-test passed");
}

if (import.meta.url === `file://${process.argv[1]}`) {
  try {
    if (process.argv.includes("--self-test")) selfTest(new URL(".", import.meta.url));
    else throw new Error("usage: --self-test (import buildRequest and checkResponse from this module)");
  } catch (e) {
    console.error(`FAIL: ${(e as Error).message}`);
    process.exit(1);
  }
}
