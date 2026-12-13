// Attestation check for a watcher key, the same verifier the test client uses: the watcher
// agent's watcher/verify/attestation.ts (AWS Nitro root, COSE signature, certificate chain) with
// the PCRs pinned in watcher/pcrs.json, a fresh nonce, the expected X25519 key as the document's
// public_key, and a 5-minute age limit. Debug-mode enclaves report all-zero PCRs and are refused
// before the comparison. Loaded lazily so the relayer starts where the watcher files are absent.
import { existsSync } from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";

export interface Verified { publicKey: string; pcr0: string }

/** watcher/ in this repo; until the watcher PR merges, the watcher worktree next to it. */
export function watcherDir(): URL {
  if (process.env.ION_WATCHER_DIR) return pathToFileURL(process.env.ION_WATCHER_DIR.replace(/\/?$/, "/"));
  const inRepo = new URL("../../watcher/", import.meta.url);
  if (existsSync(new URL("verify/attestation.ts", inRepo))) return inRepo;
  return new URL("../../../ion-g2-watcher/watcher/", import.meta.url);
}

const ZERO = /^0+$/;

export async function verifyAttestation(docB64: string, nonceHex: string, expectX25519: string): Promise<Verified> {
  const dir = watcherDir();
  const v = await import(new URL("verify/attestation.ts", dir).href);
  const pcrs = v.loadPcrs(fileURLToPath(new URL("pcrs.json", dir)));
  for (const k of ["PCR0", "PCR1", "PCR2"]) {
    if (!/^[0-9a-f]{96}$/i.test(pcrs[k] ?? "") || ZERO.test(pcrs[k])) throw new Error(`pinned ${k} is missing or zero (debug)`);
  }
  if (!/^[0-9a-f]{64}$/i.test(expectX25519)) throw new Error("expected X25519 key is not 32 bytes of hex");
  const out = v.verifyAttestation(Buffer.from(docB64, "base64"), {
    pcrs, nonce: Buffer.from(nonceHex, "hex"), publicKey: Buffer.from(expectX25519, "hex"), maxAgeMs: 300_000,
  });
  if (!out.publicKey || Buffer.from(out.publicKey).toString("hex") !== expectX25519.toLowerCase()) throw new Error("attested public key differs");
  return { publicKey: expectX25519.toLowerCase(), pcr0: String(out.pcrs.get(0)).toLowerCase() };
}
