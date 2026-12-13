// Writes ../../IonTests/Vectors/solana_ts.json: Base58, ed25519 isOnCurve and program-derived
// address vectors from @solana/web3.js 1.99.0, @solana/spl-token 0.4.15 and bs58, so the phone's
// Swift checks of Solana transactions match what the relayer and wallets compute.
//
//   (cd shield/relayer && npm ci) && node ios/scripts/vectors/gen-solana.mjs
//
// Random inputs come from a fixed SHA-256 counter stream, so rerunning gives the same file.
import { createHash } from "node:crypto";
import { writeFileSync } from "node:fs";
import { createRequire } from "node:module";

const root = new URL("../../../", import.meta.url);
// The CommonJS builds: web3.js's ESM build has a directory import Node's ESM loader refuses.
const require = createRequire(new URL("shield/relayer/package.json", root));
const { PublicKey, Keypair } = require("@solana/web3.js");
const spl = require("@solana/spl-token");
const bs58 = require("bs58");

let counter = 0;
const bytes = (n) => {
  const out = [];
  while (out.length < n) out.push(...createHash("sha256").update(`ion-solana-vectors-v1/${counter++}`).digest());
  return Uint8Array.from(out.slice(0, n));
};
const hex = (u8) => Buffer.from(u8).toString("hex");
const assert = (ok, what) => {
  if (!ok) throw new Error(what);
};

// Base58: empty, leading zero bytes (each becomes a "1"), all zeros, and random lengths.
const base58Inputs = [new Uint8Array(0), Uint8Array.of(0), new Uint8Array(5), Uint8Array.of(0, 0, 1), Uint8Array.of(255)];
for (const n of [1, 2, 3, 10, 31, 32, 33, 64]) base58Inputs.push(bytes(n));
for (const z of [1, 3]) base58Inputs.push(Uint8Array.from([...new Uint8Array(z), ...bytes(32)]));
const base58 = base58Inputs.map((b) => ({ hex: hex(b), b58: bs58.encode(b) }));

// isOnCurve: random strings (about half land on the curve), known keys, and the decompression
// edges: y = 1 or p - 1 (x = 0) with and without the sign bit, y = p and 2^255 - 1 (not canonical).
const P = 2n ** 255n - 19n;
const le32 = (n) => Uint8Array.from({ length: 32 }, (_, i) => Number((n >> BigInt(8 * i)) & 0xffn));
const withSign = (u8) => {
  const c = Uint8Array.from(u8);
  c[31] |= 0x80;
  return c;
};
const config = PublicKey.findProgramAddressSync([Buffer.from("config")], new PublicKey("BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU"))[0];
const keys = [];
for (let i = 0; i < 24; i++) keys.push({ what: `random ${i}`, key: bytes(32) });
for (let i = 0; i < 3; i++) keys.push({ what: `ed25519 public key ${i}`, key: Keypair.fromSeed(bytes(32)).publicKey.toBytes() });
for (const [what, b58] of [
  ["ion program", "BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU"],
  ["ion config PDA", config.toBase58()],
  ["system program", "11111111111111111111111111111111"],
  ["token program", spl.TOKEN_PROGRAM_ID.toBase58()],
  ["associated token program", spl.ASSOCIATED_TOKEN_PROGRAM_ID.toBase58()],
  ["devnet USDC mint", "6xrXy8HFMpp4ELfUidCjEASNcbGxLDBu5EBeBAUedLSR"],
]) keys.push({ what, key: new PublicKey(b58).toBytes() });
for (const [what, b] of [
  ["y = 1", le32(1n)],
  ["y = 1, sign bit", withSign(le32(1n))],
  ["y = p - 1", le32(P - 1n)],
  ["y = p - 1, sign bit", withSign(le32(P - 1n))],
  ["y = p", le32(P)],
  ["y = p + 1", le32(P + 1n)],
  ["y = 2^255 - 1", le32(2n ** 255n - 1n)],
]) keys.push({ what, key: b });
const onCurve = keys.map(({ what, key }) => ({ what, key: hex(key), on_curve: PublicKey.isOnCurve(key) }));
const randomOn = onCurve.slice(0, 24).filter((k) => k.on_curve).length;
assert(randomOn > 3 && randomOn < 21, `random keys not mixed: ${randomOn}/24 on curve`);

// PDAs: the ion program's config and stop accounts, and an associated token account.
const ion = new PublicKey("BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU");
assert(config.toBase58() === "TQimkgykA2z8Z2VvZnQ5Z28KTzDna48bdwcb1ybcP4m", `config PDA is ${config.toBase58()}`);
const pda = (what, seeds, program) => {
  const [address, bump] = PublicKey.findProgramAddressSync(seeds, program);
  return { what, seeds: seeds.map(hex), program: program.toBase58(), address: address.toBase58(), bump };
};
const pdas = [pda("config", [Buffer.from("config")], ion)];
for (const id of [new Uint8Array(16), Uint8Array.from({ length: 16 }, (_, i) => i + 1), bytes(16), bytes(16), new Uint8Array(16).fill(255)]) {
  pdas.push(pda(`stop ${hex(id)}`, [Buffer.from("stop"), id], ion));
}
const mint = new PublicKey("6xrXy8HFMpp4ELfUidCjEASNcbGxLDBu5EBeBAUedLSR");
for (let i = 0; i < 2; i++) {
  const owner = Keypair.fromSeed(bytes(32)).publicKey;
  const v = pda(`ata of ${owner.toBase58()}`, [owner.toBytes(), spl.TOKEN_PROGRAM_ID.toBytes(), mint.toBytes()], spl.ASSOCIATED_TOKEN_PROGRAM_ID);
  const want = spl.getAssociatedTokenAddressSync(mint, owner, false, spl.TOKEN_PROGRAM_ID, spl.ASSOCIATED_TOKEN_PROGRAM_ID).toBase58();
  assert(v.address === want, "ATA differs from spl-token");
  pdas.push(v);
}
// At least one search must step down past an on-curve candidate.
assert(pdas.some((p) => p.bump < 254), "no PDA needed more than one step down");

const out = {
  source: "@solana/web3.js 1.99.0 (PublicKey.isOnCurve, findProgramAddressSync), @solana/spl-token 0.4.15, bs58 4.0.1",
  note: "Keys and seeds are hex; addresses are base58.",
  base58,
  on_curve: onCurve,
  pdas,
};
writeFileSync(new URL("ios/IonTests/Vectors/solana_ts.json", root), JSON.stringify(out, null, 1) + "\n");
console.log(`solana_ts.json: ${base58.length} base58, ${onCurve.length} keys (${randomOn}/24 random on curve), ${pdas.length} PDAs, bumps ${pdas.map((p) => p.bump).join(",")}`);
