// Relayer upkeep: releases closed funding batches through a FundingRoute, reclaims Arcium
// computation rent (1.6 to 1.7 million lamports per computation, G0) and op rent.
import anchorPkg from "@anchor-lang/core";
import * as arc from "@arcium-hq/client";
import { PublicKey, Transaction } from "@solana/web3.js";
import { CLUSTER_OFFSET, readState, writeState } from "./config.js";
import type { FundingRoute } from "./routes.js";
import { BATCH_SIZE, type ShieldClient } from "./shield.js";

const { BN } = anchorPkg as typeof import("@anchor-lang/core");
const FUNDING_APPROVED = 1;
const FUNDING_RELEASED = 2;

export type Journal = Record<string, { state: "releasing" | "done" | "check"; receipt?: unknown; at: string }>;
export type Computation = { offset: string; op: string; circuit: string; sentAt: number; claimed?: boolean; closed?: boolean };

/** Records a queued computation so its rent can be reclaimed later. */
export function recordComputation(c: Computation) {
  const all = readState<Computation[]>("computations.json", []);
  all.push(c);
  writeState("computations.json", all);
}

function hex20(bytes: number[]): string {
  return "0x" + Buffer.from(bytes).toString("hex");
}

/**
 * Releases every approved funding in batches whose window has ended and that have no pending
 * computation. Idempotent across restarts through state/journal.json: a funding the chain shows
 * as released but the journal shows as unfinished is flagged for a human, never paid twice.
 */
export async function runBatches(client: ShieldClient, pool: PublicKey, route: FundingRoute, log = console.log) {
  const journal = readState<Journal>("journal.json", {});
  const current = await client.currentBatch(pool);
  const batches = await (client.program.account as any).batch.all([{ dataSize: BATCH_SIZE }, { memcmp: { offset: 8, bytes: pool.toBase58() } }]);
  const receipts = [];
  const closed: { batchId: bigint; rent: number; sig: string }[] = [];
  for (const { publicKey, account: b } of batches) {
    const batchId = BigInt(b.batchId.toString());
    if (batchId >= current || b.pending !== 0) continue;
    for (let i = 0; i < b.count; i++) {
      const e = b.entries[i];
      const key = `${publicKey.toBase58()}:${i}`;
      if (e.state === FUNDING_APPROVED) {
        journal[key] = { state: "releasing", at: new Date().toISOString() };
        writeState("journal.json", journal);
        const order = { pool, batch: publicKey, batchId, index: i, size: BigInt(e.size.toString()), destination: hex20(e.destination) };
        const receipt = await route.fund(order);
        journal[key] = { state: "done", receipt, at: new Date().toISOString() };
        writeState("journal.json", journal);
        log(`released batch ${batchId} #${i} ${Number(order.size) / 1e6} USDC -> ${order.destination} via ${route.name}: ${receipt.solanaSig}`);
        receipts.push({ ...order, receipt });
      } else if (e.state === FUNDING_RELEASED && journal[key]?.state === "releasing") {
        journal[key] = { state: "check", at: new Date().toISOString() };
        writeState("journal.json", journal);
        log(`CHECK batch ${batchId} #${i}: released on chain, payment unconfirmed; verify by hand before paying again`);
      }
    }
    // Every funding left: the batch is spent, so its rent goes back to whoever paid it.
    const now = await client.fetchBatch(publicKey);
    if (now && now.entries.slice(0, now.count).every((e: { state: number }) => e.state === FUNDING_RELEASED)) {
      const rent = (await client.connection.getAccountInfo(publicKey, "confirmed"))?.lamports ?? 0;
      const sig = await client.closeBatch(pool, publicKey, now.payer);
      log(`closed batch ${batchId}: ${rent} lamports back to ${now.payer.toBase58()}: ${sig}`);
      closed.push({ batchId, rent, sig });
    }
  }
  return Object.assign(receipts, { closed });
}

/** Claims rent from finished computation accounts (8 per transaction) and closes finished ops. */
export async function reclaimRent(client: ShieldClient, log = console.log) {
  const all = readState<Computation[]>("computations.json", []);
  const arciumProgram = arc.getArciumProgram(client.program.provider as never);
  const todo: Computation[] = [];
  for (const c of all.filter((c) => !c.claimed || !c.closed)) {
    const op = await client.fetchOp(new PublicKey(c.op));
    if (op && op.state === 0) continue;
    todo.push(c);
  }
  let reclaimed = 0;
  for (let i = 0; i < todo.length; i += 8) {
    const chunk = todo.slice(i, i + 8);
    const tx = new Transaction();
    for (const c of chunk) {
      const comp = arc.getComputationAccAddress(CLUSTER_OFFSET, new BN(c.offset));
      const info = await client.connection.getAccountInfo(comp, "confirmed");
      if (!c.claimed && info && info.lamports > 0) {
        reclaimed += info.lamports;
        tx.add(
          await (arciumProgram.methods as any)
            .claimComputationRent(new BN(c.offset), CLUSTER_OFFSET)
            .accountsPartial({ signer: client.payer.publicKey, comp })
            .instruction(),
        );
      }
      const opInfo = await client.connection.getAccountInfo(new PublicKey(c.op), "confirmed");
      if (opInfo) tx.add(await client.closeOp(new PublicKey(c.op), client.payer.publicKey));
    }
    if (tx.instructions.length > 0) {
      const sig = await client.program.provider.sendAndConfirm!(tx, [], { commitment: "confirmed" });
      log(`reclaimed rent for ${chunk.length} computations: ${sig}`);
    }
    for (const c of chunk) {
      c.claimed = true;
      c.closed = true;
    }
    writeState("computations.json", all);
  }
  return reclaimed;
}
