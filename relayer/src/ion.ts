// Ion relayer library: PDAs, stop encryption and sealed-stop unpacking, queue -> callback ->
// rent claim for the ion program's Arcium computations, and Pyth pull updates for post_window.
// The contract is docs/g2-design.md. Runs on Node 26 with type stripping (no build step).
import anchorPkg from "@anchor-lang/core";
import * as arc from "@arcium-hq/client";
import {
  ComputeBudgetProgram,
  Connection,
  Keypair,
  PublicKey,
  Transaction,
  type TransactionInstruction,
} from "@solana/web3.js";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import fs from "node:fs";
import { createRequire } from "node:module";
import { checkRpcUrl, network, required } from "../../config/networks.ts";

const anchor = anchorPkg;
export const BN = anchor.BN;
type BNType = InstanceType<typeof anchor.BN>;

/** The deployment this process talks to: ION_NETWORK (devnet, staging, mainnet), devnet by default. */
export const NET = network();
/** One IDL for every deployment; only the address differs (config/networks.json). */
export const IDL = {
  ...JSON.parse(fs.readFileSync(new URL("./idl/ion.json", import.meta.url), "utf8")),
  address: required(NET.program_id, "program_id", NET),
};
export const PROGRAM_ID = new PublicKey(IDL.address);
/** ION_CLUSTER_OFFSET overrides the profile's cluster for an Arcium localnet run. */
export const CLUSTER_OFFSET = Number(process.env.ION_CLUSTER_OFFSET ?? NET.cluster_offset);
export const PYTH_RECEIVER = new PublicKey(NET.pyth.receiver);
export const HERMES = NET.pyth.hermes;
export const CIRCUIT_BASE_URL = NET.circuits_url;
export const CIRCUITS = [
  "add_stop",
  "seal_to_watcher",
  "reseal_all",
  "check",
  "cancel_stop",
  "store_secret",
  "seal_secret",
] as const;
/// Program nonces start here; nonces a client picks must stay below it (docs/g2-design.md).
export const NONCE_START = 1n << 64n;
export const QUEUE_CU_LIMIT = 400_000;

export const STOP_STATUS = ["pending", "live", "fired"];
export const SECRET_STATUS = ["empty", "pending", "stored"];

export type StopData = {
  keyId: bigint;
  coin: number;
  isBuy: boolean;
  above: boolean;
  reduceOnly: boolean;
  trigger: bigint;
  size: bigint;
  cancelKey: bigint;
};

export type CoinCfg = { name: string; hlAsset: number; pythFeed: string };

/** Pyth feed ids are the same everywhere; Hyperliquid asset ids follow the profile's hl_network. */
export const COINS: CoinCfg[] = NET.coins.map((c) => ({ name: c.name, hlAsset: c.hl_asset, pythFeed: c.pyth_feed }));

export const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

export function keychain(service: string): string {
  return execFileSync("security", ["find-generic-password", "-s", service, "-a", "ion", "-w"]).toString().trim();
}

/** The profile's key-bearing RPC URL from the Mac Keychain (ION_RPC overrides, e.g. a local fork). */
export function rpcUrl(): string {
  return checkRpcUrl(process.env.ION_RPC ?? keychain(NET.solana_rpc_keychain), NET);
}

/** A Solana keypair stored in the Keychain as a JSON array of 64 bytes (the admin role). */
export function keychainKeypair(service: string): Keypair {
  return Keypair.fromSecretKey(Uint8Array.from(JSON.parse(keychain(service))));
}

/** The offline admin key of a profile: Keychain `ion-<network>-admin` (devnet keeps its file key). */
export const ADMIN_KEYCHAIN = `ion-${NET.name}-admin`;

export function loadKeypair(path: string): Keypair {
  return Keypair.fromSecretKey(Uint8Array.from(JSON.parse(fs.readFileSync(path, "utf8"))));
}

export const hex = (b: Uint8Array | number[]) => Buffer.from(b).toString("hex");
export const toBytes16LE = (v: bigint) => arc.serializeLE(v, 16);
export const fromLE = (b: Uint8Array | number[]) => arc.deserializeLE(Uint8Array.from(b));
const bnToBig = (v: { toString(): string }) => BigInt(v.toString());

/** A nonce for client-side encryption: 8 random bytes, so always below 2^64. */
export function clientNonce(): Uint8Array {
  const n = new Uint8Array(16);
  n.set(randomBytes(8), 0);
  return n;
}

export function stopValues(s: StopData): bigint[] {
  return [
    s.keyId,
    BigInt(s.coin),
    s.isBuy ? 1n : 0n,
    s.above ? 1n : 0n,
    s.reduceOnly ? 1n : 0n,
    s.trigger,
    s.size,
    s.cancelKey,
  ];
}

/** The watcher's two field elements for a stop (docs/g2-design.md, sealed stop packing). */
export function packSealed(s: StopData): [bigint, bigint] {
  const e0 = s.trigger + (s.size << 64n);
  const e1 =
    s.keyId + (BigInt(s.coin) << 64n) + ((s.isBuy ? 1n : 0n) << 72n) + ((s.above ? 1n : 0n) << 73n) + ((s.reduceOnly ? 1n : 0n) << 74n);
  return [e0, e1];
}

/** Inverse of packSealed; cancelKey is not sealed, so it comes back as 0. */
export function unpackSealed(e0: bigint, e1: bigint): StopData {
  const m64 = (1n << 64n) - 1n;
  return {
    trigger: e0 & m64,
    size: e0 >> 64n,
    keyId: e1 & m64,
    coin: Number((e1 >> 64n) & 0xffn),
    isBuy: ((e1 >> 72n) & 1n) === 1n,
    above: ((e1 >> 73n) & 1n) === 1n,
    reduceOnly: ((e1 >> 74n) & 1n) === 1n,
    cancelKey: 0n,
  };
}

/** Encrypts values to the MXE with a fresh ephemeral X25519 key (what the phone does). */
export function encryptForMxe(values: bigint[], mxePub: Uint8Array) {
  const priv = arc.x25519.utils.randomSecretKey();
  const pub = arc.x25519.getPublicKey(priv);
  const nonce = clientNonce();
  const cipher = new arc.RescueCipher(arc.x25519.getSharedSecret(priv, mxePub));
  const cts = cipher.encrypt(values, nonce);
  return { pub: Array.from(pub), nonce: new BN(fromLE(nonce).toString()), cts };
}

/**
 * Decrypts `count` elements that sit at position `index` of a computation output encrypted
 * to `priv` with `nonce` (the output's own nonce). CTR mode, so the earlier positions are
 * filled with zeros and their (garbage) plaintexts dropped.
 */
export function decryptAt(priv: Uint8Array, mxePub: Uint8Array, nonce: bigint, index: number, cts: number[][]): bigint[] {
  const cipher = new arc.RescueCipher(arc.x25519.getSharedSecret(priv, mxePub));
  const padded = Array.from({ length: index }, () => Array(32).fill(0)).concat(cts);
  return cipher.decrypt(padded, toBytes16LE(nonce)).slice(index);
}

export type TxResult = {
  sig: string;
  slot: number;
  fee: number;
  cu: number | null;
  payer_delta: number;
  err: unknown;
  logs?: string[];
};

export type CallbackResult = {
  comp_offset: string;
  comp_account: string;
  queue: TxResult;
  callback_sig: string | null;
  callback_slot: number | null;
  callback_err: unknown;
  events: { name: string; data: any }[];
  logs: string[];
  queue_to_callback_ms: number | null;
  rent_held: number;
};

export class Ion {
  connection: Connection;
  provider: InstanceType<typeof anchor.AnchorProvider>;
  program: any;
  arcium: any;
  payer: Keypair;
  mxePub: Uint8Array | null = null;

  constructor(rpcUrl: string, payer: Keypair) {
    this.payer = payer;
    this.connection = new Connection(rpcUrl, "confirmed");
    this.provider = new anchor.AnchorProvider(this.connection, new anchor.Wallet(payer), {
      commitment: "confirmed",
      preflightCommitment: "confirmed",
    });
    this.program = new anchor.Program(IDL, this.provider);
    this.arcium = arc.getArciumProgram(this.provider);
  }

  // ------------------------------------------------------------- addresses

  pda(...seeds: (Buffer | Uint8Array)[]): PublicKey {
    return PublicKey.findProgramAddressSync(seeds, PROGRAM_ID)[0];
  }
  get configPda() {
    return this.pda(Buffer.from("config"));
  }
  get secretPda() {
    return this.pda(Buffer.from("secret"));
  }
  get windowPda() {
    return this.pda(Buffer.from("window"));
  }
  stopPda(id: Uint8Array) {
    return this.pda(Buffer.from("stop"), id);
  }
  compDefPda(name: string): PublicKey {
    const off = Buffer.from(arc.getCompDefAccOffset(name)).readUInt32LE();
    return arc.getCompDefAccAddress(PROGRAM_ID, off);
  }
  queueAccounts(offset: BNType, circuit: string) {
    return {
      computationAccount: arc.getComputationAccAddress(CLUSTER_OFFSET, offset),
      clusterAccount: arc.getClusterAccAddress(CLUSTER_OFFSET),
      mxeAccount: arc.getMXEAccAddress(PROGRAM_ID),
      mempoolAccount: arc.getMempoolAccAddress(CLUSTER_OFFSET),
      executingPool: arc.getExecutingPoolAccAddress(CLUSTER_OFFSET),
      compDefAccount: this.compDefPda(circuit),
    };
  }

  async mxePublicKey(tries = 30): Promise<Uint8Array> {
    if (this.mxePub) return this.mxePub;
    for (let i = 0; i < tries; i++) {
      const k = await arc.getMXEPublicKey(this.provider, PROGRAM_ID).catch(() => null);
      if (k) return (this.mxePub = k);
      await sleep(5000);
    }
    throw new Error("MXE x25519 key not set (keygen still running?)");
  }

  // ------------------------------------------------------------- transactions

  async txResult(sig: string, withLogs = false): Promise<TxResult> {
    for (let i = 0; i < 20; i++) {
      const tx = await this.connection.getTransaction(sig, { commitment: "confirmed", maxSupportedTransactionVersion: 0 });
      if (tx?.meta) {
        const keys = tx.transaction.message.getAccountKeys({ accountKeysFromLookups: tx.meta.loadedAddresses ?? undefined });
        const idx = keys.staticAccountKeys.findIndex((k) => k.equals(this.payer.publicKey));
        const r: TxResult = {
          sig,
          slot: tx.slot,
          fee: tx.meta.fee,
          cu: tx.meta.computeUnitsConsumed ?? null,
          payer_delta: idx >= 0 ? tx.meta.postBalances[idx] - tx.meta.preBalances[idx] : 0,
          err: tx.meta.err,
        };
        if (withLogs) r.logs = tx.meta.logMessages ?? [];
        return r;
      }
      await sleep(1000);
    }
    throw new Error(`transaction ${sig} not found`);
  }

  /** Sends instructions with a compute limit, confirms, and returns fee and payer delta. */
  async send(ixs: TransactionInstruction[], signers: Keypair[] = [], cuLimit = QUEUE_CU_LIMIT): Promise<TxResult> {
    const tx = new Transaction().add(ComputeBudgetProgram.setComputeUnitLimit({ units: cuLimit }), ...ixs);
    const sig = await this.provider.sendAndConfirm(tx, signers, { commitment: "confirmed" });
    return this.txResult(sig);
  }

  decodeEvents(logs: string[]): { name: string; data: any }[] {
    const out: { name: string; data: any }[] = [];
    const prefix = "Program data: ";
    // Only lines logged while the ion program is the running program.
    const stack: string[] = [];
    for (const line of logs) {
      const invoke = line.match(/^Program (\w+) invoke/);
      if (invoke) {
        stack.push(invoke[1]);
        continue;
      }
      if (/^Program (\w+) (success|failed)/.test(line)) {
        stack.pop();
        continue;
      }
      if (line.startsWith(prefix) && stack[stack.length - 1] === PROGRAM_ID.toBase58()) {
        const ev = this.program.coder.events.decode(line.slice(prefix.length));
        // The TS coder camel-cases names; report them as the program spells them (StopStored).
        if (ev) out.push({ name: ev.name.charAt(0).toUpperCase() + ev.name.slice(1), data: ev.data });
      }
    }
    return out;
  }

  /**
   * Sends a queue instruction for `circuit` and waits for its callback. `build` gets the
   * computation offset and Arcium's queue accounts and returns the instruction.
   */
  async queue(
    circuit: string,
    build: (offset: BNType, accts: ReturnType<Ion["queueAccounts"]>) => Promise<TransactionInstruction>,
    signers: Keypair[] = [],
  ): Promise<{ offset: BNType; queue: TxResult; t0: number }> {
    const offset = new BN(randomBytes(8), "hex");
    const ix = await build(offset, this.queueAccounts(offset, circuit));
    const t0 = Date.now();
    const queue = await this.send([ix], signers);
    return { offset, queue, t0 };
  }

  async awaitCallback(q: { offset: BNType; queue: TxResult; t0: number }, timeoutMs = 120_000): Promise<CallbackResult> {
    const comp = arc.getComputationAccAddress(CLUSTER_OFFSET, q.offset);
    const deadline = Date.now() + timeoutMs;
    let rentHeld = 0;
    let finalizedAt: number | null = null;
    while (Date.now() < deadline) {
      const acc = await this.arcium.account.computationAccount.fetchNullable(comp, "confirmed").catch(() => undefined);
      if (acc && "finalized" in acc.status) {
        finalizedAt = Date.now();
        const info = await this.connection.getAccountInfo(comp, "confirmed");
        rentHeld = info?.lamports ?? 0;
        break;
      }
      await sleep(500);
    }
    const base = {
      comp_offset: q.offset.toString(),
      comp_account: comp.toBase58(),
      queue: q.queue,
      rent_held: rentHeld,
      queue_to_callback_ms: finalizedAt ? finalizedAt - q.t0 : null,
    };
    if (!finalizedAt) {
      return { ...base, callback_sig: null, callback_slot: null, callback_err: "timeout", events: [], logs: [] };
    }
    for (let i = 0; i < 20; i++) {
      const sigs = await this.connection.getSignaturesForAddress(comp, { limit: 10 }, "confirmed");
      for (const s of sigs) {
        if (s.signature === q.queue.sig || s.err) continue;
        const r = await this.txResult(s.signature, true);
        if ((r.logs ?? []).some((l) => l.includes(`Program ${PROGRAM_ID.toBase58()} invoke`))) {
          return {
            ...base,
            callback_sig: s.signature,
            callback_slot: r.slot,
            callback_err: r.err,
            events: this.decodeEvents(r.logs ?? []),
            logs: (r.logs ?? []).filter((l) => /Program log: |failed|Error/.test(l)),
          };
        }
      }
      await sleep(1500);
    }
    return { ...base, callback_sig: null, callback_slot: null, callback_err: "callback not indexed", events: [], logs: [] };
  }

  /** Reclaims computation-account rent (Arcium claim_computation_rent), up to 8 per transaction. */
  async claimRent(offsets: BNType[]): Promise<{ sig: string; claims: number; fee: number; payer_delta: number }[]> {
    const out = [];
    for (let i = 0; i < offsets.length; i += 8) {
      const batch = offsets.slice(i, i + 8);
      const ixs = [];
      for (const off of batch) {
        ixs.push(
          await this.arcium.methods
            .claimComputationRent(off, CLUSTER_OFFSET)
            .accountsPartial({ signer: this.payer.publicKey, comp: arc.getComputationAccAddress(CLUSTER_OFFSET, off) })
            .instruction(),
        );
      }
      const r = await this.send(ixs, [], 200_000);
      out.push({ sig: r.sig, claims: batch.length, fee: r.fee, payer_delta: r.payer_delta });
    }
    return out;
  }

  // ------------------------------------------------------------- reads

  async config() {
    return this.program.account.config.fetch(this.configPda);
  }
  async secret() {
    return this.program.account.secret.fetch(this.secretPda);
  }
  async window() {
    return this.program.account.window.fetch(this.windowPda);
  }
  async stop(id: Uint8Array) {
    return this.program.account.stop.fetchNullable(this.stopPda(id));
  }

  /** Decrypts a stop's sealed copy with the watcher's private key. */
  async readSealedStop(id: Uint8Array, watcherPriv: Uint8Array) {
    const s = await this.stop(id);
    if (!s) throw new Error(`stop ${hex(id)} does not exist`);
    const mxePub = await this.mxePublicKey();
    const [e0, e1] = decryptAt(watcherPriv, mxePub, bnToBig(s.sealedNonce), s.sealedIndex, s.sealed.map((c: number[]) => Array.from(c)));
    return { stop: unpackSealed(e0, e1), sealedEpoch: s.sealedEpoch, sealedIndex: s.sealedIndex, status: STOP_STATUS[s.status] };
  }

  async readSealedSecret(watcherPriv: Uint8Array): Promise<Uint8Array> {
    const s = await this.secret();
    const mxePub = await this.mxePublicKey();
    const [a, b] = decryptAt(watcherPriv, mxePub, bnToBig(s.sealedNonce), 0, s.sealed.map((c: number[]) => Array.from(c)));
    return Buffer.concat([Buffer.from(arc.serializeLE(a, 16)), Buffer.from(arc.serializeLE(b, 16))]);
  }

  // ------------------------------------------------------------- Pyth

  /**
   * Posts one Hermes update (base64) through the Pyth receiver with full Wormhole verification
   * and returns the PriceUpdateV2 account. The caller closes it with closePythAccounts.
   */
  async postPythUpdate(updateBase64: string, feedHex: string): Promise<{ account: PublicKey; sigs: string[] }> {
    const require = createRequire(import.meta.url);
    const { PythSolanaReceiver } = require("@pythnetwork/pyth-solana-receiver");
    const coral = require(require.resolve("@coral-xyz/anchor", { paths: [require.resolve("@pythnetwork/pyth-solana-receiver")] }));
    const receiver = new PythSolanaReceiver({ connection: this.connection, wallet: new coral.Wallet(this.payer) });
    const builder = receiver.newTransactionBuilder({ closeUpdateAccounts: false });
    await builder.addPostPriceUpdates([updateBase64]);
    const account = builder.getPriceUpdateAccount("0x" + feedHex);
    const txs = await builder.buildVersionedTransactions({ computeUnitPriceMicroLamports: 0 });
    const sigs = await receiver.provider.sendAll(txs, { skipPreflight: true, commitment: "confirmed" });
    return { account, sigs };
  }

  async closePythAccounts(accounts: PublicKey[]): Promise<string[]> {
    const require = createRequire(import.meta.url);
    const { PythSolanaReceiver } = require("@pythnetwork/pyth-solana-receiver");
    const coral = require(require.resolve("@coral-xyz/anchor", { paths: [require.resolve("@pythnetwork/pyth-solana-receiver")] }));
    const receiver = new PythSolanaReceiver({ connection: this.connection, wallet: new coral.Wallet(this.payer) });
    const ixs = [...(await receiver.buildClosePreviousEncodedVaasInstructions(10))];
    for (const a of accounts) ixs.push(await receiver.buildClosePriceUpdateInstruction(a));
    const txs = await receiver.batchIntoVersionedTransactions(ixs, { computeUnitPriceMicroLamports: 0 });
    return receiver.provider.sendAll(txs, { skipPreflight: true, commitment: "confirmed" });
  }
}

/** Latest signed update for one feed from Hermes (Bearer key from the Keychain). */
export async function hermesLatest(feedHex: string, apiKey: string) {
  const res = await fetch(`${HERMES}/v2/updates/price/latest?ids[]=${feedHex}&encoding=base64&parsed=true`, {
    headers: { Authorization: `Bearer ${apiKey}` },
  });
  if (!res.ok) throw new Error(`Hermes ${res.status}`);
  const body = await res.json();
  const p = body.parsed[0].price;
  const expo = Number(p.expo);
  const price = BigInt(p.price);
  const e8 = expo + 8 >= 0 ? price * 10n ** BigInt(expo + 8) : price / 10n ** BigInt(-(expo + 8));
  return { base64: body.binary.data[0] as string, priceE8: e8, publishTime: Number(p.publish_time) };
}

// ------------------------------------------------------------- deploy.json

export const REPO = new URL("../../", import.meta.url);
/** devnet keeps program/deploy.json (the app and watcher fixtures read it); others get their own. */
export const DEPLOY_JSON = new URL(NET.name === "devnet" ? "program/deploy.json" : `program/deploy.${NET.name}.json`, REPO);
export const RESULTS_DIR = new URL(NET.name === "devnet" ? "program/results/" : `program/results/${NET.name}/`, REPO);

/** Merges `patch` into program/deploy.json (other agents poll this file). */
export function writeDeployJson(patch: Record<string, unknown>) {
  const cur = fs.existsSync(DEPLOY_JSON) ? JSON.parse(fs.readFileSync(DEPLOY_JSON, "utf8")) : {};
  const next = { ...cur, ...patch, updated_at: new Date().toISOString() };
  const tmp = new URL(DEPLOY_JSON.href + ".tmp");
  fs.writeFileSync(tmp, JSON.stringify(next, null, 2) + "\n");
  fs.renameSync(tmp, DEPLOY_JSON);
  return next;
}

export function appendResult(file: string, record: Record<string, unknown>) {
  fs.mkdirSync(RESULTS_DIR, { recursive: true });
  fs.appendFileSync(new URL(file, RESULTS_DIR), JSON.stringify(record, (_, v) => (typeof v === "bigint" ? v.toString() : v)) + "\n");
}
