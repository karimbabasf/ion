// G3 done line, end to end on Solana devnet and Hyperliquid testnet (stand-in funding route).
//   npm run e2e
// Three depositors (A, B, C) put test USDC into the pool, each crediting its own slot (X, Y, Z)
// by encrypted id. Slot X asks for one 100 USDC funding to a fresh Hyperliquid key D. The relayer
// releases the closed batch; D opens and closes an ETH position and sends its USDC back; the
// pool credits the return to slot X by encrypted id. Every balance is checked by decrypting the
// slot with its owner's view key. The transaction trail goes to state/trail-<time>.json.
import { createAssociatedTokenAccountIdempotent, getAssociatedTokenAddressSync, mintTo } from "@solana/spl-token";
import { Connection, Keypair, PublicKey } from "@solana/web3.js";
import { Wallet } from "ethers";
import { reclaimRent, runBatches } from "../src/batcher.js";
import { authority, keychainSet, readState, rpcUrl, sleep, usdc, writeState } from "../src/config.js";
import * as hl from "../src/hyperliquid.js";
import { StandInRoute } from "../src/routes.js";
import { screenDeposit } from "../src/screening.js";
import { ShieldClient, type Sent, type SlotKeys } from "../src/shield.js";

const st = readState<{ mint: string; pool: string; inbox: string; vault: string; mirror: string; interval: number }>("standin.json", null as never);
const connection = new Connection(rpcUrl(), "confirmed");
const payer = authority();
const client = new ShieldClient(connection, payer);
const route = new StandInRoute(client);
const pool = new PublicKey(st.pool);
const mint = new PublicKey(st.mint);
const trail: Record<string, unknown> = { pool: st.pool, mint: st.mint, program: "CGARbtNupMSdeCGT1qvULvRcaxmRqZPikhY9H6y6MHDY", route: route.name };
const log = (...a: unknown[]) => console.log(new Date().toISOString().slice(11, 19), ...a);
const save = () => writeState(`trail-${startedAt}.json`, trail);
const startedAt = new Date().toISOString().replace(/[:.]/g, "-");
const fmt = (b: bigint) => (Number(b) / 1e6).toFixed(6);

async function expectBalance(name: string, slot: PublicKey, k: SlotKeys, want: bigint) {
  const got = await client.decryptBalance(slot, k.viewSecret);
  log(`slot ${name} decrypted with its view key: ${fmt(got)} USDC (expected ${fmt(want)})`);
  if (got !== want) throw new Error(`slot ${name}: balance ${got} != ${want}`);
  return got;
}

/** A step the program must refuse; records the error it gave. */
async function refused(what: string, attempt: () => Promise<unknown>, code: string) {
  try {
    await attempt();
  } catch (e) {
    const msg = String((e as Error).message ?? e) + JSON.stringify((e as { logs?: string[] }).logs ?? []);
    if (!msg.includes(code)) throw new Error(`${what}: refused, but not with ${code}: ${msg.slice(0, 400)}`);
    log(`${what}: refused with ${code} (expected)`);
    return code;
  }
  throw new Error(`${what}: the program accepted it`);
}

async function done(sent: Sent, what: string) {
  const r = await client.waitOp(sent.op);
  log(`${what}: queue ${sent.sig.slice(0, 16)}... confirmed ${sent.confirmedAt - sent.sentAt} ms, callback ${r.at - sent.sentAt} ms, ${r.state}`);
  if (r.state !== "done") throw new Error(`${what} ended ${r.state}`);
  return { ...sent, callbackAt: r.at };
}

// ---- 1. Depositors and slots ---------------------------------------------------------------
const depositors = { A: Keypair.generate(), B: Keypair.generate(), C: Keypair.generate() };
const amounts = { A: usdc(1_000), B: usdc(250), C: usdc(400) };
for (const [n, kp] of Object.entries(depositors)) {
  const ata = await createAssociatedTokenAccountIdempotent(connection, payer, mint, kp.publicKey);
  await mintTo(connection, payer, mint, ata, payer, amounts[n as "A"]);
}
log("depositors funded with test USDC:", Object.fromEntries(Object.entries(depositors).map(([n, k]) => [n, k.publicKey.toBase58()])));

// The phone opens its slot before it deposits, with the cursor at the current end of the inbox.
const keys = { X: client.newSlotKeys(), Y: client.newSlotKeys(), Z: client.newSlotKeys() };
const slots = { X: client.slotPda(pool, keys.X.slotId), Y: client.slotPda(pool, keys.Y.slotId), Z: client.slotPda(pool, keys.Z.slotId) };
const cursor = (await client.inbox(new PublicKey(st.inbox))).count;
for (const n of ["Z", "X", "Y"] as const) {
  const sig = await client.openSlot(pool, new PublicKey(st.inbox), keys[n], cursor);
  log(`opened slot ${n} ${slots[n].toBase58()} (cursor ${cursor}): ${sig.slice(0, 16)}...`);
}
trail.depositors = Object.fromEntries(Object.entries(depositors).map(([n, k]) => [n, k.publicKey.toBase58()]));
trail.slots = Object.fromEntries(Object.entries(slots).map(([n, s]) => [n, { slot: s.toBase58(), owner: keys[n as "X"].owner.publicKey.toBase58() }]));

// ---- 2. Screening, then deposits ------------------------------------------------------------
const denied = screenDeposit("DenyTestAddress1111111111111111111111111111");
log(`screening hook on the test denylist entry: ${JSON.stringify(denied)}`);
const owner = { A: "X", B: "Y", C: "Z" } as const;
const deposits: Record<string, unknown> = {};
for (const n of ["A", "B", "C"] as const) {
  if (!screenDeposit(depositors[n].publicKey.toBase58()).allowed) throw new Error("screening refused");
  const s = await done(await client.deposit(pool, depositors[n], amounts[n], keys[owner[n]].slotId), `deposit ${n} ${fmt(amounts[n])}`);
  deposits[n] = { sig: s.sig, op: s.op.toBase58() };
}
trail.deposits = deposits;
save();

// ---- 3. Every slot reads the inbox; each owner decrypts its own balance --------------------
for (const n of ["X", "Y", "Z"] as const) {
  const reads = await client.absorbAll(pool, slots[n], keys[n].owner);
  log(`slot ${n} read ${reads.length} window(s)`);
}
await expectBalance("X", slots.X, keys.X, amounts.A);
await expectBalance("Y", slots.Y, keys.Y, amounts.B);
await expectBalance("Z", slots.Z, keys.Z, amounts.C);

// ---- 4. fund_request: 100 USDC from slot X to a fresh Hyperliquid key D ---------------------
const D = new Wallet(Wallet.createRandom().privateKey);
keychainSet("ion-shield-e2e-position", D.privateKey);
log(`fresh Hyperliquid key D ${D.address} (key in Keychain ion-shield-e2e-position)`);
const before = await connection.getBalance(payer.publicKey, "confirmed");
const fr = await client.fundRequest(pool, slots.X, keys.X.owner, usdc(100), D.address);
const frDone = await done(fr, "fund_request 100 USDC");
const tx = await connection.getTransaction(fr.sig, { commitment: "confirmed", maxSupportedTransactionVersion: 0 });
const after = await connection.getBalance(payer.publicKey, "confirmed");
const comp = client.arciumAccounts("fund_request", fr.offset).computationAccount;
const compRent = (await connection.getAccountInfo(comp, "confirmed"))?.lamports ?? 0;
const opRent = (await connection.getAccountInfo(fr.op, "confirmed"))?.lamports ?? 0;
trail.fundRequest = {
  sig: fr.sig,
  batchId: fr.batchId.toString(),
  latencyMs: { queueConfirmed: fr.confirmedAt - fr.sentAt, callbackObserved: frDone.callbackAt - fr.sentAt },
  lamports: { payerDelta: before - after, txFee: tx?.meta?.fee, computationRentHeld: compRent, opRentHeld: opRent, netAfterReclaim: before - after - compRent - opRent },
};
log("fund_request cost:", JSON.stringify(trail.fundRequest));
await expectBalance("X", slots.X, keys.X, amounts.A - usdc(100));
save();

// ---- 5. Batch window closes; the relayer releases it -----------------------------------------
for (;;) {
  const cur = await client.currentBatch(pool);
  if (cur > fr.batchId) break;
  await sleep(2000);
}
const batchPda = client.batchPda(pool, fr.batchId);
const batchRent = (await connection.getAccountInfo(batchPda, "confirmed"))?.lamports ?? 0;
const earlyClose = await refused("close_batch before its funding is released", () => client.closeBatch(pool, batchPda, payer.publicKey), "BatchUnreleased");
const released = await runBatches(client, pool, route, log);
trail.release = released.map((r) => ({ batchId: r.batchId.toString(), index: r.index, size: r.size.toString(), destination: r.destination, receipt: r.receipt }));
const batchGone = (await connection.getAccountInfo(batchPda, "confirmed")) === null;
trail.batchClose = { batch: batchPda.toBase58(), rentHeld: batchRent, refusedBeforeRelease: earlyClose, closed: released.closed.map((c) => ({ ...c, batchId: c.batchId.toString() })), accountGone: batchGone };
if (!batchGone) throw new Error("batch account still open after its release");
let dBal = 0;
for (let i = 0; i < 30 && dBal === 0; i++) {
  await sleep(1000);
  dBal = await hl.withdrawable(D.address);
}
log(`D holds ${dBal} USDC on Hyperliquid testnet`);
save();

// ---- 6. D trades: open and close an ETH position ----------------------------------------------
const eth = await hl.meta("ETH");
const size = Number((25 / eth.markPx).toFixed(eth.szDecimals));
const open = await hl.marketOrder(D, "ETH", true, size, false);
log(`D opened ETH long ${size}: ${JSON.stringify(open.response?.data?.statuses ?? open)}`);
await sleep(2000);
const pos = await hl.position(D.address, "ETH");
const close = await hl.marketOrder(D, "ETH", false, Math.abs(pos), true);
log(`D closed ETH ${pos}: ${JSON.stringify(close.response?.data?.statuses ?? close)}`);
await sleep(2000);
trail.trades = { open: open.response?.data?.statuses, close: close.response?.data?.statuses, fills: (await hl.fills(D.address)).map((f: any) => ({ coin: f.coin, side: f.side, px: f.px, sz: f.sz, hash: f.hash, time: f.time })) };

// ---- 7. D returns its USDC to the pool; close_credit to slot X by encrypted id ------------------
const back = Math.floor((await hl.withdrawable(D.address)) * 1e6) / 1e6;
const ret = await hl.usdSend(D, route.treasury().address, back.toString());
log(`D sent ${back} USDC back to the pool treasury: ${JSON.stringify(ret)}`);
// Stand-in: the authority vouches for the transfer by moving it into D's return account.
trail.attestReturn = await client.attestReturn(pool, D.address, usdc(back));
const impostor = new Wallet(Wallet.createRandom().privateKey);
const forged = await refused("close_credit signed by a key other than D", () => client.closeCredit(pool, usdc(back), keys.X.slotId, D, impostor), "BadReturnSignature");
const cc = await done(await client.closeCredit(pool, usdc(back), keys.X.slotId, D), `close_credit ${back} signed by D`);
trail.closeCredit = { sig: cc.sig, amount: back, signedBy: D.address, refusedWhenSignedByAnotherKey: forged };
await client.absorbAll(pool, slots.X, keys.X.owner);
await expectBalance("X", slots.X, keys.X, amounts.A - usdc(100) + usdc(back));

// ---- 8. Withdraw: B takes 50 out of slot Y to a brand-new Solana address ----------------------
const fresh = Keypair.generate();
const freshAta = await createAssociatedTokenAccountIdempotent(connection, payer, mint, fresh.publicKey);
const wd = await done(await client.withdraw(pool, slots.Y, keys.Y.owner, usdc(50), freshAta), "withdraw 50");
const got = (await connection.getTokenAccountBalance(freshAta, "confirmed")).value.amount;
log(`fresh Solana address ${fresh.publicKey.toBase58()} received ${Number(got) / 1e6} test USDC`);
await expectBalance("Y", slots.Y, keys.Y, amounts.B - usdc(50));
trail.withdraw = { sig: wd.sig, recipient: fresh.publicKey.toBase58(), amount: Number(got) / 1e6 };

// ---- 9. The trail: what links to what ---------------------------------------------------------
const accountsOf = async (sig: string) => {
  const t = await connection.getTransaction(sig, { commitment: "confirmed", maxSupportedTransactionVersion: 0 });
  const loaded = t!.meta?.loadedAddresses ?? { writable: [], readonly: [] };
  return [...t!.transaction.message.staticAccountKeys, ...loaded.writable, ...loaded.readonly].map((k) => k.toBase58());
};
const aKeys = [depositors.A.publicKey.toBase58(), getAssociatedTokenAddressSync(mint, depositors.A.publicKey).toBase58()];
const xKeys = [slots.X.toBase58(), keys.X.owner.publicKey.toBase58()];
const depA = await accountsOf((deposits.A as { sig: string }).sig);
const fund = await accountsOf(fr.sig);
const aSigs = (await connection.getSignaturesForAddress(depositors.A.publicKey, {}, "confirmed")).map((s) => s.signature);
trail.links = {
  depositA_touches_slotX: depA.filter((k) => xKeys.includes(k)),
  fundRequest_touches_depositorA: fund.filter((k) => aKeys.includes(k)),
  closeCredit_touches_slotX: (await accountsOf(cc.sig)).filter((k) => xKeys.includes(k)),
  depositorA_signatures: aSigs,
  hyperliquidD_ledger: (await hl.ledger(D.address)).map((u: any) => ({ hash: u.hash, time: u.time, delta: u.delta })),
  inbox: (await client.inbox(new PublicKey(st.inbox))).entries.map((e) => ({ index: e.index, amount: fmt(e.amount), encryptedSlotId: e.ct.slice(0, 16) + "..." })),
};
log("links:", JSON.stringify({ depositA_touches_slotX: (trail.links as any).depositA_touches_slotX, fundRequest_touches_depositorA: (trail.links as any).fundRequest_touches_depositorA, depositorA_tx_count: aSigs.length }));
save();

const reclaimed = await reclaimRent(client, log);
log(`reclaimed ${reclaimed / 1e9} SOL of computation rent; trail in state/trail-${startedAt}.json`);
