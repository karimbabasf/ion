// G0 measurement harness for the ion_spike MXE on Solana devnet.
//
//   node scripts/measure.mjs chain                  read CU prices and comp def CU amounts (devnet + mainnet)
//   node scripts/measure.mjs init                   init every comp def with its off-chain circuit URL
//   node scripts/measure.mjs books                  create and fill one trigger book per initialised check size
//   node scripts/measure.mjs run <circuit> <k>      k timed computations, one at a time
//   node scripts/measure.mjs pyth <circuit> <k>     same, but each run first posts a fresh Pyth pull update
//   node scripts/measure.mjs summary                aggregate results/*.jsonl into results/summary.json
//
// Env: RPC_URL (default public devnet), WALLET (default ~/.config/solana/ion-g0.json).
// Results append to results/<circuit>.jsonl (pyth runs: results/pyth_<circuit>.jsonl).
//
// Timing: t0 is taken right before the queue transaction is sent (blockhash fetched before t0,
// as a relayer would cache it). Websocket subscriptions on the computation account record when
// the RPC node first sees it queued and finalized, at processed and at confirmed commitment.
import anchorPkg from "@anchor-lang/core";
import * as arc from "@arcium-hq/client";
import { Connection, Keypair, PublicKey, SystemProgram, Transaction } from "@solana/web3.js";
import { randomBytes } from "crypto";
import fs from "fs";
import { createRequire } from "module";
import os from "os";

const anchor = anchorPkg;
const RPC = process.env.RPC_URL || "https://api.devnet.solana.com";
const MAINNET_RPC = process.env.MAINNET_RPC_URL || "https://api.mainnet-beta.solana.com";
const WALLET = process.env.WALLET || `${os.homedir()}/.config/solana/ion-g0.json`;
const HERMES = "https://hermes.pyth.network";
// SOL/USD on Pyth (same id on every chain).
const PYTH_FEED_ID = "0xef0d8b6fda2ceba41da15d4095d1da392a0d2f8ed0c6c7bc0f4cfac8c280b56d";
const DEVNET_CLUSTER = 456;
const MAINNET_CLUSTER = 2026;
const CIRCUIT_BASE_URL = "https://github.com/karimbabasf/ion-circuits/releases/download/g0";
const CIRCUITS = {
  check_1: { kind: "check", n: 1 },
  check_8: { kind: "check", n: 8 },
  check_32: { kind: "check", n: 32 },
  check_128: { kind: "check", n: 128 },
  // check_512: comp def init runs out of heap in the Arcium program (results/init.json), dropped.
  probe_out_96: { kind: "probe", n: 96 },
  probe_out_128: { kind: "probe", n: 128 },
  // Sealing probes re-encrypt the first n triggers of an existing book to a fresh watcher key.
  seal_1: { kind: "seal", n: 1, book: "check_1" },
  seal_8: { kind: "seal", n: 8, book: "check_8" },
  seal_16: { kind: "seal", n: 16, book: "check_32" },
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

// JSON with BN and bigint as decimal strings and PublicKey as base58.
function plain(v) {
  if (v === null || v === undefined) return v;
  if (typeof v === "bigint") return v.toString();
  if (anchor.BN.isBN(v)) return v.toString(10);
  if (v instanceof PublicKey) return v.toBase58();
  if (Buffer.isBuffer(v) || v instanceof Uint8Array) return Array.from(v);
  if (Array.isArray(v)) return v.map(plain);
  if (typeof v === "object") return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, plain(x)]));
  return v;
}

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

function lamportFlows(tx) {
  const keys = tx.transaction.message.getAccountKeys
    ? tx.transaction.message.getAccountKeys({ accountKeysFromLookups: tx.meta.loadedAddresses }).staticAccountKeys.concat(
        tx.meta.loadedAddresses?.writable || [],
        tx.meta.loadedAddresses?.readonly || [],
      )
    : tx.transaction.message.accountKeys;
  const flows = {};
  keys.forEach((k, i) => {
    const d = tx.meta.postBalances[i] - tx.meta.preBalances[i];
    if (d !== 0) flows[k.toBase58()] = d;
  });
  return flows;
}

function txSummary(tx, sig) {
  const keys = tx.transaction.message.staticAccountKeys || tx.transaction.message.accountKeys;
  return {
    sig,
    slot: tx.slot,
    block_time: tx.blockTime,
    fee: tx.meta.fee,
    fee_payer: keys[0].toBase58(),
    signatures: tx.transaction.signatures.length,
    cu: tx.meta.computeUnitsConsumed ?? null,
    err: tx.meta.err,
    flows: lamportFlows(tx),
    bytes: tx.transaction.message.serialize ? tx.transaction.message.serialize().length : null,
  };
}

async function cmdChain() {
  const out = { read_at: new Date().toISOString(), devnet: {}, mainnet: {}, comp_defs: {} };
  const readCluster = async (prov, offset) => {
    const prog = arc.getArciumProgram(prov);
    return plain(await prog.account.cluster.fetch(arc.getClusterAccAddress(offset)));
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
      out.comp_defs[name] = plain(await arciumProgram.account.computationDefinitionAccount.fetch(compDefPda(name)));
    } catch (e) {
      out.comp_defs[name] = { error: String(e.message || e).slice(0, 200) };
    }
  }
  fs.writeFileSync("results/chain.json", JSON.stringify(out, null, 2));
  console.log(`devnet cluster ${DEVNET_CLUSTER} cu_price ${out.devnet.cluster.cuPrice} micro-lamports per CU`);
  console.log(`mainnet cluster ${MAINNET_CLUSTER} cu_price ${out.mainnet.cluster?.cuPrice ?? out.mainnet.error}`);
  for (const [name, cd] of Object.entries(out.comp_defs)) {
    console.log(`${name}: ${cd.error ? cd.error.slice(0, 60) : `cu_amount ${cd.cuAmount}`}`);
  }
}

async function cmdInit() {
  const path = "results/init.json";
  const log = fs.existsSync(path) ? JSON.parse(fs.readFileSync(path, "utf8")) : {};
  const mxeAccount = arc.getMXEAccAddress(program.programId);
  const mxeAcc = await arciumProgram.account.mxeAccount.fetch(mxeAccount);
  const lut = arc.getLookupTableAddress(program.programId, mxeAcc.lutOffsetSlot);
  for (const name of Object.keys(CIRCUITS)) {
    const pda = compDefPda(name);
    const existing = await connection.getAccountInfo(pda);
    if (existing) {
      if (!log[name] || log[name].error) {
        // Created by an earlier run whose output was lost: read the creating transaction from chain.
        const sigs = await connection.getSignaturesForAddress(pda, { limit: 20 }, "confirmed");
        const first = sigs[sigs.length - 1];
        const s = txSummary(await getTx(first.signature), first.signature);
        log[name] = {
          comp_def: pda.toBase58(),
          sig: first.signature,
          cost_lamports: -(s.flows[payer.publicKey.toBase58()] || 0),
          tx_fee: s.fee,
          comp_def_rent: existing.lamports,
          comp_def_bytes: existing.data.length,
          at: new Date(s.block_time * 1000).toISOString(),
          source: "chain history",
        };
        fs.writeFileSync(path, JSON.stringify(log, null, 2));
      }
      console.log(`${name}: comp def exists at ${pda.toBase58()} (init cost ${log[name].cost_lamports} lamports)`);
      continue;
    }
    const before = await connection.getBalance(payer.publicKey);
    try {
      const sig = await program.methods[camel(`init_${name}_comp_def`)](`${CIRCUIT_BASE_URL}/${name}.arcis`)
        .accounts({ compDefAccount: pda, payer: payer.publicKey, mxeAccount, addressLookupTable: lut })
        .signers([payer])
        .rpc({ commitment: "confirmed" });
      const after = await connection.getBalance(payer.publicKey);
      const acc = await connection.getAccountInfo(pda);
      log[name] = {
        comp_def: pda.toBase58(),
        sig,
        cost_lamports: before - after,
        comp_def_rent: acc?.lamports ?? null,
        comp_def_bytes: acc?.data.length ?? null,
        at: new Date().toISOString(),
      };
      console.log(`${name}: init ${sig} cost ${before - after} lamports`);
    } catch (e) {
      const logs = e.logs || e.simulationResponse?.logs || [];
      log[name] = {
        comp_def: pda.toBase58(),
        error: String(e.message || e).split("\n")[0].slice(0, 200),
        logs: logs.filter((l) => /Error|consumed|failed/.test(l)),
        at: new Date().toISOString(),
      };
      console.log(`${name}: init failed: ${log[name].logs.join(" | ") || log[name].error}`);
    }
    fs.writeFileSync(path, JSON.stringify(log, null, 2));
  }
}

async function cmdBooks() {
  const mxePub = await retry(() => arc.getMXEPublicKey(provider, program.programId), "mxe pubkey");
  if (!mxePub) throw new Error("MXE public key not set yet (keygen still running?)");
  const path = "results/books.json";
  const books = fs.existsSync(path) ? JSON.parse(fs.readFileSync(path, "utf8")) : {};
  for (const [name, c] of Object.entries(CIRCUITS)) {
    if (c.kind !== "check" || books[name]) continue;
    if (!(await connection.getAccountInfo(compDefPda(name)))) {
      console.log(`${name}: no comp def, no book`);
      continue;
    }
    const priv = arc.x25519.utils.randomSecretKey();
    const pub = arc.x25519.getPublicKey(priv);
    const cipher = new arc.RescueCipher(arc.x25519.getSharedSecret(priv, mxePub));
    const nonce = randomBytes(16);
    const plainTriggers = triggers(c.n).flatMap((t) => [t.price, t.side]);
    const cts = cipher.encrypt(plainTriggers, nonce);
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
    let writes = 0;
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
      writes++;
    }
    const after = await connection.getBalance(payer.publicKey);
    books[name] = {
      book: book.publicKey.toBase58(),
      bytes: data.length,
      rent_lamports: rent,
      write_txs: writes,
      pubkey: Array.from(pub),
      nonce: arc.deserializeLE(nonce).toString(),
      expected_mask: expectedMask(c.n),
      setup_lamports: before - after,
    };
    fs.writeFileSync(path, JSON.stringify(books, null, 2));
    console.log(`${name}: book ${book.publicKey.toBase58()} ${data.length} bytes, ${writes} writes, setup ${before - after} lamports`);
  }
}

// One queued computation, timed through websocket notifications. Returns the result record.
async function runOnce(name, r, extra = {}) {
  const c = CIRCUITS[name];
  const books = c.kind === "probe" ? {} : JSON.parse(fs.readFileSync("results/books.json", "utf8"));
  const meta = books[c.book || name];
  const eventName = { check: "checkEvent", probe: "probeEvent", seal: "sealEvent" }[c.kind];
  const offset = new anchor.BN(randomBytes(8), "hex");
  const compAcc = arc.getComputationAccAddress(DEVNET_CLUSTER, offset);
  const accounts = {
    computationAccount: compAcc,
    clusterAccount: arc.getClusterAccAddress(DEVNET_CLUSTER),
    mxeAccount: arc.getMXEAccAddress(program.programId),
    mempoolAccount: arc.getMempoolAccAddress(DEVNET_CLUSTER),
    executingPool: arc.getExecutingPoolAccAddress(DEVNET_CLUSTER),
    compDefAccount: compDefPda(name),
  };
  let method;
  let watcher = null;
  if (c.kind === "check") {
    accounts.book = new PublicKey(meta.book);
    method = program.methods[camel(name)](offset, new anchor.BN(TEST_PRICE.toString()), meta.pubkey, new anchor.BN(meta.nonce));
  } else if (c.kind === "seal") {
    // The local script plays the watcher: a fresh X25519 keypair, public key and nonce go in.
    accounts.book = new PublicKey(meta.book);
    const priv = arc.x25519.utils.randomSecretKey();
    watcher = { priv, pub: arc.x25519.getPublicKey(priv), nonce: arc.deserializeLE(randomBytes(16)) };
    method = program.methods[camel(name)](
      offset,
      meta.pubkey,
      new anchor.BN(meta.nonce),
      Array.from(watcher.pub),
      new anchor.BN(watcher.nonce.toString()),
    );
  } else {
    method = program.methods[camel(name)](offset, new anchor.BN(7));
  }

  let t0 = null;
  const marks = {};
  const mark = (k, slot) => {
    if (t0 !== null && !(k in marks)) marks[k] = { ms: Date.now() - t0, slot };
  };
  const subs = [];
  for (const commitment of ["processed", "confirmed"]) {
    subs.push(
      connection.onAccountChange(
        compAcc,
        (info, ctx) => {
          let status = "closed";
          if (info.lamports > 0 && info.data.length > 0) {
            try {
              status = Object.keys(arciumProgram.coder.accounts.decode("computationAccount", info.data).status)[0];
            } catch {
              status = "undecodable";
            }
          }
          mark(`${status}_${commitment}`, ctx.slot);
        },
        { commitment },
      ),
    );
  }
  let event = null;
  let eventSig = null;
  const listener = program.addEventListener(eventName, (ev, slot, sig) => {
    if (event === null) {
      event = ev;
      eventSig = sig;
      mark("event_confirmed", slot);
    }
  });
  await sleep(1500); // let the subscriptions settle before t0

  const tx = await method.accountsPartial(accounts).transaction();
  const bh = await connection.getLatestBlockhash("confirmed");
  tx.feePayer = payer.publicKey;
  tx.recentBlockhash = bh.blockhash;
  tx.sign(payer);
  const raw = tx.serialize();
  const balanceBefore = await connection.getBalance(payer.publicKey, "confirmed");
  let record = { circuit: name, run: r, ...extra, started_at: new Date().toISOString() };
  let queueSig = null;
  try {
    t0 = Date.now();
    queueSig = await connection.sendRawTransaction(raw, { skipPreflight: true, maxRetries: 5 });
    mark("sent", null);
    const conf = await connection.confirmTransaction(
      { signature: queueSig, blockhash: bh.blockhash, lastValidBlockHeight: bh.lastValidBlockHeight },
      "confirmed",
    );
    mark("queue_confirm_rpc", conf.context.slot);
    if (conf.value.err) throw new Error(`queue tx failed: ${JSON.stringify(conf.value.err)}`);
    // Wait for the finalized notification (or the event), with a slow poll as a websocket fallback.
    const deadline = Date.now() + 180_000;
    while (!("finalized_confirmed" in marks || "closed_confirmed" in marks) || event === null) {
      if (Date.now() > deadline) throw new Error(`no callback within 180 s (marks: ${Object.keys(marks).join(",")})`);
      await sleep(250);
      if (Date.now() - t0 > 15_000 && (Date.now() - t0) % 3000 < 250) {
        const acc = await arciumProgram.account.computationAccount.fetchNullable(compAcc, "confirmed").catch(() => null);
        if (acc && "finalized" in acc.status) mark("finalized_confirmed_poll", null);
        if ("finalized_confirmed_poll" in marks && event === null && Date.now() - t0 - marks.finalized_confirmed_poll.ms > 10_000) break;
      }
    }
    await sleep(2500);
    const balanceAfter = await connection.getBalance(payer.publicKey, "confirmed");
    const sigs = await retry(
      async () => {
        const s = await connection.getSignaturesForAddress(compAcc, { limit: 10 }, "confirmed");
        if (s.length < 2) throw new Error("callback signature not indexed yet");
        return s;
      },
      "signatures",
      8,
    );
    const callbackSig = eventSig || sigs.find((s) => s.signature !== queueSig)?.signature;
    const qtx = txSummary(await getTx(queueSig), queueSig);
    const ftx = txSummary(await getTx(callbackSig), callbackSig);
    const compAfter = await connection.getAccountInfo(compAcc, "confirmed");
    let ok;
    let sealCheck = null;
    if (c.kind === "check") {
      ok = JSON.stringify(event?.mask?.map(String)) === JSON.stringify(meta.expected_mask);
    } else if (c.kind === "seal") {
      // Decrypt with the watcher's private key and compare with the original trigger values.
      const mxePub = await arc.getMXEPublicKey(provider, program.programId);
      const cipher = new arc.RescueCipher(arc.x25519.getSharedSecret(watcher.priv, mxePub));
      const got = event ? cipher.decrypt(event.ciphertexts.map((ct) => Array.from(ct)), new Uint8Array(event.nonce)) : [];
      const want = triggers(c.n).flatMap((t) => [t.price, t.side]);
      ok = got.length === want.length && got.every((v, i) => v === want[i]);
      sealCheck = {
        decrypted: got.slice(0, 4).map(String),
        expected: want.slice(0, 4).map(String),
        values: got.length,
        // SealEvent payload: k u32 + nonce 16 + vec len u32 + 32 per ciphertext.
        event_payload_bytes: event ? 4 + 16 + 4 + 32 * event.ciphertexts.length : null,
      };
    } else {
      ok = event !== null && String(event.first) === "7" && String(event.last) === String(7 + c.n - 1);
    }
    const at = (k) => marks[k]?.ms ?? null;
    record = {
      ...record,
      ok,
      seal: sealCheck,
      comp_offset: offset.toString(),
      comp_account: compAcc.toBase58(),
      t0_epoch_ms: t0,
      queue_sig: queueSig,
      callback_sig: callbackSig,
      phases_ms: {
        send: at("sent"),
        queue_processed: at("queued_processed"),
        queue_confirmed: at("queued_confirmed"),
        queue_confirm_rpc: at("queue_confirm_rpc"),
        callback_processed: at("finalized_processed") ?? at("closed_processed"),
        callback_confirmed: at("finalized_confirmed") ?? at("closed_confirmed") ?? at("finalized_confirmed_poll"),
        event_confirmed: at("event_confirmed"),
      },
      marks,
      queue_slot: qtx.slot,
      callback_slot: ftx.slot,
      slot_delta: ftx.slot - qtx.slot,
      block_time_delta_s: ftx.block_time - qtx.block_time,
      payer_total_lamports: balanceBefore - balanceAfter,
      comp_account_lamports_after: compAfter ? compAfter.lamports : 0,
      queue_tx: qtx,
      callback_tx: ftx,
      comp_account_sigs: sigs.map((s) => ({ sig: s.signature, slot: s.slot, err: s.err })),
      event: event ? plain(event) : null,
    };
  } catch (e) {
    record = { ...record, ok: false, queue_sig: queueSig, error: String(e.message || e).slice(0, 500), marks, elapsed_ms: t0 ? Date.now() - t0 : null };
  } finally {
    await program.removeEventListener(listener);
    for (const s of subs) await connection.removeAccountChangeListener(s);
  }
  return record;
}

function logRun(record) {
  const p = record.phases_ms || {};
  console.log(
    `${record.pyth ? "pyth " : ""}${record.circuit} run ${record.run}: ok=${record.ok} ` +
      `queue(p/c)=${p.queue_processed ?? "-"}/${p.queue_confirmed ?? "-"}ms callback(p/c)=${p.callback_processed ?? "-"}/${p.callback_confirmed ?? "-"}ms ` +
      `event=${p.event_confirmed ?? "-"}ms slots=${record.slot_delta ?? "-"} payer=${record.payer_total_lamports ?? "-"}` +
      (record.pyth ? ` pyth_total=${record.pyth.total_ms}ms pyth_lamports=${record.pyth.payer_lamports}` : "") +
      (record.error ? ` error=${record.error}` : ""),
  );
}

async function cmdRun(name, runs) {
  if (!CIRCUITS[name]) throw new Error(`unknown circuit ${name}`);
  for (let r = 1; r <= runs; r++) {
    const record = await runOnce(name, r);
    fs.appendFileSync(`results/${name}.jsonl`, JSON.stringify(record) + "\n");
    logRun(record);
    await sleep(2000);
  }
}

// Fresh-price variant: fetch the latest SOL/USD update from Hermes, post it with full Wormhole
// verification through the Pyth receiver, then queue the check. The check still takes the test
// price as an argument (the spike program does not read the update account); production reads
// the posted PriceUpdateV2 account, which adds one read-only account and a few thousand CU.
async function cmdPyth(name, runs) {
  if (CIRCUITS[name]?.kind !== "check") throw new Error("pyth mode needs a check circuit");
  // CJS build: the ESM build imports jito-ts through an extensionless path that Node rejects.
  const { PythSolanaReceiver } = createRequire(import.meta.url)("@pythnetwork/pyth-solana-receiver");
  const receiver = new PythSolanaReceiver({ connection, wallet: new anchor.Wallet(payer) });
  for (let r = 1; r <= runs; r++) {
    const pyth = { feed: PYTH_FEED_ID };
    const balanceBefore = await connection.getBalance(payer.publicKey, "confirmed");
    const start = Date.now();
    const res = await fetch(`${HERMES}/v2/updates/price/latest?ids[]=${PYTH_FEED_ID}&encoding=base64`);
    const body = await res.json();
    pyth.hermes_ms = Date.now() - start;
    const parsed = body.parsed[0].price;
    pyth.price = parsed.price;
    pyth.expo = parsed.expo;
    pyth.publish_time = parsed.publish_time;
    pyth.age_at_fetch_ms = Date.now() - parsed.publish_time * 1000;
    const tb = receiver.newTransactionBuilder({ closeUpdateAccounts: false });
    await tb.addPostPriceUpdates(body.binary.data);
    const built = await tb.buildVersionedTransactions({ computeUnitPriceMicroLamports: 0, tightComputeBudget: true });
    pyth.post_txs = [];
    for (const { tx, signers } of built) {
      const bh = await connection.getLatestBlockhash("confirmed");
      tx.message.recentBlockhash = bh.blockhash;
      tx.sign([payer, ...signers]);
      const t = Date.now();
      const sig = await connection.sendRawTransaction(tx.serialize(), { skipPreflight: true, maxRetries: 5 });
      const conf = await connection.confirmTransaction(
        { signature: sig, blockhash: bh.blockhash, lastValidBlockHeight: bh.lastValidBlockHeight },
        "confirmed",
      );
      pyth.post_txs.push({ sig, confirm_ms: Date.now() - t, err: conf.value.err });
      if (conf.value.err) throw new Error(`pyth post failed: ${JSON.stringify(conf.value.err)}`);
    }
    pyth.post_total_ms = Date.now() - start;
    const record = await runOnce(name, r, { pyth });
    const checkTotal = record.phases_ms?.event_confirmed ?? record.phases_ms?.callback_confirmed ?? null;
    // Close the encoded VAA and price update accounts after the check: rent comes back, off the critical path.
    const closer = receiver.newTransactionBuilder({});
    closer.closeInstructions = tb.closeInstructions;
    const closeTxs = await closer.buildVersionedTransactions({ computeUnitPriceMicroLamports: 0 });
    pyth.close_txs = [];
    for (const { tx, signers } of closeTxs) {
      const bh = await connection.getLatestBlockhash("confirmed");
      tx.message.recentBlockhash = bh.blockhash;
      tx.sign([payer, ...signers]);
      const sig = await connection.sendRawTransaction(tx.serialize(), { skipPreflight: true, maxRetries: 5 });
      const conf = await connection.confirmTransaction(
        { signature: sig, blockhash: bh.blockhash, lastValidBlockHeight: bh.lastValidBlockHeight },
        "confirmed",
      );
      pyth.close_txs.push({ sig, err: conf.value.err });
    }
    await sleep(2500);
    for (const list of [pyth.post_txs, pyth.close_txs]) {
      for (const t of list) {
        const s = txSummary(await getTx(t.sig), t.sig);
        Object.assign(t, { fee: s.fee, signatures: s.signatures, cu: s.cu, slot: s.slot, flows: s.flows });
      }
    }
    const balanceAfter = await connection.getBalance(payer.publicKey, "confirmed");
    // Pipeline total as a relayer would run it: fetch, post, then send the check at once. The
    // harness's own gap (subscription settle, tx build) between the post and the check's t0 is excluded.
    pyth.harness_gap_ms = record.t0_epoch_ms ? record.t0_epoch_ms - (start + pyth.post_total_ms) : null;
    pyth.total_ms = checkTotal === null ? null : pyth.post_total_ms + checkTotal;
    pyth.payer_lamports = balanceBefore - balanceAfter - (record.payer_total_lamports ?? 0);
    // publish_time has 1 s resolution, so this age is good to about +-1 s.
    pyth.price_age_at_callback_ms = checkTotal === null ? null : pyth.age_at_fetch_ms + (pyth.post_total_ms - pyth.hermes_ms) + checkTotal;
    record.pyth = pyth;
    fs.appendFileSync(`results/pyth_${name}.jsonl`, JSON.stringify(record) + "\n");
    logRun(record);
    await sleep(2000);
  }
}

// Reclaims the rent left in finished computation accounts (Arcium `claim_computation_rent`),
// `per_tx` claims per transaction, and logs refund and fee per batch to results/claims.jsonl.
async function cmdClaim(perTx) {
  const todo = [];
  for (const f of fs.readdirSync("results").filter((f) => f.endsWith(".jsonl") && !f.startsWith("claims"))) {
    for (const line of fs.readFileSync(`results/${f}`, "utf8").trim().split("\n").filter(Boolean)) {
      const r = JSON.parse(line);
      if (!r.queue_sig) continue;
      let off = r.comp_offset;
      if (!off) {
        // Older records: the offset is the first argument of the queue instruction.
        const tx = await getTx(r.queue_sig);
        const keys = tx.transaction.message.staticAccountKeys;
        const ix = tx.transaction.message.compiledInstructions.find((i) => keys[i.programIdIndex].equals(program.programId));
        off = Buffer.from(ix.data).readBigUInt64LE(8).toString();
      }
      const acc = arc.getComputationAccAddress(DEVNET_CLUSTER, new anchor.BN(off));
      const info = await connection.getAccountInfo(acc, "confirmed");
      if (info && info.lamports > 0) todo.push({ off, acc, lamports: info.lamports, circuit: r.circuit });
      await sleep(150);
    }
  }
  console.log(`${todo.length} computation accounts hold rent`);
  for (let i = 0; i < todo.length; i += perTx) {
    const batch = todo.slice(i, i + perTx);
    const tx = new Transaction();
    for (const t of batch) {
      tx.add(
        await arciumProgram.methods
          .claimComputationRent(new anchor.BN(t.off), DEVNET_CLUSTER)
          .accountsPartial({ signer: payer.publicKey, comp: t.acc })
          .instruction(),
      );
    }
    const before = await connection.getBalance(payer.publicKey, "confirmed");
    let rec;
    try {
      const sig = await provider.sendAndConfirm(tx, [], { commitment: "confirmed" });
      const s = txSummary(await getTx(sig), sig);
      const after = await connection.getBalance(payer.publicKey, "confirmed");
      rec = { sig, claims: batch.length, rent_held: batch.reduce((a, t) => a + t.lamports, 0), payer_delta: after - before, fee: s.fee, cu: s.cu };
    } catch (e) {
      rec = { claims: batch.length, error: String(e.message || e).split("\n")[0].slice(0, 200), logs: (e.logs || []).filter((l) => /Error|failed/.test(l)) };
    }
    fs.appendFileSync("results/claims.jsonl", JSON.stringify(rec) + "\n");
    console.log(JSON.stringify(rec));
  }
}

function stats(xs) {
  const v = xs.filter((x) => typeof x === "number").sort((a, b) => a - b);
  if (!v.length) return null;
  const q = (p) => v[Math.min(v.length - 1, Math.floor(p * (v.length - 1) + 0.5))];
  return { n: v.length, min: v[0], median: q(0.5), p95: q(0.95), max: v[v.length - 1] };
}

function cmdSummary() {
  const out = {};
  for (const f of fs.readdirSync("results").filter((f) => f.endsWith(".jsonl"))) {
    const rows = fs.readFileSync(`results/${f}`, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
    const good = rows.filter((x) => x.ok);
    const ph = (k) => stats(good.map((x) => x.phases_ms?.[k]));
    out[f.replace(".jsonl", "")] = {
      runs: rows.length,
      ok: good.length,
      errors: rows.filter((x) => !x.ok).map((x) => x.error || "mask mismatch"),
      queue_processed_ms: ph("queue_processed"),
      queue_confirmed_ms: ph("queue_confirmed"),
      callback_processed_ms: ph("callback_processed"),
      callback_confirmed_ms: ph("callback_confirmed"),
      event_confirmed_ms: ph("event_confirmed"),
      queue_to_callback_processed_ms: stats(good.map((x) => (x.phases_ms?.callback_processed ?? NaN) - (x.phases_ms?.queue_processed ?? NaN)).filter((x) => !Number.isNaN(x))),
      slot_delta: stats(good.map((x) => x.slot_delta)),
      queue_tx_fee: stats(good.map((x) => x.queue_tx?.fee)),
      payer_total_lamports: stats(good.map((x) => x.payer_total_lamports)),
      comp_account_lamports_after: stats(good.map((x) => x.comp_account_lamports_after)),
      callback_tx_fee: stats(good.map((x) => x.callback_tx?.fee)),
      pyth_total_ms: stats(good.map((x) => x.pyth?.total_ms)),
      pyth_post_total_ms: stats(good.map((x) => x.pyth?.post_total_ms)),
      pyth_hermes_ms: stats(good.map((x) => x.pyth?.hermes_ms)),
      pyth_payer_lamports: stats(good.map((x) => x.pyth?.payer_lamports)),
      pyth_price_age_at_callback_ms: stats(good.map((x) => x.pyth?.price_age_at_callback_ms)),
    };
  }
  fs.writeFileSync("results/summary.json", JSON.stringify(out, null, 2));
  console.log(JSON.stringify(out, null, 1));
}

const [cmd, ...rest] = process.argv.slice(2);
const cmds = {
  chain: cmdChain,
  init: cmdInit,
  books: cmdBooks,
  run: () => cmdRun(rest[0], Number(rest[1] || 5)),
  pyth: () => cmdPyth(rest[0], Number(rest[1] || 1)),
  claim: () => cmdClaim(Number(rest[0] || 8)),
  summary: cmdSummary,
};
if (!cmds[cmd]) {
  console.log("usage: node scripts/measure.mjs chain|init|books|run <circuit> <runs>|pyth <circuit> <runs>|claim [per_tx]|summary");
  process.exit(1);
}
await cmds[cmd]();
process.exit(0);
