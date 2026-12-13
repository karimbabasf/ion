// node scripts/sim-upgrade.ts: checks a program upgrade without the operator key. Simulates add_stop on the upgraded program as the real operator (no signature check):
// a client nonce below 2^64 must reach the Arcium queue, one at 2^64 must fail ClientNonce.
import os from "node:os";
import { randomBytes } from "node:crypto";
import { ComputeBudgetProgram, TransactionMessage, VersionedTransaction } from "@solana/web3.js";
import { appendResult, BN, encryptForMxe, fromLE, Ion, keychain, loadKeypair, PROGRAM_ID, stopValues } from "../src/ion.ts";
const ion = new Ion(keychain("ion-solana-devnet-rpc"), loadKeypair(`${os.homedir()}/.config/solana/ion-g2.json`));
const cfg = await ion.config();
const op = cfg.operator;
const mxePub = await ion.mxePublicKey();
async function sim(nonce: InstanceType<typeof BN>) {
  const id = randomBytes(16);
  const enc = encryptForMxe(stopValues({ keyId: 1n, coin: 0, isBuy: false, above: true, reduceOnly: true, trigger: 1n, size: 1n, cancelKey: fromLE(randomBytes(16)) }), mxePub);
  const offset = new BN(randomBytes(8), "hex");
  const ix = await ion.program.methods.addStop(offset, Array.from(id), enc.pub, nonce, enc.cts)
    .accountsPartial({ operator: op, config: ion.configPda, stop: ion.stopPda(id), ...ion.queueAccounts(offset, "add_stop") }).instruction();
  const { blockhash } = await ion.connection.getLatestBlockhash();
  const msg = new TransactionMessage({ payerKey: op, recentBlockhash: blockhash, instructions: [ComputeBudgetProgram.setComputeUnitLimit({ units: 400_000 }), ix] }).compileToV0Message();
  const r = await ion.connection.simulateTransaction(new VersionedTransaction(msg), { sigVerify: false, replaceRecentBlockhash: true });
  const logs = r.value.logs ?? [];
  return { err: r.value.err, cu: r.value.unitsConsumed, queued: logs.some((l) => l.includes("Instruction: QueueComputation")), error_line: logs.find((l) => /Error Code/.test(l)) ?? null };
}
const ok1 = await sim(new BN(randomBytes(8), "hex"));
const bad = await sim(new BN((1n << 64n).toString()));
const pass = ok1.err === null && ok1.queued && bad.err !== null && String(bad.error_line).includes("ClientNonce");
appendResult("sanity.jsonl", { run: new Date().toISOString(), kind: "simulation after upgrade (sigVerify off, operator = relayer host key)", program_id: PROGRAM_ID.toBase58(), operator: op.toBase58(), ok: pass, client_nonce_below_2_64: ok1, client_nonce_2_64: bad, secret_status: (await ion.secret()).status, watcher_epoch: cfg.watcherEpoch });
console.log(JSON.stringify({ pass, ok1, bad, operator: op.toBase58() }));
process.exit(pass ? 0 : 1);
