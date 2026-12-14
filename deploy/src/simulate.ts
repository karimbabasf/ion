// simulateTransaction against real mainnet with sigVerify false and replaceRecentBlockhash: nothing
// is signed for real and nothing is sent. Writes deploy/evidence/mainnet-simulations.json.
//
//   node src/simulate.ts
//
// 1. Circle CCTP V2 deposit_for_burn_with_hook to the HyperCore forwarder (Shield's mainnet route),
//    at each Shield size, from an existing USDC holder; the post-simulation MessageSent account is
//    decoded to check domain, recipient, caller and hook data.
// 2. Pyth: a fresh Hermes update through the mainnet receiver, for every coin: the atomic
//    post_update (one transaction) and the first transaction of the fully verified post Ion uses
//    (the second needs the first's encoded VAA account, so it runs on the fork instead).
import { createRequire } from "node:module";
import { HermesClient } from "@pythnetwork/hermes-client";
import {
  Keypair,
  PublicKey,
  TransactionInstruction,
  TransactionMessage,
  VersionedTransaction,
  type AccountMeta,
} from "@solana/web3.js";
import { network, type Network } from "../../config/networks.ts";
import * as cctp from "../../shield/relayer/src/cctp.ts";
import { connection, keychain, rpc, rpcLabel, rpcUrl, writeEvidence } from "./lib.ts";

const require = createRequire(import.meta.url);
// shield/relayer/src/cctp.ts runs on shield/relayer's own copy of web3.js and checks instanceof
// PublicKey, so its inputs are built from that copy (node shares the CJS instance with its ESM import).
const shieldWeb3 = createRequire(new URL("../../shield/relayer/package.json", import.meta.url))("@solana/web3.js");
const spk = (k: PublicKey) => new shieldWeb3.PublicKey(k.toBase58());

interface SimResult {
  err: unknown;
  logs: string[] | null;
  unitsConsumed?: number;
  accounts?: ({ data: [string, string]; lamports: number } | null)[] | null;
}

/** web3.js objects built by shield/relayer code come from its own copy of the library. */
function rehome(ix: { programId: { toBase58(): string }; keys: { pubkey: { toBase58(): string }; isSigner: boolean; isWritable: boolean }[]; data: Uint8Array }): TransactionInstruction {
  return new TransactionInstruction({
    programId: new PublicKey(ix.programId.toBase58()),
    keys: ix.keys.map((k): AccountMeta => ({ pubkey: new PublicKey(k.pubkey.toBase58()), isSigner: k.isSigner, isWritable: k.isWritable })),
    data: Buffer.from(ix.data),
  });
}

/** Unsigned v0 transaction, simulated with sigVerify off. Returns size, CU, error, log tail. */
export async function simulate(url: string, payer: PublicKey, ixs: TransactionInstruction[], postAccounts: PublicKey[] = [], lookupTables: import("@solana/web3.js").AddressLookupTableAccount[] = []) {
  const msg = new TransactionMessage({ payerKey: payer, recentBlockhash: PublicKey.default.toBase58(), instructions: ixs }).compileToV0Message(lookupTables);
  const tx = new VersionedTransaction(msg);
  const bytes = tx.serialize();
  const r = await rpc<{ value: SimResult }>(url, "simulateTransaction", [
    Buffer.from(bytes).toString("base64"),
    {
      encoding: "base64",
      sigVerify: false,
      replaceRecentBlockhash: true,
      commitment: "confirmed",
      ...(postAccounts.length ? { accounts: { encoding: "base64", addresses: postAccounts.map((a) => a.toBase58()) } } : {}),
    },
  ]);
  return { ok: r.value.err === null, err: r.value.err, tx_bytes: bytes.length, units: r.value.unitsConsumed ?? null, logs_tail: (r.value.logs ?? []).slice(-6), post: r.value.accounts ?? null };
}

/** A wallet (system-owned, with SOL) holding at least `minUsdc` USDC, found among the token
 * balances of recent transactions that touched the USDC mint. getTokenLargestAccounts is refused
 * for USDC (too many accounts). */
async function findUsdcHolder(url: string, net: Network, minUsdc: number) {
  const conn = connection(url);
  const mint = net.cctp!.usdc_mint;
  const sigs = await conn.getSignaturesForAddress(new PublicKey(mint), { limit: 200 }, "confirmed");
  const seen = new Set<string>();
  for (const s of sigs.filter((x) => !x.err)) {
    // Mainnet now carries version 1 transactions, which web3.js 1.x cannot parse: skip those.
    const tx = await conn.getTransaction(s.signature, { commitment: "confirmed", maxSupportedTransactionVersion: 0 }).catch(() => null);
    if (!tx?.meta?.postTokenBalances) continue;
    const keys = tx.transaction.message.getAccountKeys({ accountKeysFromLookups: tx.meta.loadedAddresses });
    for (const b of tx.meta.postTokenBalances) {
      if (b.mint !== mint || !b.owner || seen.has(b.owner) || (b.uiTokenAmount.uiAmount ?? 0) < minUsdc) continue;
      seen.add(b.owner);
      const owner = new PublicKey(b.owner);
      const tokenAccount = keys.get(b.accountIndex)!;
      const [o, t] = await conn.getMultipleAccountsInfo([owner, tokenAccount], "confirmed");
      if (!o || o.owner.toBase58() !== "11111111111111111111111111111111" || o.lamports < 50_000_000 || !t) continue;
      const amount = Number(t.data.readBigUInt64LE(64)) / 1e6;
      if (amount >= minUsdc) return { tokenAccount, owner, usdc: amount, sol: o.lamports / 1e9 };
    }
  }
  throw new Error(`no system-owned wallet with ${minUsdc} USDC and SOL in the last 200 USDC mint transactions`);
}

/** MessageSentEventData: discriminator 8, rent_payer 32, created_at 8, message vec (u32 len + bytes).
 * CCTP V2 message: version 4, source domain 4, destination domain 4, nonce 32, sender 32, recipient
 * 32 (the remote TokenMessenger), destination caller 32, min finality 4, finality executed 4, then
 * the burn message body. */
function decodeMessageSent(b64: string) {
  const d = Buffer.from(b64, "base64");
  const len = d.readUInt32LE(48);
  const m = d.subarray(52, 52 + len);
  const body = m.subarray(148);
  // Burn message body V2: version 4, burn token 32, mint recipient 32, amount 32, message sender 32,
  // max fee 32, fee executed 32, expiration block 32, hook data rest.
  return {
    version: m.readUInt32BE(0),
    source_domain: m.readUInt32BE(4),
    destination_domain: m.readUInt32BE(8),
    recipient: "0x" + m.subarray(76 + 12, 108).toString("hex"),
    destination_caller: "0x" + m.subarray(108 + 12, 140).toString("hex"),
    min_finality: m.readUInt32BE(140),
    mint_recipient: "0x" + body.subarray(36 + 12, 68).toString("hex"),
    amount: Number(BigInt("0x" + body.subarray(68, 100).toString("hex"))) / 1e6,
    max_fee: Number(BigInt("0x" + body.subarray(132, 164).toString("hex"))) / 1e6,
    hook_data_hex: body.subarray(228).toString("hex"),
  };
}

async function cctpSimulations(url: string, net: Network) {
  const c = net.cctp!;
  const sizes = net.shield?.sizes_usdc ?? [100];
  const holder = await findUsdcHolder(url, net, Math.max(...sizes));
  const forwarder = cctp.evmAddressToPubkey(c.hypercore_forwarder);
  const recipient = "0x000000000000000000000000000000000000dEaD";
  const out = [];
  for (const usdc of sizes) {
    const amount = BigInt(usdc) * 1_000_000n;
    const fee = await cctp.fetchMaxFee("mainnet", amount);
    const event = Keypair.generate().publicKey;
    const ix = cctp.depositForBurnWithHookIx({
      owner: spk(holder.owner),
      payer: spk(holder.owner),
      burnTokenAccount: spk(holder.tokenAccount),
      mint: spk(new PublicKey(c.usdc_mint)),
      amount,
      destinationDomain: c.hyperevm_domain,
      mintRecipient: forwarder,
      destinationCaller: forwarder,
      maxFee: fee.maxFee,
      minFinalityThreshold: cctp.FINALITY_FAST,
      hookData: cctp.hyperCoreHookData(recipient, "perp"),
      messageSentEventData: spk(event),
    });
    const sim = await simulate(url, holder.owner, [rehome(ix)], [event]);
    const posted = sim.post?.[0] ? decodeMessageSent(sim.post[0].data[0]) : null;
    out.push({
      usdc,
      max_fee_usdc: Number(fee.maxFee) / 1e6,
      fee_bps: fee.bps,
      forward_fee_high_usdc: Number(fee.forwardFeeHigh) / 1e6,
      ok: sim.ok,
      err: sim.err,
      tx_bytes: sim.tx_bytes,
      units: sim.units,
      event_rent_lamports: sim.post?.[0]?.lamports ?? null,
      message: posted,
      checks: posted
        ? {
            destination_domain_19: posted.destination_domain === c.hyperevm_domain,
            recipient_is_remote_token_messenger: posted.recipient.toLowerCase() === c.hyperevm_token_messenger.toLowerCase(),
            caller_is_forwarder: posted.destination_caller.toLowerCase() === c.hypercore_forwarder.toLowerCase(),
            mint_recipient_is_forwarder: posted.mint_recipient.toLowerCase() === c.hypercore_forwarder.toLowerCase(),
            hook_data_carries_recipient: posted.hook_data_hex.includes(recipient.slice(2).toLowerCase()),
            amount_matches: posted.amount === usdc,
            fast_finality: posted.min_finality === cctp.FINALITY_FAST,
          }
        : null,
      logs_tail: sim.logs_tail,
    });
  }
  return { holder: { owner: holder.owner.toBase58(), token_account: holder.tokenAccount.toBase58(), usdc: holder.usdc }, burns: out };
}

async function pythSimulations(url: string, net: Network, payer: PublicKey) {
  const hermes = new HermesClient(net.pyth.hermes, { headers: { Authorization: `Bearer ${keychain(net.pyth.hermes_keychain)}` } });
  const conn = connection(url);
  // CommonJS on purpose: the ESM build of the receiver SDK cannot resolve jito-ts (relayer does the same).
  const { PythSolanaReceiver } = require("@pythnetwork/pyth-solana-receiver");
  const coral = require(require.resolve("@coral-xyz/anchor", { paths: [require.resolve("@pythnetwork/pyth-solana-receiver")] }));
  const wallet = new coral.Wallet(Keypair.generate());
  Object.defineProperty(wallet, "publicKey", { value: payer });
  const receiver = new PythSolanaReceiver({ connection: conn, wallet });
  const out = [];
  const simulateRaw = async (tx: VersionedTransaction) => {
    const r = await rpc<{ value: SimResult }>(url, "simulateTransaction", [
      Buffer.from(tx.serialize()).toString("base64"),
      { encoding: "base64", sigVerify: false, replaceRecentBlockhash: true, commitment: "confirmed" },
    ]);
    return { ok: r.value.err === null, err: r.value.err, tx_bytes: tx.serialize().length, units: r.value.unitsConsumed ?? null, logs_tail: (r.value.logs ?? []).slice(-4) };
  };
  for (const coin of net.coins) {
    const upd = await hermes.getLatestPriceUpdates([coin.pyth_feed], { encoding: "base64" });
    const data = upd.binary.data;
    const age = Math.floor(Date.now() / 1000) - (upd.parsed?.[0]?.price.publish_time ?? 0);
    const atomic = receiver.newTransactionBuilder({ closeUpdateAccounts: false });
    await atomic.addPostPartiallyVerifiedPriceUpdates(data);
    const atomicTxs = await atomic.buildVersionedTransactions({ computeUnitPriceMicroLamports: 0 });
    const full = receiver.newTransactionBuilder({ closeUpdateAccounts: false });
    await full.addPostPriceUpdates(data);
    const fullTxs = await full.buildVersionedTransactions({ computeUnitPriceMicroLamports: 0 });
    out.push({
      coin: coin.name,
      hermes_age_s: age,
      atomic_post: { transactions: atomicTxs.length, ...(await simulateRaw(atomicTxs[0].tx)) },
      // The first transaction (create + init encoded VAA + first write) stands alone; the second
      // needs its account, so the full verified post runs on the fork.
      verified_post: { transactions: fullTxs.length, first_tx: await simulateRaw(fullTxs[0].tx) },
    });
  }
  return out;
}

if (import.meta.main) {
  const net = network("mainnet");
  const url = rpcUrl(net);
  const cctpOut = await cctpSimulations(url, net);
  const pythOut = await pythSimulations(url, net, new PublicKey(cctpOut.holder.owner));
  const record = { at: new Date().toISOString(), rpc: rpcLabel(url), sig_verify: false, sent: false, cctp: cctpOut, pyth: pythOut };
  const file = writeEvidence("mainnet-simulations.json", record);
  for (const b of cctpOut.burns) console.log(`cctp burn ${b.usdc} USDC: ${b.ok ? "ok" : `FAIL ${JSON.stringify(b.err)}`} ${b.tx_bytes} bytes ${b.units} CU, max fee ${b.max_fee_usdc} USDC, checks ${b.checks ? Object.values(b.checks).every(Boolean) : "n/a"}`);
  for (const p of pythOut) console.log(`pyth ${p.coin} (Hermes ${p.hermes_age_s} s old): atomic ${p.atomic_post.ok ? "ok" : `FAIL ${JSON.stringify(p.atomic_post.err)}`} ${p.atomic_post.tx_bytes} bytes ${p.atomic_post.units} CU; verified post ${p.verified_post.transactions} txs, first ${p.verified_post.first_tx.ok ? "ok" : `FAIL ${JSON.stringify(p.verified_post.first_tx.err)}`} ${p.verified_post.first_tx.units} CU`);
  console.log(`wrote ${file}`);
}
