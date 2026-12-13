// Ion Shield bridge: the HTTP face of the Shield relayer, for the iPhone app on the simulator.
// TEST ONLY (devnet, Hyperliquid testnet). The production Shield relayer has no HTTP API yet; this
// file is its stand-in until it does (ios/NOTES.md, "Shield bridge").
//
// The split matches the design (docs/shield.md): the bridge holds only relayer keys (fee payer and
// pool authority, the stand-in treasury); the phone holds every user secret (slot key, view key,
// slot id, deposit and withdraw keys, each position's Hyperliquid key) and does every encryption.
// The bridge builds a transaction, signs it as fee payer, and returns the message; the phone checks
// the message (program, instruction, its own arguments) before it signs.
//
//   ios/bridge/run.sh             (127.0.0.1:8788)
import { randomBytes } from "node:crypto";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { readFileSync } from "node:fs";
import anchorPkg from "@anchor-lang/core";
import { createAssociatedTokenAccountIdempotent, getAssociatedTokenAddressSync, mintTo } from "@solana/spl-token";
import {
  ComputeBudgetProgram,
  Connection,
  PublicKey,
  Secp256k1Program,
  SYSVAR_INSTRUCTIONS_PUBKEY,
  TransactionMessage,
  VersionedTransaction,
  type TransactionInstruction,
} from "@solana/web3.js";
import { authority, readState, rpcUrl, usdc, writeState } from "../../shield/relayer/src/config.js";
import { reclaimRent, recordComputation, runBatches } from "../../shield/relayer/src/batcher.js";
import * as hl from "../../shield/relayer/src/hyperliquid.js";
import { StandInRoute } from "../../shield/relayer/src/routes.js";
import { screenDeposit } from "../../shield/relayer/src/screening.js";
import { returnMessage, ShieldClient } from "../../shield/relayer/src/shield.js";

const { BN } = anchorPkg as unknown as { BN: any };
const PORT = Number(process.env.ION_SHIELD_BRIDGE_PORT ?? 8788);
const FAUCET_USDC = 1_000;
const STANDIN = JSON.parse(readFileSync(new URL("../../shield/evidence/standin-pool.json", import.meta.url), "utf8"));

const connection = new Connection(rpcUrl(), "confirmed");
const payer = authority();
const client = new ShieldClient(connection, payer);
const route = new StandInRoute(client);
const pool = new PublicKey(STANDIN.pool);
const mint = new PublicKey(STANDIN.mint);
const inbox = new PublicKey(STANDIN.inbox);
const treasury = route.treasury().address.toLowerCase();

const log = (...a: unknown[]) => console.log(new Date().toISOString().slice(11, 19), ...a);
const HEX = (n: number) => new RegExp(`^[0-9a-f]{${2 * n}}$`);
const DEC = /^\d{1,39}$/;
function need(ok: boolean, what: string): asserts ok {
  if (!ok) throw new Error(`bad request: ${what}`);
}
const key = (hex: string) => new PublicKey(Buffer.from(hex, "hex"));
const bytes = (hex: string) => Array.from(Buffer.from(hex, "hex"));

// ---- prepared transactions --------------------------------------------------------------------
type Pending = { tx: VersionedTransaction; signer: PublicKey; op?: PublicKey; offset?: any; circuit?: string; extra: Record<string, unknown>; at: number };
const pending = new Map<string, Pending>();
const PENDING_MS = 60_000;

async function build(ixs: TransactionInstruction[], lookup: boolean): Promise<VersionedTransaction> {
  const { blockhash, lastValidBlockHeight } = await connection.getLatestBlockhash("confirmed");
  const message = new TransactionMessage({
    payerKey: payer.publicKey,
    recentBlockhash: blockhash,
    instructions: [ComputeBudgetProgram.setComputeUnitLimit({ units: 400_000 }), ...ixs],
  }).compileToV0Message(lookup ? [await client.lookupTable()] : []);
  const tx = new VersionedTransaction(message);
  tx.sign([payer]);
  expiry.set(blockhash, lastValidBlockHeight);
  return tx;
}
const expiry = new Map<string, number>();

function hold(p: Omit<Pending, "at">) {
  const id = randomBytes(12).toString("hex");
  pending.set(id, { ...p, at: Date.now() });
  for (const [k, v] of pending) if (Date.now() - v.at > PENDING_MS) pending.delete(k);
  return { tx_id: id, message: Buffer.from(p.tx.message.serialize()).toString("hex"), signer: p.signer.toBase58(), ...p.extra };
}

async function sendAndWait(tx: VersionedTransaction, op?: PublicKey, offset?: any, circuit?: string) {
  const blockhash = tx.message.recentBlockhash;
  const lastValidBlockHeight = expiry.get(blockhash)!;
  const sentAt = Date.now();
  const sig = await connection.sendRawTransaction(tx.serialize(), { skipPreflight: false });
  const res = await connection.confirmTransaction({ signature: sig, blockhash, lastValidBlockHeight }, "confirmed");
  if (res.value.err) throw new Error(`transaction failed: ${JSON.stringify(res.value.err)}`);
  if (!op) return { sig, confirmed_ms: Date.now() - sentAt };
  recordComputation({ offset: offset.toString(), op: op.toBase58(), circuit: circuit!, sentAt });
  const r = await client.waitOp(op);
  const o = await client.fetchOp(op);
  const approved = r.state === "done" && o ? await approval(circuit!, o) : null;
  return { sig, op: op.toBase58(), state: r.state, valid: approved ?? o?.valid ?? null, confirmed_ms: Date.now() - sentAt };
}

/** `Op.valid` is the count of inbox entries the circuit read, not its verdict. A fund_request was
 * approved when its callback added the funding to the batch; a withdrawal when the fresh
 * recipient account (`Op.refund_to`) received the amount. 1 approved, 0 refused. */
async function approval(circuit: string, o: any): Promise<number | null> {
  if (circuit === "fund_request") {
    const b = await client.fetchBatch(o.batch);
    const dest = Buffer.from(o.destination);
    const hit = (b?.entries ?? []).slice(0, b?.count ?? 0)
      .some((e: any) => Buffer.from(e.destination).equals(dest) && e.size.toString() === o.amount.toString());
    return hit ? 1 : 0;
  }
  if (circuit === "withdraw") {
    const bal = await connection.getTokenAccountBalance(o.refundTo, "confirmed").catch(() => null);
    return bal && BigInt(bal.value.amount) >= BigInt(o.amount.toString()) ? 1 : 0;
  }
  return null;
}

function arcium(name: string) {
  const offset = new BN(randomBytes(8), "hex");
  return { offset, op: client.opPda(pool, offset), accounts: client.arciumAccounts(name, offset) };
}

// ---- handlers ---------------------------------------------------------------------------------
type Handler = (b: any, param?: string) => Promise<unknown>;
const routes: Record<string, Handler> = {};

routes["GET /info"] = async () => {
  const p = await client.fetchPool(pool);
  const ib = await client.inbox(inbox);
  return {
    program: client.program.programId.toBase58(), pool: pool.toBase58(), mint: mint.toBase58(), inbox: inbox.toBase58(),
    vault: p.vault.toBase58(), payer: payer.publicKey.toBase58(), treasury,
    sizes: p.sizes.map((s: any) => s.toString()), interval: Number(p.batchInterval.toString()), inbox_count: ib.count,
    mxe_x25519: Buffer.from(await client.mxePublicKey()).toString("hex"),
  };
};

routes["GET /slot"] = async (_b, slotId) => {
  need(!!slotId && DEC.test(slotId), "slot id");
  const address = client.slotPda(pool, BigInt(slotId));
  const info = await connection.getAccountInfo(address, "confirmed");
  if (!info) return { exists: false, address: address.toBase58() };
  const s = await client.fetchSlot(address);
  const ib = await client.inbox(inbox);
  return {
    exists: true, address: address.toBase58(), owner: s.owner.toBase58(), cursor: s.cursor, inbox_count: ib.count,
    nonce: s.nonce.toString(), balance_ct: Buffer.from(s.balanceCt).toString("hex"), busy: s.busy,
  };
};

routes["GET /wallet"] = async (_b, owner) => {
  need(!!owner && HEX(32).test(owner), "owner");
  const ata = getAssociatedTokenAddressSync(mint, key(owner));
  const bal = await connection.getTokenAccountBalance(ata, "confirmed").catch(() => null);
  return { ata: ata.toBase58(), amount: bal?.value.amount ?? "0" };
};

// Test USDC from the stand-in mint (the pool authority is its mint authority). Devnet only.
routes["POST /faucet"] = async (b) => {
  need(HEX(32).test(b.owner ?? ""), "owner");
  const ata = await createAssociatedTokenAccountIdempotent(connection, payer, mint, key(b.owner));
  const sig = await mintTo(connection, payer, mint, ata, payer, usdc(FAUCET_USDC));
  log(`faucet ${FAUCET_USDC} test USDC -> ${ata.toBase58()}`);
  return { ata: ata.toBase58(), sig, amount: usdc(FAUCET_USDC).toString() };
};

routes["POST /prepare/open_slot"] = async (b) => {
  need(DEC.test(b.slot_id ?? "") && HEX(32).test(b.view_pub ?? "") && DEC.test(b.nonce ?? "") && HEX(32).test(b.zero_ct ?? "") && HEX(32).test(b.owner ?? "") && Number.isInteger(b.cursor), "slot_id, view_pub, nonce, zero_ct, owner, cursor");
  const ix = await client.program.methods
    .openSlot(new BN(b.slot_id), bytes(b.view_pub), new BN(b.nonce), bytes(b.zero_ct), b.cursor)
    .accountsPartial({ payer: payer.publicKey, owner: key(b.owner), shieldPool: pool, inbox })
    .instruction();
  return hold({ tx: await build([ix], false), signer: key(b.owner), extra: { slot: client.slotPda(pool, BigInt(b.slot_id)).toBase58() } });
};

routes["POST /prepare/deposit"] = async (b) => {
  need(HEX(32).test(b.depositor ?? "") && DEC.test(b.amount ?? "") && HEX(32).test(b.pubkey ?? "") && DEC.test(b.nonce ?? "") && HEX(32).test(b.ct ?? ""), "depositor, amount, pubkey, nonce, ct");
  const depositor = key(b.depositor);
  const screen = screenDeposit(depositor.toBase58());
  if (!screen.allowed) throw new Error("This address may not deposit.");
  const p = await client.fetchPool(pool);
  const a = arcium("deposit_credit");
  const ix = await client.program.methods
    .deposit(a.offset, new BN(b.amount), bytes(b.pubkey), new BN(b.nonce), bytes(b.ct))
    .accountsPartial({ payer: payer.publicKey, depositor, depositorToken: getAssociatedTokenAddressSync(mint, depositor), shieldPool: pool, vault: p.vault, inbox: p.inbox, ...a.accounts })
    .instruction();
  return hold({ tx: await build([ix], true), signer: depositor, op: a.op, offset: a.offset, circuit: "deposit_credit", extra: {} });
};

async function slotIx(kind: "absorb" | "fund_request" | "withdraw", b: any) {
  need(DEC.test(b.slot_id ?? "") && HEX(32).test(b.owner ?? ""), "slot_id, owner");
  const p = await client.fetchPool(pool);
  const slot = client.slotPda(pool, BigInt(b.slot_id));
  const a = arcium(kind);
  const base = { payer: payer.publicKey, owner: key(b.owner), shieldPool: pool, inbox: p.inbox, slot, ...a.accounts };
  const extra: Record<string, unknown> = {};
  let ix: TransactionInstruction;
  if (kind === "absorb") {
    ix = await client.program.methods.absorb(a.offset).accountsPartial(base).instruction();
  } else if (kind === "fund_request") {
    need(DEC.test(b.size ?? "") && /^0x[0-9a-f]{40}$/.test(b.destination ?? ""), "size, destination");
    const batchId = await client.currentBatch(pool);
    extra.batch_id = batchId.toString();
    ix = await client.program.methods
      .fundRequest(a.offset, new BN(b.size), bytes(b.destination.slice(2)), new BN(batchId.toString()))
      .accountsPartial(base)
      .instruction();
  } else {
    need(DEC.test(b.amount ?? "") && HEX(32).test(b.recipient_owner ?? ""), "amount, recipient_owner");
    const recipient = await createAssociatedTokenAccountIdempotent(connection, payer, mint, key(b.recipient_owner));
    extra.recipient = recipient.toBase58();
    ix = await client.program.methods
      .withdraw(a.offset, new BN(b.amount))
      .accountsPartial({ ...base, recipient, vault: p.vault })
      .instruction();
  }
  return hold({ tx: await build([ix], true), signer: key(b.owner), op: a.op, offset: a.offset, circuit: kind, extra });
}
routes["POST /prepare/absorb"] = (b) => slotIx("absorb", b);
routes["POST /prepare/fund_request"] = (b) => slotIx("fund_request", b);
routes["POST /prepare/withdraw"] = (b) => slotIx("withdraw", b);

routes["POST /submit"] = async (b) => {
  need(HEX(12).test(b.tx_id ?? "") && HEX(64).test(b.signature ?? ""), "tx_id, signature");
  const p = pending.get(b.tx_id);
  if (!p) throw new Error("This request expired. Try again.");
  pending.delete(b.tx_id);
  p.tx.addSignature(p.signer, Buffer.from(b.signature, "hex"));
  return { ...(await sendAndWait(p.tx, p.op, p.offset, p.circuit)), ...p.extra };
};

// A return: the funded address D sent its USDC to the stand-in treasury on Hyperliquid and signs
// the credit. The authority vouches for the amount only after it sees that transfer in D's ledger,
// and credits each transfer once (state/bridge-returns.json). Requests for one address run one
// at a time, and a transfer's record is dropped only when no credit can have landed: the
// close_credit transaction never created its Op, or its computation ended other than done.
const returnLocks = new Map<string, Promise<unknown>>();
routes["POST /close_credit"] = (b) => {
  const prev = returnLocks.get(b?.destination) ?? Promise.resolve();
  const run = prev.catch(() => {}).then(() => closeCredit(b));
  returnLocks.set(b?.destination, run);
  return run;
};

async function closeCredit(b: any) {
  need(DEC.test(b.amount ?? "") && HEX(32).test(b.pubkey ?? "") && DEC.test(b.nonce ?? "") && HEX(32).test(b.ct ?? "") && /^0x[0-9a-f]{40}$/.test(b.destination ?? "") && HEX(64).test(b.signature ?? "") && (b.recovery_id === 0 || b.recovery_id === 1), "amount, pubkey, nonce, ct, destination, signature, recovery_id");
  const credited = readState<Record<string, string>>("bridge-returns.json", {});
  const ledger = await hl.ledger(b.destination);
  const transfer = ledger.find((u: any) =>
    u.delta?.type === "internalTransfer" && u.delta.user?.toLowerCase() === b.destination && u.delta.destination?.toLowerCase() === treasury &&
    usdc(Number(u.delta.usdc)).toString() === b.amount && !credited[u.hash]);
  if (!transfer) {
    const open = ledger.some((u: any) => u.delta?.type === "internalTransfer" && u.delta.user?.toLowerCase() === b.destination &&
      usdc(Number(u.delta.usdc)).toString() === b.amount && String(credited[u.hash] ?? "").startsWith("pending"));
    if (open) throw new Error("That return is still being credited. Try again in a minute.");
    throw new Error("No uncredited transfer of that amount from this address to the pool yet.");
  }
  const enc = { pubkey: bytes(b.pubkey), nonce: new BN(b.nonce), ct: bytes(b.ct) };
  const message = returnMessage(pool, BigInt(b.amount), enc);
  const sigIx = Secp256k1Program.createInstructionWithEthAddress({
    ethAddress: b.destination, message, signature: Buffer.from(b.signature, "hex"), recoveryId: b.recovery_id, instructionIndex: 1,
  });
  const p = await client.fetchPool(pool);
  const a = arcium("close_credit");
  const ix = await client.program.methods
    .closeCredit(a.offset, new BN(b.amount), enc.pubkey, enc.nonce, enc.ct, bytes(b.destination.slice(2)))
    .accountsPartial({
      authority: payer.publicKey, shieldPool: pool, vault: p.vault, mirror: p.mirror, inbox: p.inbox,
      receipt: client.receiptPda(pool, BigInt(b.nonce)), instructionsSysvar: SYSVAR_INSTRUCTIONS_PUBKEY, ...a.accounts,
    })
    .instruction();
  const tx = await build([sigIx, ix], true);
  credited[transfer.hash] = `pending:${a.op.toBase58()}`;
  writeState("bridge-returns.json", credited);
  let r;
  try {
    r = await sendAndWait(tx, a.op, a.offset, "close_credit");
  } catch (e) {
    // A timeout after the transaction landed keeps the record: crediting again would pay twice.
    if (!(await client.fetchOp(a.op).catch(() => null))) {
      delete credited[transfer.hash];
      writeState("bridge-returns.json", credited);
    }
    throw e;
  }
  if (r.state !== "done") {
    // The computation failed and the mirror was refunded: the transfer can be credited again.
    delete credited[transfer.hash];
    writeState("bridge-returns.json", credited);
    throw new Error(`The pool's credit computation ended ${r.state}. Tap Return funds again.`);
  }
  credited[transfer.hash] = r.sig;
  writeState("bridge-returns.json", credited);
  return { ...r, hl_hash: transfer.hash };
}

// ---- server -----------------------------------------------------------------------------------
async function body(req: IncomingMessage): Promise<any> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const c of req) {
    size += (c as Buffer).length;
    if (size > 64 * 1024) throw new Error("body over 64 KiB");
    chunks.push(c as Buffer);
  }
  return chunks.length ? JSON.parse(Buffer.concat(chunks).toString("utf8")) : {};
}

function reply(res: ServerResponse, status: number, data: unknown) {
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify(data, (_k, v) => (typeof v === "bigint" ? v.toString() : v)));
}

createServer(async (req, res) => {
  const url = new URL(req.url ?? "/", "http://127.0.0.1");
  const [, first, second] = url.pathname.split("/");
  const exact = `${req.method} ${url.pathname}`;
  const param = `${req.method} /${first}`;
  const handler = routes[exact] ?? (second ? routes[param] : undefined);
  if (!handler) return reply(res, 404, { error: "no route" });
  const t0 = Date.now();
  try {
    const out = await handler(req.method === "POST" ? await body(req) : {}, routes[exact] ? undefined : decodeURIComponent(second));
    reply(res, 200, out);
    log(exact.slice(0, 48), 200, `${Date.now() - t0} ms`);
  } catch (e) {
    const msg = String((e as Error).message ?? e).slice(0, 300);
    reply(res, 400, { error: msg });
    log(exact.slice(0, 48), 400, msg.slice(0, 160));
  }
}).listen(PORT, "127.0.0.1", () => log(`shield bridge on 127.0.0.1:${PORT}, pool ${pool.toBase58()}, treasury ${treasury}`));

// A stray rejection inside a dependency (a devnet RPC fetch that hung for 300 s) must not take
// the bridge down mid-computation, as relayer/src/main.ts does too.
process.on("unhandledRejection", (e) => log("unhandled:", String((e as Error)?.message ?? e).slice(0, 200)));

// The relayer's batch loop: release closed windows (stand-in route), then reclaim Arcium rent.
let busy = false;
let lastReclaim = 0;
setInterval(async () => {
  if (busy) return;
  busy = true;
  try {
    await runBatches(client, pool, route, log);
    if (Date.now() - lastReclaim > 120_000) {
      lastReclaim = Date.now();
      await reclaimRent(client, () => {});
    }
  } catch (e) {
    log("batch loop:", String((e as Error).message ?? e).slice(0, 200));
  } finally {
    busy = false;
  }
}, 5_000);

