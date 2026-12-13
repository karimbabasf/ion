// G0 measurement harness for the ion_spike MXE on Solana devnet.
//
//   node scripts/measure.mjs chain              read CU prices and comp def CU amounts (devnet + mainnet)
//   node scripts/measure.mjs init               init every comp def with its off-chain circuit URL
//   node scripts/measure.mjs books              create and fill one trigger book per check size
//   node scripts/measure.mjs run <circuit> <k>  k timed computations, one at a time
//
// Env: RPC_URL (default public devnet), WALLET (default ~/.config/solana/ion-g0.json).
// Results append to results/<circuit>.jsonl; book metadata lives in results/books.json.
import anchorPkg from "@anchor-lang/core";
import * as arc from "@arcium-hq/client";
import { Connection, Keypair, PublicKey, SystemProgram, Transaction } from "@solana/web3.js";
import { randomBytes } from "crypto";
import fs from "fs";
import os from "os";

const anchor = anchorPkg;
const RPC = process.env.RPC_URL || "https://api.devnet.solana.com";
const MAINNET_RPC = process.env.MAINNET_RPC_URL || "https://api.mainnet-beta.solana.com";
const WALLET = process.env.WALLET || `${os.homedir()}/.config/solana/ion-g0.json`;
const DEVNET_CLUSTER = 456;
const MAINNET_CLUSTER = 2026;
const CIRCUIT_BASE_URL = "https://github.com/karimbabasf/ion-circuits/releases/download/g0";
const CIRCUITS = {
  check_1: { kind: "check", n: 1 },
  check_8: { kind: "check", n: 8 },
  check_32: { kind: "check", n: 32 },
  check_128: { kind: "check", n: 128 },
  check_512: { kind: "check", n: 512 },
  probe_out_96: { kind: "probe", n: 96 },
  probe_out_128: { kind: "probe", n: 128 },
};
const TEST_PRICE = 100_000n;
const WRITE_CHUNK = 900;

const payer = Keypair.fromSecretKey(Uint8Array.from(JSON.parse(fs.readFileSync(WALLET, "utf8"))));
const connection = new Connection(RPC, "confirmed");
const provider = new anchor.AnchorProvider(connection, new anchor.Wallet(payer), {
  commitment: "confirmed",
  preflightCommitment: "confirmed",
});
anchor.setProvider(provider);
const idl = JSON.parse(fs.readFileSync("target/idl/ion_spike.json", "utf8"));
const program = new anchor.Program(idl, provider);
const arciumProgram = arc.getArciumProgram(provider);
fs.mkdirSync("results", { recursive: true });

const camel = (s) => s.replace(/_([a-z0-9])/g, (_, c) => c.toUpperCase());
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const compDefOffsetNum = (name) => Buffer.from(arc.getCompDefAccOffset(name)).readUInt32LE();
const compDefPda = (name) => arc.getCompDefAccAddress(program.programId, compDefOffsetNum(name));

// Trigger i: i%4 == 0 side 0 level P+500 (fires), 1 side 0 level P-500 (holds),
// 2 side 1 level P-500 (fires), 3 side 1 level P+500 (holds). So every even index fires.
function triggers(n) {
  const out = [];
  for (let i = 0; i < n; i++) {
    const side = i % 4 >= 2 ? 1n : 0n;
    const up = i % 4 === 0 || i % 4 === 3;
    out.push({ price: up ? TEST_PRICE + 500n : TEST_PRICE - 500n, side });
  }
  return out;
}

function expectedMask(n) {
  const words = Math.ceil(n / 64);
  const mask = Array(words).fill(0n);
  for (let i = 0; i < n; i += 2) mask[Math.floor(i / 64)] |= 1n << BigInt(i % 64);
  return mask.map(String);
}

async function retry(fn, label, tries = 5) {
  for (let i = 1; ; i++) {
    try {
      return await fn();
    } catch (e) {
      if (i >= tries) throw e;
      console.log(`${label}: attempt ${i} failed (${String(e.message || e).slice(0, 120)}), retrying`);
      await sleep(1500 * i);
    }
  }
}

async function cmdChain() {
  const out = { read_at: new Date().toISOString(), devnet: {}, mainnet: {}, comp_defs: {} };
  const readCluster = async (prov, offset) => {
    const prog = arc.getArciumProgram(prov);
    const acc = await prog.account.cluster.fetch(arc.getClusterAccAddress(offset));
    return JSON.parse(JSON.stringify(acc, (k, v) => (typeof v === "bigint" ? v.toString() : v)));
  };
  out.devnet.cluster = await readCluster(provider, DEVNET_CLUSTER);
  const mainnetProvider = new anchor.AnchorProvider(
    new Connection(MAINNET_RPC, "confirmed"),
    new anchor.Wallet(Keypair.generate()),
    { commitment: "confirmed" },
  );
  try {
    out.mainnet.cluster = await readCluster(mainnetProvider, MAINNET_CLUSTER);
  } catch (e) {
    out.mainnet.error = String(e.message || e);
  }
  for (const name of Object.keys(CIRCUITS)) {
    try {
      const acc = await arciumProgram.account.computationDefinitionAccount.fetch(compDefPda(name));
      out.comp_defs[name] = JSON.parse(JSON.stringify(acc));
    } catch (e) {
      out.comp_defs[name] = { error: String(e.message || e).slice(0, 200) };
    }
  }
  fs.writeFileSync("results/chain.json", JSON.stringify(out, null, 2));
  console.log("wrote results/chain.json");
}

async function cmdInit() {
  const mxeAccount = arc.getMXEAccAddress(program.programId);
  const mxeAcc = await arciumProgram.account.mxeAccount.fetch(mxeAccount);
  const lut = arc.getLookupTableAddress(program.programId, mxeAcc.lutOffsetSlot);
  for (const name of Object.keys(CIRCUITS)) {
    const pda = compDefPda(name);
    if (await connection.getAccountInfo(pda)) {
      console.log(`${name}: comp def exists at ${pda.toBase58()}`);
      continue;
    }
    const before = await connection.getBalance(payer.publicKey);
    const sig = await retry(
      () =>
        program.methods[camel(`init_${name}_comp_def`)](`${CIRCUIT_BASE_URL}/${name}.arcis`)
          .accounts({ compDefAccount: pda, payer: payer.publicKey, mxeAccount, addressLookupTable: lut })
          .signers([payer])
          .rpc({ commitment: "confirmed" }),
      `init ${name}`,
    );
    const after = await connection.getBalance(payer.publicKey);
    console.log(`${name}: init ${sig} cost ${before - after} lamports`);
  }
}

async function cmdBooks() {
  const mxePub = await retry(() => arc.getMXEPublicKey(provider, program.programId), "mxe pubkey");
  if (!mxePub) throw new Error("MXE public key not set yet (keygen still running?)");
  const path = "results/books.json";
  const books = fs.existsSync(path) ? JSON.parse(fs.readFileSync(path, "utf8")) : {};
  for (const [name, c] of Object.entries(CIRCUITS)) {
    if (c.kind !== "check" || books[name]) continue;
    const priv = arc.x25519.utils.randomSecretKey();
    const pub = arc.x25519.getPublicKey(priv);
    const cipher = new arc.RescueCipher(arc.x25519.getSharedSecret(priv, mxePub));
    const nonce = randomBytes(16);
    const plain = triggers(c.n).flatMap((t) => [t.price, t.side]);
    const cts = cipher.encrypt(plain, nonce);
    const data = Buffer.concat(cts.map((ct) => Buffer.from(ct)));
    const book = Keypair.generate();
    const before = await connection.getBalance(payer.publicKey);
    const rent = await connection.getMinimumBalanceForRentExemption(data.length);
    const create = new Transaction().add(
      SystemProgram.createAccount({
        fromPubkey: payer.publicKey,
        newAccountPubkey: book.publicKey,
        lamports: rent,
        space: data.length,
        programId: program.programId,
      }),
    );
    await retry(() => provider.sendAndConfirm(create, [book]), `create ${name} book`);
    for (let off = 0; off < data.length; off += WRITE_CHUNK) {
      const chunk = data.subarray(off, off + WRITE_CHUNK);
      await retry(
        () =>
          program.methods
            .writeBook(off, chunk)
            .accounts({ authority: payer.publicKey, book: book.publicKey })
            .rpc({ commitment: "confirmed" }),
        `write ${name} @${off}`,
      );
    }
    const after = await connection.getBalance(payer.publicKey);
    books[name] = {
      book: book.publicKey.toBase58(),
      bytes: data.length,
      pubkey: Array.from(pub),
      nonce: arc.deserializeLE(nonce).toString(),
      expected_mask: expectedMask(c.n),
      setup_lamports: before - after,
    };
    fs.writeFileSync(path, JSON.stringify(books, null, 2));
    console.log(`${name}: book ${book.publicKey.toBase58()} ${data.length} bytes, setup ${before - after} lamports`);
  }
}

function lamportFlows(tx) {
  const keys = tx.transaction.message.getAccountKeys
    ? tx.transaction.message.getAccountKeys({ accountKeysFromLookups: tx.meta.loadedAddresses }).staticAccountKeys.concat(
        tx.meta.loadedAddresses.writable,
        tx.meta.loadedAddresses.readonly,
      )
    : tx.transaction.message.accountKeys;
  const flows = {};
  keys.forEach((k, i) => {
    const d = tx.meta.postBalances[i] - tx.meta.preBalances[i];
    if (d !== 0) flows[k.toBase58()] = d;
  });
  return flows;
}

async function cmdRun(name, runs) {
  const c = CIRCUITS[name];
  if (!c) throw new Error(`unknown circuit ${name}`);
  const books = c.kind === "check" ? JSON.parse(fs.readFileSync("results/books.json", "utf8")) : {};
  const meta = books[name];
  const eventName = c.kind === "check" ? "checkEvent" : "probeEvent";
  for (let r = 1; r <= runs; r++) {
    const offset = new anchor.BN(randomBytes(8), "hex");
    const accounts = {
      computationAccount: arc.getComputationAccAddress(DEVNET_CLUSTER, offset),
      clusterAccount: arc.getClusterAccAddress(DEVNET_CLUSTER),
      mxeAccount: arc.getMXEAccAddress(program.programId),
      mempoolAccount: arc.getMempoolAccAddress(DEVNET_CLUSTER),
      executingPool: arc.getExecutingPoolAccAddress(DEVNET_CLUSTER),
      compDefAccount: compDefPda(name),
    };
    let method;
    if (c.kind === "check") {
      accounts.book = new PublicKey(meta.book);
      method = program.methods[camel(name)](
        offset,
        new anchor.BN(TEST_PRICE.toString()),
        meta.pubkey,
        new anchor.BN(meta.nonce),
      );
    } else {
      method = program.methods[camel(name)](offset, new anchor.BN(7));
    }
    let eventAt = null;
    let event = null;
    const listener = program.addEventListener(eventName, (ev) => {
      if (eventAt === null) {
        eventAt = Date.now();
        event = ev;
      }
    });
    const balanceBefore = await connection.getBalance(payer.publicKey, "confirmed");
    const t0 = Date.now();
    let queueSig;
    let record = { circuit: name, run: r, started_at: new Date(t0).toISOString() };
    try {
      queueSig = await method.accountsPartial(accounts).rpc({ skipPreflight: true, commitment: "confirmed" });
      const t1 = Date.now();
      const finalizeSig = await arc.awaitComputationFinalization(provider, offset, program.programId, "confirmed", 180_000);
      const t2 = Date.now();
      for (let i = 0; i < 20 && eventAt === null; i++) await sleep(250);
      await sleep(3000);
      const balanceAfter = await connection.getBalance(payer.publicKey, "confirmed");
      const getTx = (sig) =>
        retry(
          async () => {
            const tx = await connection.getTransaction(sig, { commitment: "confirmed", maxSupportedTransactionVersion: 0 });
            if (!tx) throw new Error("tx not found yet");
            return tx;
          },
          `getTransaction ${sig.slice(0, 8)}`,
          8,
        );
      const qtx = await getTx(queueSig);
      const ftx = await getTx(finalizeSig);
      const ok = c.kind === "check"
        ? JSON.stringify(event?.mask?.map(String)) === JSON.stringify(meta.expected_mask)
        : event !== null && String(event.first) === "7" && String(event.last) === String(7 + c.n - 1);
      record = {
        ...record,
        ok,
        queue_sig: queueSig,
        callback_sig: finalizeSig,
        queue_confirm_ms: t1 - t0,
        finalize_seen_ms: t2 - t0,
        event_seen_ms: eventAt === null ? null : eventAt - t0,
        queue_slot: qtx.slot,
        callback_slot: ftx.slot,
        slot_delta: ftx.slot - qtx.slot,
        block_time_delta_s: ftx.blockTime - qtx.blockTime,
        payer_total_lamports: balanceBefore - balanceAfter,
        queue_tx_fee: qtx.meta.fee,
        queue_tx_flows: lamportFlows(qtx),
        queue_tx_err: qtx.meta.err,
        callback_tx_fee: ftx.meta.fee,
        callback_fee_payer: (ftx.transaction.message.staticAccountKeys || ftx.transaction.message.accountKeys)[0].toBase58(),
        callback_tx_bytes: ftx.transaction.message.serialize ? ftx.transaction.message.serialize().length : null,
        callback_tx_err: ftx.meta.err,
        event: event ? JSON.parse(JSON.stringify(event, (k, v) => (typeof v === "bigint" ? v.toString() : v))) : null,
      };
    } catch (e) {
      record = { ...record, ok: false, queue_sig: queueSig || null, error: String(e.message || e).slice(0, 500), elapsed_ms: Date.now() - t0 };
    } finally {
      await program.removeEventListener(listener);
    }
    fs.appendFileSync(`results/${name}.jsonl`, JSON.stringify(record) + "\n");
    console.log(
      `${name} run ${r}: ok=${record.ok} event=${record.event_seen_ms ?? "-"}ms finalize=${record.finalize_seen_ms ?? "-"}ms ` +
        `slots=${record.slot_delta ?? "-"} total=${record.payer_total_lamports ?? "-"} fee=${record.queue_tx_fee ?? "-"}` +
        (record.error ? ` error=${record.error}` : ""),
    );
  }
}

const [cmd, ...rest] = process.argv.slice(2);
const cmds = {
  chain: cmdChain,
  init: cmdInit,
  books: cmdBooks,
  run: () => cmdRun(rest[0], Number(rest[1] || 5)),
};
if (!cmds[cmd]) {
  console.log("usage: node scripts/measure.mjs chain|init|books|run <circuit> <runs>");
  process.exit(1);
}
await cmds[cmd]();
process.exit(0);
