// Verifies an AWS Nitro Enclaves attestation document from the Ion watcher, with no npm
// dependencies: a small CBOR decoder, node:crypto X509Certificate for the chain, and ES384 over the
// COSE_Sign1 structure. The AWS Nitro root G1 certificate is pinned below; its SHA-256 fingerprint
// matches the value AWS publishes (docs.aws.amazon.com/enclaves/latest/user/verify-root.html):
// 64:1A:03:21:A3:E2:44:EF:E4:56:46:31:95:D6:06:31:7E:D7:CD:CC:3C:17:56:E0:98:93:F3:C6:8F:79:BB:5B.
//
//   node verify/attestation.ts --doc out.json [--pcrs watcher/pcrs.json] [--max-age-ms 300000]
//   node verify/attestation.ts --self-test
//
// out.json is what host/stub-relayer.mjs saves: {x25519, nonce, doc_b64}. Runs under Node's
// built-in type stripping (Node 23.6 or later), so the syntax is erasable TypeScript only.
import { X509Certificate, createHash, verify as verifySignature } from "node:crypto";
import { readFileSync } from "node:fs";

export const AWS_NITRO_ROOT_G1_PEM = `-----BEGIN CERTIFICATE-----
MIICETCCAZagAwIBAgIRAPkxdWgbkK/hHUbMtOTn+FYwCgYIKoZIzj0EAwMwSTEL
MAkGA1UEBhMCVVMxDzANBgNVBAoMBkFtYXpvbjEMMAoGA1UECwwDQVdTMRswGQYD
VQQDDBJhd3Mubml0cm8tZW5jbGF2ZXMwHhcNMTkxMDI4MTMyODA1WhcNNDkxMDI4
MTQyODA1WjBJMQswCQYDVQQGEwJVUzEPMA0GA1UECgwGQW1hem9uMQwwCgYDVQQL
DANBV1MxGzAZBgNVBAMMEmF3cy5uaXRyby1lbmNsYXZlczB2MBAGByqGSM49AgEG
BSuBBAAiA2IABPwCVOumCMHzaHDimtqQvkY4MpJzbolL//Zy2YlES1BR5TSksfbb
48C8WBoyt7F2Bw7eEtaaP+ohG2bnUs990d0JX28TcPQXCEPZ3BABIeTPYwEoCWZE
h8l5YoQwTcU/9KNCMEAwDwYDVR0TAQH/BAUwAwEB/zAdBgNVHQ4EFgQUkCW1DdkF
R+eWw5b6cp3PmanfS5YwDgYDVR0PAQH/BAQDAgGGMAoGCCqGSM49BAMDA2kAMGYC
MQCjfy+Rocm9Xue4YnwWmNJVA44fA0P5W2OpYow9OYCVRaEevL8uO1XYru5xtMPW
rfMCMQCi85sWBbJwKKXdS6BptQFuZbT73o/gBh1qUxl/nNr12UO8Yfwr6wPLb+6N
IwLz3/Y=
-----END CERTIFICATE-----`;
export const AWS_NITRO_ROOT_G1_SHA256 = "641a0321a3e244efe456463195d606317ed7cdcc3c1756e09893f3c68f79bb5b";

// ---- CBOR (RFC 8949): the subset NSM documents use, including indefinite-length items ----

type Cbor = number | bigint | Uint8Array | string | boolean | null | undefined | Cbor[] | Map<Cbor, Cbor> | Tagged;
type Tagged = { tag: number; value: Cbor };

export function cborDecode(buf: Uint8Array): Cbor {
  let at = 0;
  const need = (n: number) => {
    if (at + n > buf.length) throw new Error("cbor: truncated");
  };
  const uint = (info: number): number | bigint => {
    if (info < 24) return info;
    const width = info === 24 ? 1 : info === 25 ? 2 : info === 26 ? 4 : info === 27 ? 8 : 0;
    if (!width) throw new Error(`cbor: unsupported length encoding ${info}`);
    need(width);
    let v = 0n;
    for (let i = 0; i < width; i++) v = (v << 8n) | BigInt(buf[at + i]);
    at += width;
    return v <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(v) : v;
  };
  const len = (info: number): number => {
    const n = uint(info);
    if (typeof n !== "number") throw new Error("cbor: length too large");
    return n;
  };
  const item = (depth: number): Cbor => {
    if (depth > 16) throw new Error("cbor: nested too deep");
    need(1);
    const b = buf[at++];
    const major = b >> 5;
    const info = b & 31;
    switch (major) {
      case 0:
        return uint(info);
      case 1: {
        const n = uint(info);
        return typeof n === "number" ? -1 - n : -1n - n;
      }
      case 2:
      case 3: {
        let raw: Uint8Array;
        if (info === 31) {
          // Indefinite length: definite chunks of the same major type until the break byte.
          const chunks: Uint8Array[] = [];
          while (true) {
            need(1);
            if (buf[at] === 0xff) {
              at++;
              break;
            }
            const c = item(depth + 1);
            if (major === 2 && c instanceof Uint8Array) chunks.push(c);
            else if (major === 3 && typeof c === "string") chunks.push(new TextEncoder().encode(c));
            else throw new Error("cbor: bad string chunk");
          }
          raw = Uint8Array.from(Buffer.concat(chunks));
        } else {
          const n = len(info);
          need(n);
          raw = buf.slice(at, at + n);
          at += n;
        }
        return major === 2 ? raw : new TextDecoder("utf-8", { fatal: true }).decode(raw);
      }
      case 4: {
        const out: Cbor[] = [];
        const n = info === 31 ? Infinity : len(info);
        for (let i = 0; i < n; i++) {
          if (n === Infinity) {
            need(1);
            if (buf[at] === 0xff) {
              at++;
              break;
            }
          }
          out.push(item(depth + 1));
        }
        return out;
      }
      case 5: {
        const out = new Map<Cbor, Cbor>();
        const n = info === 31 ? Infinity : len(info);
        for (let i = 0; i < n; i++) {
          if (n === Infinity) {
            need(1);
            if (buf[at] === 0xff) {
              at++;
              break;
            }
          }
          const k = item(depth + 1);
          if (out.has(k)) throw new Error("cbor: duplicate map key");
          out.set(k, item(depth + 1));
        }
        return out;
      }
      case 6:
        return { tag: Number(uint(info)), value: item(depth + 1) };
      default:
        if (info === 20) return false;
        if (info === 21) return true;
        if (info === 22) return null;
        if (info === 23) return undefined;
        throw new Error(`cbor: unsupported simple value ${info}`);
    }
  };
  const v = item(0);
  if (at !== buf.length) throw new Error("cbor: trailing bytes");
  return v;
}

function cborHead(major: number, n: number): number[] {
  if (n < 24) return [(major << 5) | n];
  if (n < 0x100) return [(major << 5) | 24, n];
  if (n < 0x10000) return [(major << 5) | 25, n >> 8, n & 0xff];
  return [(major << 5) | 26, (n >>> 24) & 0xff, (n >>> 16) & 0xff, (n >>> 8) & 0xff, n & 0xff];
}

/** COSE Sig_structure for COSE_Sign1: ["Signature1", protected, external_aad = h'', payload]. */
export function sigStructure(protectedHeader: Uint8Array, payload: Uint8Array): Uint8Array {
  const ctx = new TextEncoder().encode("Signature1");
  const parts = [
    cborHead(4, 4),
    cborHead(3, ctx.length), Array.from(ctx),
    cborHead(2, protectedHeader.length), Array.from(protectedHeader),
    cborHead(2, 0),
    cborHead(2, payload.length), Array.from(payload),
  ];
  return Uint8Array.from(parts.flat());
}

// ---- verification ----

export type Pcrs = { PCR0: string; PCR1: string; PCR2: string };

export type Expect = {
  pcrs: Pcrs;
  nonce?: Uint8Array;
  publicKey?: Uint8Array;
  userData?: Uint8Array;
  /** Reject documents older (or newer) than this, against `now`. Omit for stored fixtures. */
  maxAgeMs?: number;
  now?: number;
};

export type Verified = {
  moduleId: string;
  timestamp: number;
  pcrs: Map<number, string>;
  publicKey: Uint8Array | null;
  userData: Uint8Array | null;
  nonce: Uint8Array | null;
};

const hex = (b: Uint8Array) => Buffer.from(b).toString("hex");
const same = (a: Uint8Array | null, b: Uint8Array) => a !== null && a.length === b.length && Buffer.from(a).equals(Buffer.from(b));
const bytes = (v: Cbor, what: string): Uint8Array => {
  if (!(v instanceof Uint8Array)) throw new Error(`${what} is not a byte string`);
  return v;
};
const optBytes = (v: Cbor, what: string): Uint8Array | null => (v === null || v === undefined ? null : bytes(v, what));

/** Throws on any failure; returns the verified fields. */
export function verifyAttestation(doc: Uint8Array, expect: Expect): Verified {
  let cose = cborDecode(doc);
  if (cose && typeof cose === "object" && "tag" in cose) {
    if (cose.tag !== 18) throw new Error(`unexpected CBOR tag ${cose.tag}`);
    cose = cose.value;
  }
  if (!Array.isArray(cose) || cose.length !== 4) throw new Error("not a COSE_Sign1 array");
  const protectedHeader = bytes(cose[0], "protected header");
  const payload = bytes(cose[2], "payload");
  const signature = bytes(cose[3], "signature");
  const header = cborDecode(protectedHeader);
  if (!(header instanceof Map) || header.get(1) !== -35) throw new Error("algorithm is not ES384 (-35)");
  if (signature.length !== 96) throw new Error("ES384 signature must be 96 bytes");

  const body = cborDecode(payload);
  if (!(body instanceof Map)) throw new Error("payload is not a map");
  const field = (k: string) => body.get(k);
  const moduleId = field("module_id");
  if (typeof moduleId !== "string" || !moduleId) throw new Error("module_id missing");
  if (field("digest") !== "SHA384") throw new Error("digest is not SHA384");
  const timestamp = field("timestamp");
  if (typeof timestamp !== "number" || timestamp <= 0) throw new Error("timestamp missing");

  // Certificate chain: cabundle[0] is the root and must be AWS's, then each certificate signs the
  // next, ending with the document's own certificate. Each must be valid at the document's time.
  const leaf = new X509Certificate(bytes(field("certificate"), "certificate"));
  const bundle = field("cabundle");
  if (!Array.isArray(bundle) || bundle.length === 0) throw new Error("cabundle missing");
  const chain = bundle.map((c, i) => new X509Certificate(bytes(c, `cabundle[${i}]`)));
  const pinned = new X509Certificate(AWS_NITRO_ROOT_G1_PEM);
  if (createHash("sha256").update(pinned.raw).digest("hex") !== AWS_NITRO_ROOT_G1_SHA256) throw new Error("pinned root fingerprint mismatch");
  if (!chain[0].raw.equals(pinned.raw)) throw new Error("cabundle root is not the AWS Nitro root G1");
  const all = [...chain, leaf];
  for (let i = 0; i < all.length; i++) {
    const c = all[i];
    const from = Date.parse(c.validFrom);
    const to = Date.parse(c.validTo);
    if (!(from <= timestamp && timestamp <= to)) throw new Error(`certificate ${i} not valid at the document time`);
    if (i < all.length - 1 && !c.ca) throw new Error(`certificate ${i} is not a CA`);
    if (i > 0) {
      const issuer = all[i - 1];
      if (!c.checkIssued(issuer)) throw new Error(`certificate ${i} was not issued by certificate ${i - 1}`);
      if (!c.verify(issuer.publicKey)) throw new Error(`certificate ${i} signature does not verify`);
    }
  }

  const ok = verifySignature("sha384", sigStructure(protectedHeader, payload), { key: leaf.publicKey, dsaEncoding: "ieee-p1363" }, signature);
  if (!ok) throw new Error("COSE_Sign1 signature does not verify");

  const pcrMap = field("pcrs");
  if (!(pcrMap instanceof Map)) throw new Error("pcrs missing");
  const pcrs = new Map<number, string>();
  for (const [k, v] of pcrMap) {
    if (typeof k !== "number") throw new Error("pcr index is not an integer");
    const b = bytes(v, `PCR${k}`);
    if (b.length !== 48) throw new Error(`PCR${k} is not 48 bytes`);
    pcrs.set(k, hex(b));
  }
  for (const [i, want] of [[0, expect.pcrs.PCR0], [1, expect.pcrs.PCR1], [2, expect.pcrs.PCR2]] as const) {
    if (pcrs.get(i) !== want.toLowerCase()) throw new Error(`PCR${i} mismatch: got ${pcrs.get(i)}`);
  }

  const publicKey = optBytes(field("public_key"), "public_key");
  const userData = optBytes(field("user_data"), "user_data");
  const nonce = optBytes(field("nonce"), "nonce");
  if (expect.publicKey && !same(publicKey, expect.publicKey)) throw new Error("public_key mismatch");
  if (expect.userData && !same(userData, expect.userData)) throw new Error("user_data mismatch");
  if (expect.nonce && !same(nonce, expect.nonce)) throw new Error("nonce mismatch");
  if (expect.maxAgeMs !== undefined && Math.abs((expect.now ?? Date.now()) - timestamp) > expect.maxAgeMs) {
    throw new Error("document is not fresh");
  }
  return { moduleId, timestamp, pcrs, publicKey, userData, nonce };
}

/** A store_secret offer as the enclave sends it (hex fields; nonce = the 16 little-endian bytes). */
export type StoreSecretOffer = { pubkey: string; nonce: string; cts: string[] };

/**
 * The user_data an `attest` answer carries while the enclave offers its seed:
 * SHA-256("ion-store-secret-v1" || pubkey32 || nonce16 || ct0 || ct1). Pass it as
 * `expect.userData` before running store_secret with exactly these bytes: the hello that announced
 * the offer passed through the host, which could have swapped in a seed of its own.
 */
export function storeSecretBinding(offer: StoreSecretOffer): Uint8Array {
  const part = (h: string, n: number, what: string) => {
    if (!new RegExp(`^[0-9a-fA-F]{${2 * n}}$`).test(h ?? "")) throw new Error(`store_secret ${what} is not ${n} bytes of hex`);
    return Buffer.from(h, "hex");
  };
  if (!Array.isArray(offer.cts) || offer.cts.length !== 2) throw new Error("store_secret cts must hold 2 ciphertexts");
  const h = createHash("sha256").update("ion-store-secret-v1").update(part(offer.pubkey, 32, "pubkey")).update(part(offer.nonce, 16, "nonce"));
  for (const ct of offer.cts) h.update(part(ct, 32, "ct"));
  return new Uint8Array(h.digest());
}

export function loadPcrs(path: string): Pcrs {
  const j = JSON.parse(readFileSync(path, "utf8"));
  const m = j.measurements ?? j;
  return { PCR0: m.PCR0, PCR1: m.PCR1, PCR2: m.PCR2 };
}

// ---- CLI ----

function selfTest(dir: URL) {
  const fx = JSON.parse(readFileSync(new URL("fixtures/attestation.json", dir), "utf8"));
  const pcrs = loadPcrs(new URL("../pcrs.json", dir).pathname);
  const doc = Buffer.from(fx.doc_b64, "base64");
  const expect: Expect = { pcrs, nonce: Buffer.from(fx.nonce, "hex"), publicKey: Buffer.from(fx.x25519, "hex") };
  const v = verifyAttestation(doc, expect);
  console.log(`pass: real document from ${new Date(v.timestamp).toISOString()}, module ${v.moduleId}`);
  const mustFail = (what: string, f: () => void) => {
    try {
      f();
    } catch (e) {
      console.log(`pass: rejects ${what} (${(e as Error).message})`);
      return;
    }
    throw new Error(`accepted ${what}`);
  };
  mustFail("a flipped signature byte", () => {
    const d = Buffer.from(doc);
    d[d.length - 1] ^= 1;
    verifyAttestation(d, expect);
  });
  mustFail("a flipped payload byte", () => {
    const d = Buffer.from(doc);
    d[Math.floor(d.length / 2)] ^= 1;
    verifyAttestation(d, expect);
  });
  mustFail("another PCR0", () => verifyAttestation(doc, { ...expect, pcrs: { ...pcrs, PCR0: "00".repeat(48) } }));
  mustFail("another nonce", () => verifyAttestation(doc, { ...expect, nonce: Buffer.alloc(32) }));
  mustFail("another public key", () => verifyAttestation(doc, { ...expect, publicKey: Buffer.alloc(32) }));
  mustFail("a stale document", () => verifyAttestation(doc, { ...expect, maxAgeMs: 60_000, now: v.timestamp + 3_600_000 }));
  if (fx.debug_doc_b64) {
    mustFail("a debug-mode document (PCRs zero)", () => verifyAttestation(Buffer.from(fx.debug_doc_b64, "base64"), { pcrs }));
  }
  // The seed-offer binding against the enclave's Rust vector (keys.rs store_secret_binding_vector).
  const sv = JSON.parse(readFileSync(new URL("fixtures/store-secret-vector.json", dir), "utf8"));
  if (hex(storeSecretBinding(sv)) !== sv.binding) throw new Error("storeSecretBinding differs from the Rust vector");
  console.log("pass: store_secret binding matches the Rust vector");
  mustFail("a document without the offer binding when one is expected", () => verifyAttestation(doc, { ...expect, userData: storeSecretBinding(sv) }));
  console.log("self-test passed");
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const args = process.argv.slice(2);
  const opt = (n: string) => {
    const i = args.indexOf(n);
    return i >= 0 ? args[i + 1] : undefined;
  };
  const here = new URL(".", import.meta.url);
  try {
    if (args.includes("--self-test")) {
      selfTest(here);
    } else {
      const docPath = opt("--doc");
      if (!docPath) throw new Error("usage: --doc out.json [--pcrs pcrs.json] [--max-age-ms n] | --self-test");
      const fx = JSON.parse(readFileSync(docPath, "utf8"));
      const pcrs = loadPcrs(opt("--pcrs") ?? new URL("../pcrs.json", here).pathname);
      const maxAge = opt("--max-age-ms");
      const v = verifyAttestation(Buffer.from(fx.doc_b64, "base64"), {
        pcrs,
        nonce: Buffer.from(fx.nonce, "hex"),
        publicKey: Buffer.from(fx.x25519, "hex"),
        maxAgeMs: maxAge ? Number(maxAge) : undefined,
      });
      console.log(JSON.stringify({ ok: true, module_id: v.moduleId, timestamp: new Date(v.timestamp).toISOString(), PCR0: v.pcrs.get(0), public_key: hex(v.publicKey!), nonce: hex(v.nonce!) }));
    }
  } catch (e) {
    console.error(`FAIL: ${(e as Error).message}`);
    process.exit(1);
  }
}
