// One-time devnet setup for the stand-in pool. Idempotent: each step checks chain state first.
//   npm run setup -- [--interval 30] [--treasury-usdc 110]
// 1. Computation definitions for the five circuits (hosted at ion-circuits release shield-v1).
// 2. "Ion test USDC" mint (6 decimals), mint authority = the pool authority keypair.
// 3. Stand-in pool: sizes 100 / 1,000 / 10,000, batch interval --interval seconds.
// 4. TESTNET STAND-IN treasury: a Hyperliquid testnet key in Keychain `ion-shield-hl-treasury`,
//    funded from Ion wallet 1, and the pool's mirror account minted to match it.
import { createMint, getOrCreateAssociatedTokenAccount, mintTo } from "@solana/spl-token";
import { Connection, PublicKey } from "@solana/web3.js";
import { Wallet } from "ethers";
import { authority, CIRCUIT_BASE_URL, keychain, keychainHas, keychainSet, readState, rpcUrl, sleep, usdc, writeState } from "../src/config.js";
import { usdSend, withdrawable } from "../src/hyperliquid.js";
import { ROUTE_STANDIN, ShieldClient } from "../src/shield.js";

const arg = (k: string, d: string) => {
  const i = process.argv.indexOf(`--${k}`);
  return i > 0 ? process.argv[i + 1] : d;
};
const interval = Number(arg("interval", "30"));
const treasuryUsdc = Number(arg("treasury-usdc", "110"));

const connection = new Connection(rpcUrl(), "confirmed");
const payer = authority();
const client = new ShieldClient(connection, payer);
const start = await connection.getBalance(payer.publicKey);

for (const name of ["deposit_credit", "close_credit", "absorb", "fund_request", "withdraw"]) {
  const sig = await client.initCompDef(name, `${CIRCUIT_BASE_URL}/${name}.arcis`);
  console.log(`comp def ${name}: ${sig ?? "exists"}`);
}

type StandIn = { mint: string; pool: string; inbox: string; vault: string; mirror: string; interval: number };
let st = readState<StandIn | null>("standin.json", null);
if (!st) {
  const mint = await createMint(connection, payer, payer.publicKey, null, 6);
  const { sig, pool, inbox } = await client.initPool(mint, [100, 1_000, 10_000].map((n) => usdc(n)), interval, ROUTE_STANDIN);
  const p = await client.fetchPool(pool);
  st = { mint: mint.toBase58(), pool: pool.toBase58(), inbox: inbox.toBase58(), vault: p.vault.toBase58(), mirror: p.mirror.toBase58(), interval };
  writeState("standin.json", st);
  console.log(`pool ${pool.toBase58()} (init ${sig}), test USDC mint ${mint.toBase58()}, batch interval ${interval} s`);
} else {
  console.log(`pool exists: ${st.pool}`);
}

if (!keychainHas("ion-shield-hl-treasury")) {
  keychainSet("ion-shield-hl-treasury", Wallet.createRandom().privateKey);
  console.log("created Hyperliquid testnet treasury key (Keychain ion-shield-hl-treasury)");
}
const treasury = new Wallet(keychain("ion-shield-hl-treasury"));
let held = await withdrawable(treasury.address);
if (held < treasuryUsdc - 1) {
  const wallet1 = new Wallet(keychain("ion-hl-testnet-wallet-1"));
  const send = (treasuryUsdc - held).toFixed(2);
  console.log(`funding treasury ${treasury.address} with ${send} USDC from wallet 1: ${JSON.stringify(await usdSend(wallet1, treasury.address, send))}`);
  for (let i = 0; i < 20 && held < treasuryUsdc - 2; i++) {
    await sleep(1500);
    held = await withdrawable(treasury.address);
  }
}
console.log(`treasury ${treasury.address} holds ${held} USDC on Hyperliquid testnet`);

// Mirror = the treasury's USDC, in test USDC on Solana (stand-in bookkeeping only).
const mirror = new PublicKey(st.mirror);
const mirrorHeld = Number((await connection.getTokenAccountBalance(mirror, "confirmed")).value.amount) / 1e6;
if (mirrorHeld < Math.floor(held)) {
  const add = usdc(Math.floor(held) - mirrorHeld);
  await mintTo(connection, payer, new PublicKey(st.mint), mirror, payer, add);
  console.log(`minted ${Number(add) / 1e6} test USDC into the mirror`);
}
await getOrCreateAssociatedTokenAccount(connection, payer, new PublicKey(st.mint), payer.publicKey);
console.log(`setup cost ${(start - (await connection.getBalance(payer.publicKey))) / 1e9} SOL`);
