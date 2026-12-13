// Reclaims rent from every finished ion computation that still holds it. Offsets come from the
// program's recent queue transactions (the first argument of each queue instruction), so this
// also recovers computations whose offsets a crashed run never recorded.
//
//   node scripts/claim.ts [signature_limit]
import os from "node:os";
import * as arc from "@arcium-hq/client";
import { appendResult, BN, CLUSTER_OFFSET, Ion, keychain, loadKeypair, PROGRAM_ID } from "../src/ion.ts";

const QUEUE_IXS = new Set(["addStop", "sealStop", "reseal", "check", "cancelStop", "storeSecret", "sealSecret"]);
const ion = new Ion(keychain("ion-solana-devnet-rpc"), loadKeypair(`${os.homedir()}/.config/solana/ion-g2.json`));
const limit = Number(process.argv[2] || 200);

const sigs = await ion.connection.getSignaturesForAddress(PROGRAM_ID, { limit }, "confirmed");
const offsets = new Map<string, string>();
for (const s of sigs) {
  if (s.err) continue;
  const tx = await ion.connection.getTransaction(s.signature, { commitment: "confirmed", maxSupportedTransactionVersion: 0 });
  if (!tx) continue;
  const keys = tx.transaction.message.getAccountKeys({ accountKeysFromLookups: tx.meta?.loadedAddresses ?? undefined });
  for (const ix of tx.transaction.message.compiledInstructions) {
    if (!keys.get(ix.programIdIndex)?.equals(PROGRAM_ID)) continue;
    const decoded = ion.program.coder.instruction.decode(Buffer.from(ix.data));
    if (decoded && QUEUE_IXS.has(decoded.name)) offsets.set(decoded.data.computationOffset.toString(), decoded.name);
  }
}
const todo = [];
let held = 0;
for (const [off] of offsets) {
  const info = await ion.connection.getAccountInfo(arc.getComputationAccAddress(CLUSTER_OFFSET, new BN(off)), "confirmed");
  if (info && info.lamports > 0) {
    const acc = await ion.arcium.account.computationAccount.fetch(arc.getComputationAccAddress(CLUSTER_OFFSET, new BN(off)));
    if ("finalized" in acc.status) {
      todo.push(new BN(off));
      held += info.lamports;
    }
  }
}
console.log(`${offsets.size} queue instructions in the last ${sigs.length} signatures; ${todo.length} finished computations hold ${held} lamports`);
if (todo.length) {
  const claims = await ion.claimRent(todo);
  appendResult("claims.jsonl", { at: new Date().toISOString(), offsets: todo.map(String), held, claims });
  console.log(JSON.stringify(claims));
}
process.exit(0);
