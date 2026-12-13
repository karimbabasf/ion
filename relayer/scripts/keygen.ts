// Generates the relayer's Solana key ON the host: written to keys/relayer.json with mode 600 in a
// 700 directory; prints only the public key. Refuses to overwrite.
import { generateKeyPairSync } from "node:crypto";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { KEYPAIR_FILE } from "../src/config.ts";

const B58 = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";
export function base58(bytes: Uint8Array): string {
  let n = BigInt("0x" + Buffer.from(bytes).toString("hex"));
  let out = "";
  while (n > 0n) { out = B58[Number(n % 58n)] + out; n /= 58n; }
  for (const b of bytes) { if (b !== 0) break; out = "1" + out; }
  return out;
}

if (existsSync(KEYPAIR_FILE)) throw new Error(`${KEYPAIR_FILE} exists; not overwriting`);
const { privateKey } = generateKeyPairSync("ed25519");
const jwk = privateKey.export({ format: "jwk" });
const seed = Buffer.from(jwk.d!, "base64url");
const pub = Buffer.from(jwk.x!, "base64url");
mkdirSync(dirname(KEYPAIR_FILE), { recursive: true, mode: 0o700 });
writeFileSync(KEYPAIR_FILE, JSON.stringify([...seed, ...pub]), { mode: 0o600, flag: "wx" });
console.log(base58(pub));
