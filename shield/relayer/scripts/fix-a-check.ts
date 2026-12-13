// Devnet checks for security review findings C1 and I1 (docs/security-review.md). Each check
// prints PASS or FAIL; run it before the program upgrade (the findings reproduce: FAIL) and after
// (PASS). Uses the stand-in pool and test USDC only; Hyperliquid is not touched.
//
//   npx tsx scripts/fix-a-check.ts [--quick]     (--quick skips the 10-window reclaim wait)
import { randomBytes } from "node:crypto";
import fs from "node:fs";
import anchorPkg from "@anchor-lang/core";
import * as arc from "@arcium-hq/client";
import { createAssociatedTokenAccountIdempotent, getAccount, getAssociatedTokenAddressSync, mintTo } from "@solana/spl-token";
import {
  ComputeBudgetProgram,
  Connection,
  Keypair,
  PublicKey,
  SYSVAR_INSTRUCTIONS_PUBKEY,
  TransactionMessage,
  VersionedTransaction,
  type TransactionInstruction,
} from "@solana/web3.js";
import { Wallet, getBytes } from "ethers";
import { authority, loadKeypair, rpcUrl, sleep, usdc } from "../src/config.js";
import { IDL, reclaimMessage, returnMessage, returnSignatureIx, ShieldClient } from "../src/shield.js";

const { BN } = anchorPkg as unknown as { BN: any };
const STANDIN = JSON.parse(fs.readFileSync(new URL("../../evidence/standin-pool.json", import.meta.url), "utf8"));
const pool = new PublicKey(STANDIN.pool);
const mint = new PublicKey(STANDIN.mint);
const quick = process.argv.includes("--quick");
const RECLAIM_WINDOWS = 10n;

const connection = new Connection(rpcUrl(), "confirmed");
const admin = authority();
const stranger = loadKeypair("~/.config/solana/ion-g0.json");
const client = new ShieldClient(connection, admin);
const strangerClient = new ShieldClient(connection, stranger);
const ixNames = (IDL as any).instructions.map((i: any) => i.name) as string[];
const accountsOf = (name: string) => ((IDL as any).instructions.find((i: any) => i.name === name)?.accounts ?? []).map((a: any) => a.name) as string[];
const upgraded = ixNames.includes("attest_return");
const freshWallet = () => new Wallet(Wallet.createRandom().privateKey);

const results: { check: string; pass: boolean; detail: string }[] = [];
const evidence: Record<string, unknown> = { at: new Date().toISOString(), program: client.program.programId.toBase58(), upgraded };
const log = (...a: unknown[]) => console.log(new Date().toISOString().slice(11, 19), ...a);
function record(check: string, pass: boolean, detail: string) {
  results.push({ check, pass, detail });
  log(`${pass ? "PASS" : "FAIL"} ${check}: ${detail}`);
}
const errText = (e: unknown) => {
  const m = String((e as any)?.message ?? e);
  const logs = ((e as any)?.logs ?? (e as any)?.transactionLogs ?? []) as string[];
  const code = m.match(/Error Code: (\w+)/)?.[1] ?? logs.join(" ").match(/Error Code: (\w+)/)?.[1];
  return code ?? m.match(/custom program error: (0x[0-9a-f]+)/)?.[1] ?? m.slice(0, 160);
};

async function sendV0(c: ShieldClient, ixs: TransactionInstruction[], signers: Keypair[] = []) {
  const { blockhash, lastValidBlockHeight } = await connection.getLatestBlockhash("confirmed");
  const message = new TransactionMessage({
    payerKey: c.payer.publicKey,
    recentBlockhash: blockhash,
    instructions: [ComputeBudgetProgram.setComputeUnitLimit({ units: 400_000 }), ...ixs],
  }).compileToV0Message([await c.lookupTable()]);
  const tx = new VersionedTransaction(message);
  tx.sign([c.payer, ...signers]);
  // Preflight on, so a refused instruction comes back with its logs and nothing is spent.
  const sig = await connection.sendRawTransaction(tx.serialize(), { skipPreflight: false });
  const res = await connection.confirmTransaction({ signature: sig, blockhash, lastValidBlockHeight }, "confirmed");
  if (res.value.err) throw new Error(`tx ${sig} failed: ${JSON.stringify(res.value.err)}`);
  return sig;
}

/** close_credit by `c.payer`, signed (secp256k1) by `signer` for `destination`, crediting a random slot id. */
async function closeCredit(c: ShieldClient, amount: bigint, destination: string, signer: Wallet, slotId: bigint) {
  const p = await c.fetchPool(pool);
  const offset = new BN(randomBytes(8), "hex");
  const op = c.opPda(pool, offset);
  const enc = await c.encryptSlotId(slotId);
  const dest = Array.from(getBytes(destination));
  const funded = c.fundedPda(pool, destination);
  const accounts: Record<string, PublicKey> = {
    shieldPool: pool, vault: p.vault, inbox: p.inbox,
    receipt: c.receiptPda(pool, BigInt(enc.nonce.toString())), instructionsSysvar: SYSVAR_INSTRUCTIONS_PUBKEY,
    ...c.arciumAccounts("close_credit", offset),
  };
  if (accountsOf("close_credit").includes("mirror")) Object.assign(accounts, { authority: c.payer.publicKey, mirror: p.mirror });
  else Object.assign(accounts, { payer: c.payer.publicKey, funded, returnToken: c.returnAccount(funded, p.mint) });
  const ix = await c.program.methods
    .closeCredit(offset, new BN(amount.toString()), enc.pubkey, enc.nonce, enc.ct, dest)
    .accountsPartial(accounts)
    .instruction();
  const sig = await sendV0(c, [returnSignatureIx(signer, returnMessage(pool, amount, enc), 1), ix]);
  const r = await c.waitOp(op);
  return { sig, op: op.toBase58(), state: r.state };
}

async function expectRefused(check: string, run: () => Promise<unknown>, wanted: string[]) {
  try {
    const out = await run();
    record(check, false, `accepted: ${JSON.stringify(out)}`);
  } catch (e) {
    const code = errText(e);
    record(check, wanted.some((w) => code.includes(w)), `refused with ${code}`);
  }
}

// ---- C1, the exploit from the report: the pool authority credits a return to an address the pool never funded.
async function c1Unfunded() {
  const attacker = freshWallet();
  const p = await client.fetchPool(pool);
  if (upgraded) {
    // Strongest form after the fix: USDC already sits in the would-be return account of D'.
    const ret = client.returnAccount(client.fundedPda(pool, attacker.address), p.mint);
    await createAssociatedTokenAccountIdempotent(connection, admin, mint, client.fundedPda(pool, attacker.address), undefined, undefined, undefined, true);
    await mintTo(connection, admin, mint, ret, admin, usdc(1));
  }
  await expectRefused("C1 credit for an address the pool never funded", () => closeCredit(client, usdc(1), attacker.address, attacker, BigInt("0x" + randomBytes(16).toString("hex"))),
    ["AccountNotInitialized", "0xbc4"]);
  if (upgraded) {
    await expectRefused("C1 stand-in attest for an address the pool never funded", () => client.attestReturn(pool, attacker.address, usdc(1)), ["AccountNotInitialized", "0xbc4"]);
  }
}

// ---- I1: release_cctp must not require the pool authority. On the stand-in pool the first check a
// non-authority payer can now reach is the route check (WrongRoute), not the authority gate (NotOwner).
async function i1ReleaseGate(batch: PublicKey) {
  const event = Keypair.generate();
  const args: unknown[] = [0, new BN(1)];
  if (accountsOf("release_cctp").includes("funded")) args.push(Array.from(randomBytes(20)));
  await expectRefused("I1 release_cctp open to any payer", () =>
    (strangerClient.program.methods as any).releaseCctp(...args)
      .accountsPartial({ payer: stranger.publicKey, shieldPool: pool, batch, vault: new PublicKey(STANDIN.vault), mint, messageSentEventData: event.publicKey })
      .signers([event]).rpc({ commitment: "confirmed" }), ["WrongRoute"]);
}

type Funding = { destination: Wallet; batch: PublicKey; batchId: bigint; index: number };

async function fund(slot: PublicKey, owner: Keypair, size: bigint): Promise<Funding> {
  const destination = freshWallet();
  const r = await client.fundRequest(pool, slot, owner, size, destination.address);
  const w = await client.waitOp(r.op);
  const batch = client.batchPda(pool, r.batchId);
  const b = await client.fetchBatch(batch);
  const index = (b?.entries ?? []).slice(0, b?.count ?? 0).findIndex((e: any) => Buffer.from(e.destination).equals(Buffer.from(getBytes(destination.address))));
  if (w.state !== "done" || index < 0) throw new Error(`fund_request not approved (${w.state})`);
  return { destination, batch, batchId: r.batchId, index };
}

async function waitBatch(after: bigint) {
  while ((await client.currentBatch(pool)) <= after) await sleep(3_000);
}

async function main() {
  log(`program ${upgraded ? "after" : "before"} the fix; payer ${admin.publicKey.toBase58()}, stranger ${stranger.publicKey.toBase58()}`);
  await c1Unfunded();
  if (!upgraded) {
    // A batch to name: a fund_request from an empty slot is refused, but its batch account exists.
    const viewSecret = arc.x25519.utils.randomPrivateKey();
    const keys = { slotId: BigInt("0x" + randomBytes(16).toString("hex")), owner: Keypair.generate(), viewSecret, viewPub: arc.x25519.getPublicKey(viewSecret) };
    const p = await client.fetchPool(pool);
    await client.openSlot(pool, p.inbox, keys, (await client.inbox(p.inbox)).count);
    const r = await client.fundRequest(pool, client.slotPda(pool, keys.slotId), keys.owner, usdc(100), freshWallet().address);
    await client.waitOp(r.op);
    await i1ReleaseGate(client.batchPda(pool, r.batchId));
    record("C1 credit bounded by what reached the funded address", false, "no attest_return or return account in this program");
    record("I1 approved funding reclaimable after the deadline", false, "no reclaim_funding in this program");
    return;
  }

  // A real funding path: deposit 300 into a fresh slot, fund 100 to D (released) and 100 to D2 (left unreleased).
  const depositor = Keypair.generate();
  const ata = await createAssociatedTokenAccountIdempotent(connection, admin, mint, depositor.publicKey);
  await mintTo(connection, admin, mint, ata, admin, usdc(300));
  const viewSecret = arc.x25519.utils.randomPrivateKey();
  const keys = { slotId: BigInt("0x" + randomBytes(16).toString("hex")), owner: Keypair.generate(), viewSecret, viewPub: arc.x25519.getPublicKey(viewSecret) };
  const p = await client.fetchPool(pool);
  const inboxCount = (await client.inbox(p.inbox)).count;
  await client.openSlot(pool, p.inbox, keys, inboxCount);
  const slot = client.slotPda(pool, keys.slotId);
  const dep = await client.deposit(pool, depositor, usdc(300), keys.slotId);
  if ((await client.waitOp(dep.op)).state !== "done") throw new Error("deposit failed");
  const f1 = await fund(slot, keys.owner, usdc(100));
  const f2 = await fund(slot, keys.owner, usdc(100));
  log(`funded D ${f1.destination.address} (batch ${f1.batchId} #${f1.index}), D2 ${f2.destination.address} (batch ${f2.batchId} #${f2.index})`);
  evidence.fundings = [f1, f2].map((f) => ({ destination: f.destination.address, batch: f.batch.toBase58(), index: f.index }));

  await i1ReleaseGate(f1.batch);
  await waitBatch(f1.batchId);
  evidence.release = await client.releaseStandin(pool, f1.batch, f1.index);
  const funded = client.fundedPda(pool, f1.destination.address);
  const ret = client.returnAccount(funded, mint);
  await createAssociatedTokenAccountIdempotent(connection, admin, mint, funded, undefined, undefined, undefined, true);
  evidence.attest = await client.attestReturn(pool, f1.destination.address, usdc(50));

  // C1: a credit can take only what reached D's return account, only with D's signature, and needs no authority.
  await expectRefused("C1 credit above what reached the funded address", () => closeCredit(strangerClient, usdc(60), f1.destination.address, f1.destination, keys.slotId), ["NothingToCredit"]);
  await expectRefused("C1 credit not signed by the funded address", () => closeCredit(strangerClient, usdc(50), f1.destination.address, freshWallet(), keys.slotId), ["BadReturnSignature"]);
  const ok = await closeCredit(strangerClient, usdc(50), f1.destination.address, f1.destination, keys.slotId);
  const left = (await getAccount(connection, ret, "confirmed")).amount;
  await client.absorbAll(pool, slot, keys.owner);
  const balance = await client.decryptBalance(slot, keys.viewSecret);
  evidence.credit = { ...ok, returnAccountLeft: left.toString(), slotBalance: balance.toString() };
  record("C1 non-authority credit of what D returned", ok.state === "done" && left === 0n && balance === usdc(150), `op ${ok.state}, return account left ${left}, slot balance ${balance} (want ${usdc(150)})`);

  // I1: D2's approved funding is never released; after RECLAIM_WINDOWS windows D2 takes it back.
  const recipient = Keypair.generate();
  const recipientAta = await createAssociatedTokenAccountIdempotent(connection, admin, mint, recipient.publicKey);
  await expectRefused("I1 reclaim before the deadline", () => strangerClient.reclaimFunding(pool, f2.batch, f2.index, recipientAta, f2.destination), ["ReclaimTooEarly"]);
  if (quick) return record("I1 approved funding reclaimable after the deadline", false, "skipped (--quick)");
  log(`waiting ${RECLAIM_WINDOWS} windows after batch ${f2.batchId}`);
  await waitBatch(f2.batchId + RECLAIM_WINDOWS);
  await expectRefused("I1 reclaim signed by another key", () => strangerClient.reclaimFunding(pool, f2.batch, f2.index, recipientAta, f1.destination), ["BadReturnSignature"]);
  evidence.reclaim = await strangerClient.reclaimFunding(pool, f2.batch, f2.index, recipientAta, f2.destination);
  const got = (await getAccount(connection, recipientAta, "confirmed")).amount;
  record("I1 approved funding reclaimable after the deadline", got === usdc(100), `recipient holds ${got} (want ${usdc(100)}), by non-authority payer`);
  await expectRefused("I1 release after reclaim", () => client.releaseStandin(pool, f2.batch, f2.index), ["AlreadyReleased"]);
  for (const f of [f1, f2]) {
    const b = await client.fetchBatch(f.batch);
    if (b) evidence[`closeBatch${f.batchId}`] = await client.closeBatch(pool, f.batch, b.payer).catch((e) => `not closed: ${errText(e)}`);
  }
}

main()
  .catch((e) => record("run", false, errText(e)))
  .finally(() => {
    evidence.results = results;
    const file = new URL(`../../evidence/fix-a-${upgraded ? "after" : "before"}.json`, import.meta.url);
    fs.writeFileSync(file, JSON.stringify(evidence, (_k, v) => (typeof v === "bigint" ? v.toString() : v), 2));
    const failed = results.filter((r) => !r.pass).length;
    log(`${results.length - failed}/${results.length} pass; evidence ${file.pathname}`);
    process.exit(failed ? 1 : 0);
  });
