// Rust-to-TS direction: decrypts ciphertexts the watcher's Rust port produced with Arcium's own
// client and checks the plaintexts, then re-encrypts and checks the ciphertexts.
// Called by `cargo test ts_client_decrypts_rust_ciphertexts` with a JSON file path.
import { readFileSync } from "node:fs";
import { RescueCipher, x25519 } from "@arcium-hq/client";

const cases = JSON.parse(readFileSync(process.argv[2], "utf8"));
const u8 = (h) => Uint8Array.from(Buffer.from(h, "hex"));
let failures = 0;
for (const [i, c] of cases.entries()) {
  const cipher = new RescueCipher(x25519.getSharedSecret(u8(c.priv), u8(c.peer_pub)));
  const got = cipher.decrypt(c.ciphertext.map((h) => Array.from(u8(h))), u8(c.nonce)).map(String);
  const again = cipher.encrypt(c.plaintext.map(BigInt), u8(c.nonce)).map((b) => Buffer.from(b).toString("hex"));
  if (JSON.stringify(got) !== JSON.stringify(c.plaintext) || JSON.stringify(again) !== JSON.stringify(c.ciphertext)) {
    failures++;
    console.log(`case ${i} (${c.plaintext.length} elements): mismatch`);
  }
}
console.log(`${cases.length - failures}/${cases.length} Rust cases match the TS client`);
process.exit(failures ? 1 : 0);
