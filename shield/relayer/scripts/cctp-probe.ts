// Live CCTP probes, Solana devnet <> Hyperliquid testnet only. Results append to ./cctp-probe-results.jsonl.
//
//   node scripts/cctp-probe.ts check                          # PDAs, program state, balances, fees
//   node scripts/cctp-probe.ts simulate-empty                 # burn from an empty USDC account: must fail only at the burn
//   node scripts/cctp-probe.ts to-solana --wallet 2 --amount 3     # HyperCore -> Solana (sendToEvmWithData); --timeout <s>
//   node scripts/cctp-probe.ts to-hypercore --amount 2 [--to 0x..] # Solana -> HyperCore (deposit_for_burn_with_hook); default
//                                                                  # recipient is the probe address in ion-shield-cctp-probe-hl
//
// Keys: Keychain ion-hl-testnet-wallet-<n>, ion-shield-cctp-probe-hl, ion-solana-devnet-rpc (account "ion");
// Solana keypair file ~/.config/solana/ion-shield-cctp.json. Nothing here prints a key.
import { execFileSync } from "node:child_process";
import { appendFileSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { Connection, Keypair, PublicKey, Transaction } from "@solana/web3.js";
import { Wallet, getAddress } from "ethers";
import * as cctp from "../src/cctp.ts";

const NET = cctp.NETWORKS.testnet;
const MINT = NET.solanaUsdcMint;
const keychain = (service: string) =>
  execFileSync("security", ["find-generic-password", "-s", service, "-a", "ion", "-w"]).toString().trim();
const conn = new Connection(keychain("ion-solana-devnet-rpc"), "confirmed");
const solKeypair = Keypair.fromSecretKey(
  Uint8Array.from(JSON.parse(readFileSync(`${homedir()}/.config/solana/ion-shield-cctp.json`, "utf8"))),
);
const OWNER = solKeypair.publicKey;
const ATA = cctp.usdcAta(OWNER, MINT);

const arg = (name: string, fallback?: string) => {
  const i = process.argv.indexOf(`--${name}`);
  return i > 0 ? process.argv[i + 1] : fallback;
};
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const now = () => new Date().toISOString();
const record = (row: Record<string, unknown>) => {
  const line = JSON.stringify({ at: now(), ...row }, (_k, v) => (typeof v === "bigint" ? v.toString() : v));
  appendFileSync("cctp-probe-results.jsonl", line + "\n");
  console.log(line);
};

const post = async (url: string, body: unknown) =>
  (await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) })).json();
const hlPerp = async (user: string) =>
  Number((await post(`${NET.hyperliquidApi}/info`, { type: "clearinghouseState", user })).withdrawable ?? 0);
const hlSpotUsdc = async (user: string) => {
  const s = await post(`${NET.hyperliquidApi}/info`, { type: "spotClearinghouseState", user });
  return Number(s.balances?.find((b: { coin: string }) => b.coin === "USDC")?.total ?? 0);
};
const ataAmount = async () => {
  const a = await conn.getAccountInfo(ATA);
  return a ? a.data.readBigUInt64LE(64) : -1n;
};
const evm = async (method: string, params: unknown[]) => {
  const r = await post(NET.hyperEvm.rpc, { jsonrpc: "2.0", id: 1, method, params });
  if (r.error) throw new Error(`${method}: ${JSON.stringify(r.error)}`);
  return r.result;
};

async function sendSol(tx: Transaction, signers: Keypair[], label: string) {
  tx.feePayer = OWNER;
  const { blockhash, lastValidBlockHeight } = await conn.getLatestBlockhash();
  tx.recentBlockhash = blockhash;
  tx.sign(...signers);
  const solBefore = await conn.getBalance(OWNER);
  const t0 = Date.now();
  const sig = await conn.sendRawTransaction(tx.serialize());
  const conf = await conn.confirmTransaction({ signature: sig, blockhash, lastValidBlockHeight }, "confirmed");
  if (conf.value.err) throw new Error(`${label} failed: ${JSON.stringify(conf.value.err)} ${sig}`);
  const meta = (await conn.getTransaction(sig, { commitment: "confirmed", maxSupportedTransactionVersion: 0 }))?.meta;
  const solAfter = await conn.getBalance(OWNER);
  return { sig, confirmMs: Date.now() - t0, feeLamports: meta?.fee, solSpentLamports: solBefore - solAfter, t0 };
}

async function check() {
  const p = cctp.cctpPdas(MINT, cctp.DOMAIN_HYPEREVM);
  const keys = Object.entries(p);
  const infos = await conn.getMultipleAccountsInfo(keys.map(([, k]) => k));
  keys.forEach(([n, k], i) => {
    const a = infos[i];
    console.log(n.padEnd(22), k.toBase58().padEnd(45), a ? `owner ${a.owner.toBase58().slice(0, 8)} len ${a.data.length}` : "no account");
  });
  const tm = infos[keys.findIndex(([n]) => n === "tokenMessenger")]!.data;
  console.log("min_fee", tm.readUInt32LE(8 + 96 + 4 + 1 + 64), "fee_recipient", new PublicKey(tm.subarray(8 + 96 + 5, 8 + 96 + 37)).toBase58());
  console.log("solana", OWNER.toBase58(), "SOL", (await conn.getBalance(OWNER)) / 1e9, "USDC ATA", ATA.toBase58(), "amount", await ataAmount());
  for (const s of ["ion-hl-testnet-wallet-1", "ion-hl-testnet-wallet-2", "ion-shield-cctp-probe-hl"]) {
    const a = new Wallet(keychain(s)).address;
    console.log(s, a, "perp", await hlPerp(a), "spot USDC", await hlSpotUsdc(a));
  }
  for (const q of ["5/19?forward=true&hyperCoreDeposit=true", "19/5?forward=true"])
    console.log("fees", q, JSON.stringify(await (await fetch(`${NET.iris}/v2/burn/USDC/fees/${q}`)).json()));
}

function burnTx(amount: bigint, maxFee: bigint, recipient: string, event: Keypair) {
  const fwd = cctp.evmAddressToPubkey(NET.hyperEvm.cctpForwarder);
  return new Transaction().add(
    cctp.createAtaIdempotentIx(OWNER, OWNER, MINT),
    cctp.depositForBurnWithHookIx({
      owner: OWNER,
      payer: OWNER,
      burnTokenAccount: ATA,
      mint: MINT,
      amount,
      destinationDomain: cctp.DOMAIN_HYPEREVM,
      mintRecipient: fwd,
      destinationCaller: fwd,
      maxFee,
      minFinalityThreshold: cctp.FINALITY_FAST,
      hookData: cctpHook(recipient),
      messageSentEventData: event,
    }),
  );
}
const cctpHook = (recipient: string) => cctp.hyperCoreHookData(recipient, "perp");

async function simulateEmpty() {
  const recipient = new Wallet(keychain("ion-shield-cctp-probe-hl")).address;
  const amount = 2_000_000n;
  const { maxFee } = await cctp.fetchMaxFee("testnet", amount);
  const event = Keypair.generate();
  const tx = burnTx(amount, maxFee, recipient, event);
  tx.feePayer = OWNER;
  tx.recentBlockhash = (await conn.getLatestBlockhash()).blockhash;
  tx.sign(solKeypair, event);
  const sim = await conn.simulateTransaction(tx);
  const logs = sim.value.logs ?? [];
  record({ step: "simulate-empty", ataAmountBefore: await ataAmount(), err: sim.value.err, unitsConsumed: sim.value.unitsConsumed, logs });
}

// HyperCore -> HyperEVM credits run as system transactions: standard eth_getLogs and receipts skip them.
async function systemTxsTo(address: string, fromBlock: number, blocks: number) {
  const hits: { block: number; hash: string }[] = [];
  for (let b = fromBlock; b < fromBlock + blocks; b++) {
    const txs = (await evm("eth_getSystemTxsByBlockNumber", ["0x" + b.toString(16)])) as { hash: string; to: string }[] | null;
    for (const t of txs ?? []) if (t.to?.toLowerCase() === address.toLowerCase()) hits.push({ block: b, hash: t.hash });
  }
  return hits;
}

function decodeReceive(tx: NonNullable<Awaited<ReturnType<typeof conn.getTransaction>>>) {
  const keys = tx.transaction.message.staticAccountKeys;
  for (const ix of tx.transaction.message.compiledInstructions) {
    const data = Buffer.from(ix.data);
    if (!keys[ix.programIdIndex].equals(cctp.MESSAGE_TRANSMITTER_V2) || !data.subarray(0, 8).equals(cctp.RECEIVE_MESSAGE_DISCRIMINATOR)) continue;
    const m = data.subarray(12, 12 + data.readUInt32LE(8));
    const body = m.subarray(148);
    const u256 = (o: number) => BigInt("0x" + body.subarray(o, o + 32).toString("hex"));
    return {
      nonce: "0x" + m.subarray(12, 44).toString("hex"),
      finalityExecuted: m.readUInt32BE(144),
      amount: u256(68),
      maxFee: u256(132),
      feeExecuted: u256(164),
      messageSender: "0x" + body.subarray(112, 132).toString("hex"),
    };
  }
}

async function toSolana() {
  const n = arg("wallet", "2");
  const amount = arg("amount", "3")!;
  const timeoutMs = Number(arg("timeout", "900")) * 1000;
  const wallet = new Wallet(keychain(`ion-hl-testnet-wallet-${n}`));
  if (Number(amount) > 125) throw new Error("cap: never more than 125 USDC per run");
  const perpBefore = await hlPerp(wallet.address);
  if (perpBefore < Number(amount) + 1) throw new Error(`wallet ${n} has ${perpBefore} USDC, needs ${amount} + 1`);

  if ((await ataAmount()) < 0n) {
    const r = await sendSol(new Transaction().add(cctp.createAtaIdempotentIx(OWNER, OWNER, MINT)), [solKeypair], "create ATA");
    record({ step: "create-ata", ata: ATA.toBase58(), ...r });
  }
  const ataBefore = await ataAmount();
  const head0 = parseInt(await evm("eth_blockNumber", []), 16);
  const body = cctp.sendToEvmWithDataAction({ wallet, amount, ataOwner: OWNER });
  if (body.action.destinationRecipient !== ATA.toBase58()) throw new Error("recipient mismatch");
  const t0 = Date.now();
  const res = await post(`${NET.hyperliquidApi}/exchange`, body);
  record({ step: "to-solana:action", wallet: wallet.address, amount, destinationRecipient: ATA.toBase58(), nonce: body.nonce, response: res, postMs: Date.now() - t0, perpBefore, ataBefore, hyperEvmBlockAtSend: head0 });
  if (res.status !== "ok") return;

  for (;;) {
    const amt = await ataAmount();
    if (amt > ataBefore) {
      const t1 = Date.now();
      const sigs = await conn.getSignaturesForAddress(ATA, { limit: 5 });
      const recv = sigs.find((x) => (x.blockTime ?? 0) * 1000 >= t0 - 5_000 && !x.err);
      const tx = recv && (await conn.getTransaction(recv.signature, { commitment: "confirmed", maxSupportedTransactionVersion: 0 }));
      const msg = tx ? decodeReceive(tx) : undefined;
      const iris = msg && (await (await fetch(`${NET.iris}/v2/messages/${cctp.DOMAIN_HYPEREVM}?nonce=${msg.nonce}`)).json()).messages?.[0];
      record({
        step: "to-solana:arrived",
        received: amt - ataBefore,
        msFromAction: t1 - t0,
        solanaReceiveSig: recv?.signature,
        solanaReceiveBlockTime: recv?.blockTime,
        solanaFeePayer: tx?.transaction.message.staticAccountKeys[0].toBase58(),
        solanaFeeLamportsPaidByRelayer: tx?.meta?.fee,
        message: msg,
        irisForwardState: iris?.forwardState,
        irisForwardTxHash: iris?.forwardTxHash,
        hyperEvmSystemTxsToCoreDepositWallet: await systemTxsTo(NET.hyperEvm.coreDepositWallet, head0, 20).catch((e) => String(e)),
        perpAfter: await hlPerp(wallet.address),
      });
      return;
    }
    if (Date.now() - t0 > timeoutMs) {
      record({ step: "to-solana:timeout", msFromAction: Date.now() - t0, perpNow: await hlPerp(wallet.address) });
      return;
    }
    await sleep(1_500);
  }
}

async function toHyperCore() {
  const amount = BigInt(Math.round(Number(arg("amount", "2")) * 1e6));
  const recipient = getAddress(arg("to") ?? new Wallet(keychain("ion-shield-cctp-probe-hl")).address);
  const ataBefore = await ataAmount();
  if (ataBefore < amount) throw new Error(`ATA holds ${ataBefore}, needs ${amount}`);
  const perpBefore = await hlPerp(recipient);
  const spotBefore = await hlSpotUsdc(recipient);
  const fee = await cctp.fetchMaxFee("testnet", amount);
  const event = Keypair.generate();
  const tx = burnTx(amount, fee.maxFee, recipient, event);

  const simTx = burnTx(amount, fee.maxFee, recipient, event);
  simTx.feePayer = OWNER;
  simTx.recentBlockhash = (await conn.getLatestBlockhash()).blockhash;
  simTx.sign(solKeypair, event);
  const sim = await conn.simulateTransaction(simTx);
  if (sim.value.err) {
    record({ step: "to-hypercore:simulate", err: sim.value.err, logs: sim.value.logs });
    return;
  }
  const r = await sendSol(tx, [solKeypair, event], "deposit_for_burn_with_hook");
  record({ step: "to-hypercore:burn", recipient, amount, maxFee: fee.maxFee, bps: fee.bps, forwardFeeHigh: fee.forwardFeeHigh, messageSentEventData: event.publicKey.toBase58(), perpBefore, spotBefore, ...r });

  let attestedMs: number | null = null;
  let iris: cctp.IrisMessage | undefined;
  cctp.fetchAttestation(cctp.DOMAIN_SOLANA, r.sig).then((m) => {
    attestedMs = Date.now() - r.t0;
    iris = m;
  }, (e) => console.log("attestation:", String(e)));
  const deadline = Date.now() + 20 * 60_000;
  while (Date.now() < deadline) {
    const [perp, spot] = [await hlPerp(recipient), await hlSpotUsdc(recipient)];
    if (perp > perpBefore || spot > spotBefore) {
      const { message, attestation, ...rest } = iris ?? ({} as cctp.IrisMessage);
      record({
        step: "to-hypercore:credited",
        recipient,
        perpCredited: perp - perpBefore,
        spotCredited: spot - spotBefore,
        msFromBurnSend: Date.now() - r.t0,
        msAttested: attestedMs,
        iris: rest,
      });
      return;
    }
    const failed = await coreDepositFailure(recipient, r.t0);
    if (failed) {
      const { message, attestation, ...rest } = iris ?? ({} as cctp.IrisMessage);
      record({ step: "to-hypercore:rejected-by-hypercore", recipient, msFromBurnSend: Date.now() - r.t0, msAttested: attestedMs, hyperCore: failed, iris: rest });
      return;
    }
    await sleep(1_500);
  }
  record({ step: "to-hypercore:timeout", recipient, msAttested: attestedMs });
}

// The CoreDepositWallet's CoreWriter sendAsset can fail on HyperCore after the EVM side succeeded; only the explorer shows it.
async function coreDepositFailure(recipient: string, sinceMs: number) {
  const explorer = NET.hyperliquidApi.replace("api.", "rpc.") + "/explorer";
  const d = await post(explorer, { type: "userDetails", user: NET.hyperEvm.coreDepositWallet }).catch(() => undefined);
  const tx = d?.txs?.find(
    (t: { time: number; error: string | null; action: { destination?: string } }) =>
      t.time >= sinceMs && t.error && t.action?.destination?.toLowerCase() === recipient.toLowerCase(),
  );
  return tx && { hash: tx.hash, time: new Date(tx.time).toISOString(), error: tx.error, action: tx.action };
}

const cmd = process.argv[2];
if (cmd === "check") await check();
else if (cmd === "simulate-empty") await simulateEmpty();
else if (cmd === "to-solana") await toSolana();
else if (cmd === "to-hypercore") await toHyperCore();
else console.log("usage: check | simulate-empty | to-solana --wallet <n> --amount <usdc> | to-hypercore --amount <usdc>");
