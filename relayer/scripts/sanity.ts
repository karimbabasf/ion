// Production sanity check that touches neither the watcher key nor the Secret: add_stop, check
// against the current Window (nothing may fire before a window is posted), retire, claim rent.
// Results append to program/results/sanity.jsonl.
//
//   node scripts/sanity.ts
import os from "node:os";
import { randomBytes } from "node:crypto";
import { appendResult, encryptForMxe, fromLE, hex, Ion, keychain, loadKeypair, PROGRAM_ID, SECRET_STATUS, STOP_STATUS, stopValues } from "../src/ion.ts";

const ion = new Ion(keychain("ion-solana-devnet-rpc"), loadKeypair(`${os.homedir()}/.config/solana/ion-g2.json`));
const me = ion.payer.publicKey;
const run = new Date().toISOString();
const start = await ion.connection.getBalance(me, "confirmed");
const mxePub = await ion.mxePublicKey();
const id = randomBytes(16);
const stop = { keyId: fromLE(randomBytes(8)), coin: 0, isBuy: false, above: true, reduceOnly: true, trigger: 1n, size: 1n, cancelKey: fromLE(randomBytes(16)) };
const enc = encryptForMxe(stopValues(stop), mxePub);

const qa = await ion.queue("add_stop", async (offset, accts) =>
  ion.program.methods.addStop(offset, Array.from(id), enc.pub, enc.nonce, enc.cts).accountsPartial({ operator: me, config: ion.configPda, stop: ion.stopPda(id), ...accts }).instruction(),
);
const added = await ion.awaitCallback(qa);
const live = STOP_STATUS[(await ion.stop(id))?.status];
const qc = await ion.queue("check", async (offset, accts) =>
  ion.program.methods
    .check(offset)
    .accountsPartial({ operator: me, config: ion.configPda, window: ion.windowPda, ...accts })
    .remainingAccounts([{ pubkey: ion.stopPda(id), isWritable: false, isSigner: false }])
    .instruction(),
);
const checked = await ion.awaitCallback(qc);
const fired = checked.events.find((e) => e.name === "StopsFired")?.data.ids ?? null;
const retire = await ion.send([await ion.program.methods.retireStop().accountsPartial({ operator: me, config: ion.configPda, stop: ion.stopPda(id) }).instruction()], [], 200_000);
const closed = (await ion.connection.getAccountInfo(ion.stopPda(id), "confirmed")) === null;
const claims = await ion.claimRent([qa.offset, qc.offset]);
const secret = SECRET_STATUS[(await ion.secret()).status];
const cfg = await ion.config();
const ok = added.events.some((e) => e.name === "StopStored") && live === "live" && Array.isArray(fired) && fired.length === 0 && closed && secret === "empty" && cfg.watcherEpoch === 0;
const end = await ion.connection.getBalance(me, "confirmed");
appendResult("sanity.jsonl", {
  run,
  program_id: PROGRAM_ID.toBase58(),
  ok,
  add_stop: { queue_sig: added.queue.sig, callback_sig: added.callback_sig, ms: added.queue_to_callback_ms, status_after: live },
  check: { queue_sig: checked.queue.sig, callback_sig: checked.callback_sig, ms: checked.queue_to_callback_ms, fired_ids: (fired ?? []).map((x: number[]) => hex(x)) },
  retire_sig: retire.sig,
  stop_closed: closed,
  claims,
  secret_status: secret,
  watcher_epoch: cfg.watcherEpoch,
  spent_lamports: start - end,
});
console.log(`${ok ? "ok" : "FAIL"} program ${PROGRAM_ID.toBase58()} add ${added.callback_sig?.slice(0, 8)} check ${checked.callback_sig?.slice(0, 8)} fired ${JSON.stringify(fired)} closed ${closed} secret ${secret} epoch ${cfg.watcherEpoch} spent ${start - end}`);
process.exit(ok ? 0 : 1);
