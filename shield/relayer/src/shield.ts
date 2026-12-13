// Client for the ion_shield program: PDAs, Arcium encryption, instruction senders and op
// tracking. The relayer pays every fee; users sign only with their slot key (and a depositor
// signs its own token transfer).
import { randomBytes } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import anchorPkg from "@anchor-lang/core";
import * as arc from "@arcium-hq/client";
import { createAssociatedTokenAccountIdempotentInstruction, getAssociatedTokenAddressSync } from "@solana/spl-token";
import {
  ComputeBudgetProgram,
  Connection,
  Keypair,
  PublicKey,
  Secp256k1Program,
  SystemProgram,
  SYSVAR_INSTRUCTIONS_PUBKEY,
  TransactionMessage,
  VersionedTransaction,
  type AddressLookupTableAccount,
  type TransactionInstruction,
} from "@solana/web3.js";
import { getBytes, keccak256, type Wallet } from "ethers";
import { recordComputation } from "./batcher.js";
import { CLUSTER_OFFSET, PROGRAM_ID, sleep } from "./config.js";

const anchor = anchorPkg as typeof import("@anchor-lang/core");
const { BN } = anchor;
type BNType = InstanceType<typeof BN>;

export const IDL = JSON.parse(
  fs.readFileSync(path.resolve(path.dirname(new URL(import.meta.url).pathname), "../idl/ion_shield.json"), "utf8"),
);

export const INBOX_CAPACITY = 512;
export const INBOX_ENTRY = 56;
export const INBOX_HEADER = 8 + 32 + 4 + 4;
export const INBOX_SIZE = INBOX_HEADER + INBOX_CAPACITY * INBOX_ENTRY;
export const OP_STATE = ["pending", "done", "failed", "cancelled"] as const;
export const ROUTE_STANDIN = 0;
export const ROUTE_CCTP = 1;

export type Encrypted = { pubkey: number[]; nonce: BNType; ct: number[] };
export type SlotKeys = { slotId: bigint; owner: Keypair; viewSecret: Uint8Array; viewPub: Uint8Array };
export type Sent = { sig: string; op: PublicKey; offset: BNType; sentAt: number; confirmedAt: number };

const u64le = (n: bigint | number) => {
  const b = Buffer.alloc(8);
  b.writeBigUInt64LE(BigInt(n));
  return b;
};
const u128le = (n: bigint) => Buffer.from(arc.serializeLE(n, 16));
export const randomU128 = () => arc.deserializeLE(randomBytes(16));

/** Batch account size with the `payer` field; older batches are smaller and are skipped. */
export const BATCH_SIZE = 8 + 32 + 32 + 8 + 2 + 2 + 16 * 29 + 1;
export const RETURN_DOMAIN = Buffer.from("ion-shield close_credit v1");
export const RECLAIM_DOMAIN = Buffer.from("ion-shield reclaim_funding v1");

/** The bytes a funded address signs to attribute its return (mirrors `return_message` in lib.rs). */
export function returnMessage(pool: PublicKey, amount: bigint, enc: Encrypted): Buffer {
  return Buffer.concat([RETURN_DOMAIN, pool.toBuffer(), u64le(amount), Buffer.from(enc.pubkey), u128le(BigInt(enc.nonce.toString())), Buffer.from(enc.ct)]);
}

/** The bytes a funded address signs to take back a funding the pool never released (mirrors `reclaim_message`). */
export function reclaimMessage(pool: PublicKey, batchId: bigint, index: number, recipient: PublicKey): Buffer {
  const i = Buffer.alloc(2);
  i.writeUInt16LE(index);
  return Buffer.concat([RECLAIM_DOMAIN, pool.toBuffer(), u64le(batchId), i, recipient.toBuffer()]);
}

/** secp256k1 verify instruction: `signer` (the funded Hyperliquid key) signs `message`. */
export function returnSignatureIx(signer: Wallet, message: Buffer, instructionIndex: number): TransactionInstruction {
  const sig = signer.signingKey.sign(keccak256(message));
  return Secp256k1Program.createInstructionWithEthAddress({
    ethAddress: signer.address,
    message,
    signature: Buffer.concat([getBytes(sig.r), getBytes(sig.s)]),
    recoveryId: sig.yParity,
    instructionIndex,
  });
}

export class ShieldClient {
  readonly program: InstanceType<typeof anchor.Program>;
  private mxePub?: Uint8Array;
  private lut?: AddressLookupTableAccount;

  constructor(
    readonly connection: Connection,
    readonly payer: Keypair,
  ) {
    const provider = new anchor.AnchorProvider(connection, new anchor.Wallet(payer), {
      commitment: "confirmed",
      preflightCommitment: "confirmed",
    });
    this.program = new anchor.Program(IDL, provider);
  }

  // ---- addresses -------------------------------------------------------------------------
  pda(seeds: (Buffer | Uint8Array)[]) {
    return PublicKey.findProgramAddressSync(seeds, PROGRAM_ID)[0];
  }
  poolPda = (mint: PublicKey) => this.pda([Buffer.from("pool"), mint.toBuffer()]);
  vaultPda = (pool: PublicKey) => this.pda([Buffer.from("vault"), pool.toBuffer()]);
  mirrorPda = (pool: PublicKey) => this.pda([Buffer.from("mirror"), pool.toBuffer()]);
  slotPda = (pool: PublicKey, slotId: bigint) => this.pda([Buffer.from("slot"), pool.toBuffer(), u128le(slotId)]);
  opPda = (pool: PublicKey, offset: BNType) =>
    this.pda([Buffer.from("op"), pool.toBuffer(), u64le(BigInt(offset.toString()))]);
  receiptPda = (pool: PublicKey, nonce: bigint) => this.pda([Buffer.from("ret"), pool.toBuffer(), u128le(nonce)]);
  batchPda = (pool: PublicKey, batchId: bigint) => this.pda([Buffer.from("batch"), pool.toBuffer(), u64le(batchId)]);
  denyPda = (pool: PublicKey, who: PublicKey) => this.pda([Buffer.from("deny"), pool.toBuffer(), who.toBuffer()]);
  /** Exists once the pool released a funding to `destination`; it owns that address's return account. */
  fundedPda = (pool: PublicKey, destination: string) =>
    this.pda([Buffer.from("funded"), pool.toBuffer(), Buffer.from(getBytes(destination))]);
  /** Where returns from a funded address land: CCTP mints there, the stand-in's attest_return moves there. */
  returnAccount = (funded: PublicKey, mint: PublicKey) => getAssociatedTokenAddressSync(mint, funded, true);

  arciumAccounts(name: string, offset: BNType) {
    const compDefOffset = Buffer.from(arc.getCompDefAccOffset(name)).readUInt32LE();
    return {
      computationAccount: arc.getComputationAccAddress(CLUSTER_OFFSET, offset),
      clusterAccount: arc.getClusterAccAddress(CLUSTER_OFFSET),
      mxeAccount: arc.getMXEAccAddress(PROGRAM_ID),
      mempoolAccount: arc.getMempoolAccAddress(CLUSTER_OFFSET),
      executingPool: arc.getExecutingPoolAccAddress(CLUSTER_OFFSET),
      compDefAccount: arc.getCompDefAccAddress(PROGRAM_ID, compDefOffset),
    };
  }

  // ---- encryption ------------------------------------------------------------------------
  async mxePublicKey(): Promise<Uint8Array> {
    for (let i = 0; !this.mxePub && i < 20; i++) {
      try {
        this.mxePub = (await arc.getMXEPublicKey(this.program.provider as never, PROGRAM_ID)) ?? undefined;
      } catch {
        /* keygen not finished yet */
      }
      if (!this.mxePub) await sleep(3000);
    }
    if (!this.mxePub) throw new Error("MXE public key not available");
    return this.mxePub;
  }

  private async cipherFor(secret: Uint8Array) {
    return new arc.RescueCipher(arc.x25519.getSharedSecret(secret, await this.mxePublicKey()));
  }

  /** Encrypts a slot id under a one-time key, for deposit_credit and close_credit. */
  async encryptSlotId(slotId: bigint): Promise<Encrypted> {
    const secret = arc.x25519.utils.randomSecretKey();
    const nonce = randomBytes(16);
    const [ct] = (await this.cipherFor(secret)).encrypt([slotId], nonce);
    return { pubkey: Array.from(arc.x25519.getPublicKey(secret)), nonce: new BN(arc.deserializeLE(nonce).toString()), ct };
  }

  newSlotKeys(): SlotKeys {
    const viewSecret = arc.x25519.utils.randomSecretKey();
    return { slotId: randomU128(), owner: Keypair.generate(), viewSecret, viewPub: arc.x25519.getPublicKey(viewSecret) };
  }

  /** Decrypts a slot's balance with the owner's view key secret. */
  async decryptBalance(slot: PublicKey, viewSecret: Uint8Array): Promise<bigint> {
    const s = await this.fetchSlot(slot);
    const nonce = Buffer.from(arc.serializeLE(BigInt(s.nonce.toString()), 16));
    const [b] = (await this.cipherFor(viewSecret)).decrypt([s.balanceCt], nonce);
    return b;
  }

  // ---- reads -----------------------------------------------------------------------------
  fetchPool = (pool: PublicKey) => (this.program.account as any).pool.fetch(pool, "confirmed");
  fetchSlot = (slot: PublicKey) => (this.program.account as any).slot.fetch(slot, "confirmed");
  fetchOp = (op: PublicKey) => (this.program.account as any).op.fetchNullable(op, "confirmed");
  fetchBatch = (batch: PublicKey) => (this.program.account as any).batch.fetchNullable(batch, "confirmed");

  async inbox(inbox: PublicKey) {
    const info = await this.connection.getAccountInfo(inbox, "confirmed");
    if (!info) throw new Error("inbox missing");
    const d = info.data;
    const count = d.readUInt32LE(40);
    const entries = [];
    for (let i = 0; i < count; i++) {
      const o = INBOX_HEADER + i * INBOX_ENTRY;
      entries.push({ index: i, ct: d.subarray(o + 16, o + 48).toString("hex"), amount: d.readBigUInt64LE(o + 48) });
    }
    return { count, pending: d.readUInt32LE(44), entries };
  }

  async currentBatch(pool: PublicKey): Promise<bigint> {
    const p = await this.fetchPool(pool);
    const slot = await this.connection.getSlot("confirmed");
    const t = (await this.connection.getBlockTime(slot)) ?? Math.floor(Date.now() / 1000);
    return BigInt(Math.floor(t / Number(p.batchInterval.toString())));
  }

  /** Waits until a queued computation's callback has landed (op leaves "pending"). */
  // Arcium devnet callbacks usually land in about 4 s; one took 124 s on 2026-12-13.
  async waitOp(op: PublicKey, timeoutMs = 300_000): Promise<{ state: string; at: number }> {
    const t0 = Date.now();
    while (Date.now() - t0 < timeoutMs) {
      const o = await this.fetchOp(op);
      if (o && o.state !== 0) return { state: OP_STATE[o.state], at: Date.now() };
      await sleep(250);
    }
    throw new Error(`op ${op.toBase58()} still pending after ${timeoutMs} ms`);
  }

  // ---- sends -----------------------------------------------------------------------------
  /** The MXE's address lookup table (Arcium accounts, the instructions sysvar). */
  async lookupTable(): Promise<AddressLookupTableAccount> {
    if (!this.lut) {
      const arciumProgram = arc.getArciumProgram(this.program.provider as never);
      const mxe = await (arciumProgram.account as any).mxeAccount.fetch(arc.getMXEAccAddress(PROGRAM_ID));
      const lut = (await this.connection.getAddressLookupTable(arc.getLookupTableAddress(PROGRAM_ID, mxe.lutOffsetSlot))).value;
      if (!lut) throw new Error("MXE lookup table missing");
      this.lut = lut;
    }
    return this.lut;
  }

  // v0 with the MXE lookup table: a signed close_credit is over 1,232 bytes as a legacy transaction.
  private async send(ixs: TransactionInstruction[], signers: Keypair[], op: PublicKey, offset: BNType, circuit: string): Promise<Sent> {
    const { blockhash, lastValidBlockHeight } = await this.connection.getLatestBlockhash("confirmed");
    const message = new TransactionMessage({
      payerKey: this.payer.publicKey,
      recentBlockhash: blockhash,
      instructions: [ComputeBudgetProgram.setComputeUnitLimit({ units: 400_000 }), ...ixs],
    }).compileToV0Message([await this.lookupTable()]);
    const tx = new VersionedTransaction(message);
    tx.sign([this.payer, ...signers]);
    const sentAt = Date.now();
    const sig = await this.connection.sendRawTransaction(tx.serialize(), { skipPreflight: false });
    const res = await this.connection.confirmTransaction({ signature: sig, blockhash, lastValidBlockHeight }, "confirmed");
    if (res.value.err) throw new Error(`tx ${sig} failed: ${JSON.stringify(res.value.err)}`);
    recordComputation({ offset: offset.toString(), op: op.toBase58(), circuit, sentAt });
    return { sig, op, offset, sentAt, confirmedAt: Date.now() };
  }

  async openSlot(pool: PublicKey, inbox: PublicKey, k: SlotKeys, cursor: number) {
    const nonce = randomBytes(16);
    const [zero] = (await this.cipherFor(k.viewSecret)).encrypt([0n], nonce);
    return this.program.methods
      .openSlot(new BN(k.slotId.toString()), Array.from(k.viewPub), new BN(arc.deserializeLE(nonce).toString()), zero, cursor)
      .accountsPartial({ payer: this.payer.publicKey, owner: k.owner.publicKey, shieldPool: pool, inbox })
      .signers([k.owner])
      .rpc({ commitment: "confirmed" });
  }

  async deposit(pool: PublicKey, depositor: Keypair, amount: bigint, slotId: bigint): Promise<Sent> {
    const p = await this.fetchPool(pool);
    const offset = new BN(randomBytes(8), "hex");
    const op = this.opPda(pool, offset);
    const enc = await this.encryptSlotId(slotId);
    const ix = await this.program.methods
      .deposit(offset, new BN(amount.toString()), enc.pubkey, enc.nonce, enc.ct)
      .accountsPartial({
        payer: this.payer.publicKey,
        depositor: depositor.publicKey,
        depositorToken: getAssociatedTokenAddressSync(p.mint, depositor.publicKey),
        shieldPool: pool,
        vault: p.vault,
        inbox: p.inbox,
        ...this.arciumAccounts("deposit_credit", offset),
      })
      .instruction();
    return this.send([ix], [depositor], op, offset, "deposit_credit");
  }

  /**
   * Credits a return to the slot `slotId` by encrypted id. `funded` is the position's Hyperliquid
   * key: it signs the exact credit, and the program refuses a credit it did not sign. In the app
   * the phone holds that key and sends the signature; `signer` lets a test sign with another key.
   */
  async closeCredit(pool: PublicKey, amount: bigint, slotId: bigint, funded: Wallet, signer: Wallet = funded): Promise<Sent> {
    const p = await this.fetchPool(pool);
    const offset = new BN(randomBytes(8), "hex");
    const op = this.opPda(pool, offset);
    const enc = await this.encryptSlotId(slotId);
    const destination = Array.from(getBytes(funded.address));
    const marker = this.fundedPda(pool, funded.address);
    const sigIx = returnSignatureIx(signer, returnMessage(pool, amount, enc), 1); // index 0 is the compute budget
    const ix = await this.program.methods
      .closeCredit(offset, new BN(amount.toString()), enc.pubkey, enc.nonce, enc.ct, destination)
      .accountsPartial({
        payer: this.payer.publicKey,
        shieldPool: pool,
        vault: p.vault,
        funded: marker,
        returnToken: this.returnAccount(marker, p.mint),
        inbox: p.inbox,
        receipt: this.receiptPda(pool, BigInt(enc.nonce.toString())),
        instructionsSysvar: SYSVAR_INSTRUCTIONS_PUBKEY,
        ...this.arciumAccounts("close_credit", offset),
      })
      .instruction();
    return this.send([sigIx, ix], [], op, offset, "close_credit");
  }

  /**
   * TESTNET STAND-IN: the pool authority vouches that `destination` sent `amount` back to the
   * treasury on Hyperliquid and moves that much from the mirror into the address's return account.
   */
  async attestReturn(pool: PublicKey, destination: string, amount: bigint) {
    const p = await this.fetchPool(pool);
    const marker = this.fundedPda(pool, destination);
    const returnToken = this.returnAccount(marker, p.mint);
    return this.program.methods
      .attestReturn(Array.from(getBytes(destination)), new BN(amount.toString()))
      .accountsPartial({ authority: this.payer.publicKey, shieldPool: pool, mirror: p.mirror, funded: marker, returnToken })
      .preInstructions([createAssociatedTokenAccountIdempotentInstruction(this.payer.publicKey, returnToken, marker, p.mint)])
      .rpc({ commitment: "confirmed" });
  }

  /**
   * Rescue for a funding nobody released: after RECLAIM_WINDOWS windows the funded address signs
   * and the funding's size goes to `recipient`. Any fee payer; the authority is not needed.
   */
  async reclaimFunding(pool: PublicKey, batch: PublicKey, index: number, recipient: PublicKey, signer: Wallet) {
    const p = await this.fetchPool(pool);
    const b = await this.fetchBatch(batch);
    if (!b) throw new Error("no such batch");
    const sigIx = returnSignatureIx(signer, reclaimMessage(pool, BigInt(b.batchId.toString()), index, recipient), 0);
    return this.program.methods
      .reclaimFunding(index)
      .accountsPartial({ shieldPool: pool, batch, vault: p.vault, recipient, instructionsSysvar: SYSVAR_INSTRUCTIONS_PUBKEY })
      .preInstructions([sigIx])
      .rpc({ commitment: "confirmed" });
  }

  /** Returns a spent batch's rent to the payer of its first request. */
  async closeBatch(pool: PublicKey, batch: PublicKey, payer: PublicKey) {
    return this.program.methods.closeBatch().accountsPartial({ shieldPool: pool, batch, payer }).rpc({ commitment: "confirmed" });
  }

  async absorb(pool: PublicKey, slot: PublicKey, owner: Keypair): Promise<Sent> {
    const p = await this.fetchPool(pool);
    const offset = new BN(randomBytes(8), "hex");
    const op = this.opPda(pool, offset);
    const ix = await this.program.methods
      .absorb(offset)
      .accountsPartial({
        payer: this.payer.publicKey,
        owner: owner.publicKey,
        shieldPool: pool,
        inbox: p.inbox,
        slot,
        ...this.arciumAccounts("absorb", offset),
      })
      .instruction();
    return this.send([ix], [owner], op, offset, "absorb");
  }

  /** Reads every unread inbox window into the slot, one computation per window. */
  async absorbAll(pool: PublicKey, slot: PublicKey, owner: Keypair): Promise<Sent[]> {
    const done: Sent[] = [];
    const p = await this.fetchPool(pool);
    for (;;) {
      const [s, ib] = [await this.fetchSlot(slot), await this.inbox(p.inbox)];
      if (s.cursor >= ib.count) return done;
      const sent = await this.absorb(pool, slot, owner);
      const r = await this.waitOp(sent.op);
      if (r.state !== "done") throw new Error(`absorb ${sent.sig} ended ${r.state}`);
      done.push(sent);
    }
  }

  async fundRequest(pool: PublicKey, slot: PublicKey, owner: Keypair, size: bigint, destination: string): Promise<Sent & { batchId: bigint }> {
    const p = await this.fetchPool(pool);
    const offset = new BN(randomBytes(8), "hex");
    const op = this.opPda(pool, offset);
    const batchId = await this.currentBatch(pool);
    const dest = Array.from(Buffer.from(destination.replace(/^0x/, ""), "hex"));
    if (dest.length !== 20) throw new Error("destination must be a 20-byte address");
    const ix = await this.program.methods
      .fundRequest(offset, new BN(size.toString()), dest, new BN(batchId.toString()))
      .accountsPartial({
        payer: this.payer.publicKey,
        owner: owner.publicKey,
        shieldPool: pool,
        inbox: p.inbox,
        slot,
        ...this.arciumAccounts("fund_request", offset),
      })
      .instruction();
    return { ...(await this.send([ix], [owner], op, offset, "fund_request")), batchId };
  }

  async withdraw(pool: PublicKey, slot: PublicKey, owner: Keypair, amount: bigint, recipient: PublicKey): Promise<Sent> {
    const p = await this.fetchPool(pool);
    const offset = new BN(randomBytes(8), "hex");
    const op = this.opPda(pool, offset);
    const ix = await this.program.methods
      .withdraw(offset, new BN(amount.toString()))
      .accountsPartial({
        payer: this.payer.publicKey,
        owner: owner.publicKey,
        shieldPool: pool,
        inbox: p.inbox,
        slot,
        recipient,
        vault: p.vault,
        ...this.arciumAccounts("withdraw", offset),
      })
      .instruction();
    return this.send([ix], [owner], op, offset, "withdraw");
  }

  async releaseStandin(pool: PublicKey, batch: PublicKey, index: number) {
    const p = await this.fetchPool(pool);
    const b = await this.fetchBatch(batch);
    if (!b) throw new Error("no such batch");
    const destination = Array.from(b.entries[index].destination as number[]);
    return this.program.methods
      .releaseStandin(index, destination)
      .accountsPartial({ authority: this.payer.publicKey, shieldPool: pool, batch, vault: p.vault, mirror: p.mirror })
      .rpc({ commitment: "confirmed" });
  }

  async closeOp(op: PublicKey, payer: PublicKey) {
    return this.program.methods.closeOp().accountsPartial({ op, payer }).instruction();
  }

  /** Creates the pool. The inbox is a large zero-copy account the client allocates. */
  async initPool(mint: PublicKey, sizes: bigint[], batchInterval: number, route: number) {
    const inbox = Keypair.generate();
    const rent = await this.connection.getMinimumBalanceForRentExemption(INBOX_SIZE);
    const create = SystemProgram.createAccount({
      fromPubkey: this.payer.publicKey,
      newAccountPubkey: inbox.publicKey,
      lamports: rent,
      space: INBOX_SIZE,
      programId: PROGRAM_ID,
    });
    const sig = await this.program.methods
      .initPool(sizes.map((s) => new BN(s.toString())), new BN(batchInterval), route)
      .accountsPartial({ authority: this.payer.publicKey, mint, inbox: inbox.publicKey })
      .preInstructions([create])
      .signers([inbox])
      .rpc({ commitment: "confirmed" });
    return { sig, pool: this.poolPda(mint), inbox: inbox.publicKey };
  }

  async initCompDef(name: string, url: string) {
    const arciumProgram = arc.getArciumProgram(this.program.provider as never);
    const mxeAccount = arc.getMXEAccAddress(PROGRAM_ID);
    const mxe = await (arciumProgram.account as any).mxeAccount.fetch(mxeAccount);
    const compDefAccount = this.arciumAccounts(name, new BN(0)).compDefAccount;
    if (await this.connection.getAccountInfo(compDefAccount)) return null;
    const method = name.replace(/_([a-z])/g, (_, c) => c.toUpperCase());
    return (this.program.methods as any)[`init${method[0].toUpperCase()}${method.slice(1)}CompDef`](url)
      .accountsPartial({
        payer: this.payer.publicKey,
        mxeAccount,
        compDefAccount,
        addressLookupTable: arc.getLookupTableAddress(PROGRAM_ID, mxe.lutOffsetSlot),
      })
      .rpc({ commitment: "confirmed" });
  }
}
