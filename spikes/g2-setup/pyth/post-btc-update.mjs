// Post one Pyth BTC/USD pull update to Solana devnet with full Wormhole
// verification, read it back on chain, then close the accounts to recover rent.
// Prints the latency and the cost, and appends one JSON line to results.jsonl.
//
//   node pyth/post-btc-update.mjs
//
// Needs: Keychain services ion-solana-devnet-rpc and ion-pyth-api-key
// (account "ion"), and the funded wallet ~/.config/solana/ion-g2.json.
//
// The receiver SDK is loaded through its CJS build: its ESM build imports
// jito-ts by an extensionless path that Node rejects.
import { createRequire } from "module";
import { execFileSync } from "child_process";
import fs from "fs";
import os from "os";
import path from "path";

const require = createRequire(import.meta.url);
const { Connection, Keypair, LAMPORTS_PER_SOL } = require("@solana/web3.js");
const anchor = require("@coral-xyz/anchor");
const {
  PythSolanaReceiver,
  DEFAULT_RECEIVER_PROGRAM_ID,
  DEFAULT_WORMHOLE_PROGRAM_ID,
} = require("@pythnetwork/pyth-solana-receiver");
const { HermesClient } = require("@pythnetwork/hermes-client");

const HERMES = "https://pyth.dourolabs.app/hermes";
const BTC_USD =
  "0xe62df6c8b4a85fe1a67db44dc12de5db330f7ac66b72dc658afedf0f4a415b43";
const WALLET = path.join(os.homedir(), ".config/solana/ion-g2.json");
const RESULTS = new URL("./results.jsonl", import.meta.url);

const keychain = (service) =>
  execFileSync("security", ["find-generic-password", "-s", service, "-a", "ion", "-w"])
    .toString()
    .trim();

const connection = new Connection(keychain("ion-solana-devnet-rpc"), "confirmed");
const payer = Keypair.fromSecretKey(
  Uint8Array.from(JSON.parse(fs.readFileSync(WALLET, "utf8"))),
);
const receiver = new PythSolanaReceiver({
  connection,
  wallet: new anchor.Wallet(payer),
});
const hermes = new HermesClient(HERMES, { accessToken: keychain("ion-pyth-api-key") });

const fees = async (sigs) => {
  let total = 0;
  for (const sig of sigs) {
    const tx = await connection.getTransaction(sig, {
      commitment: "confirmed",
      maxSupportedTransactionVersion: 0,
    });
    total += tx?.meta?.fee ?? 0;
  }
  return total;
};

const record = {
  at: new Date().toISOString(),
  feed: "BTC/USD",
  hermes: HERMES,
  receiver_program: DEFAULT_RECEIVER_PROGRAM_ID.toBase58(),
  wormhole_program: DEFAULT_WORMHOLE_PROGRAM_ID.toBase58(),
  payer: payer.publicKey.toBase58(),
};

const balStart = await connection.getBalance(payer.publicKey);

// 1. Fetch the signed update from Hermes.
const t0 = Date.now();
const update = await hermes.getLatestPriceUpdates([BTC_USD], {
  encoding: "base64",
  parsed: true,
});
record.hermes_ms = Date.now() - t0;
const parsed = update.parsed[0].price;
record.hermes_price = Number(parsed.price) * 10 ** parsed.expo;
record.age_at_fetch_ms = Date.now() - parsed.publish_time * 1000;

// 2. Post it: encoded VAA, full guardian verification, PriceUpdateV2 account.
// Accounts are kept open here so step 3 can read the result on chain; the
// backstop itself would pass closeUpdateAccounts: true and close in the same set.
const postBuilder = receiver.newTransactionBuilder({ closeUpdateAccounts: false });
await postBuilder.addPostPriceUpdates(update.binary.data);
const updateAccount = postBuilder.getPriceUpdateAccount(BTC_USD);
const postTxs = await postBuilder.buildVersionedTransactions({
  computeUnitPriceMicroLamports: 0,
});
const postSigs = await receiver.provider.sendAll(postTxs, {
  skipPreflight: true,
  commitment: "confirmed",
});
record.post_txs = postSigs.length;
record.fetch_to_verified_ms = Date.now() - t0;
record.post_ms = record.fetch_to_verified_ms - record.hermes_ms;
const balPosted = await connection.getBalance(payer.publicKey);

// 3. Read the update back from the chain.
const onchain = await receiver.fetchPriceUpdateAccount(updateAccount);
if (!onchain) throw new Error(`no PriceUpdateV2 at ${updateAccount.toBase58()}`);
const msg = onchain.priceMessage;
record.update_account = updateAccount.toBase58();
record.onchain_feed_matches =
  Buffer.from(msg.feedId).toString("hex") === BTC_USD.slice(2);
record.onchain_price = Number(msg.price.toString()) * 10 ** msg.exponent;
record.onchain_publish_time = Number(msg.publishTime.toString());
record.verification = Object.keys(onchain.verificationLevel)[0];

// 4. Close the update account and the encoded VAA to recover the rent.
const closeTxs = await receiver.batchIntoVersionedTransactions(
  [
    ...(await receiver.buildClosePreviousEncodedVaasInstructions(10)),
    await receiver.buildClosePriceUpdateInstruction(updateAccount),
  ],
  { computeUnitPriceMicroLamports: 0 },
);
const closeSigs = await receiver.provider.sendAll(closeTxs, {
  skipPreflight: true,
  commitment: "confirmed",
});
const balEnd = await connection.getBalance(payer.publicKey);

record.close_txs = closeSigs.length;
const postFees = await fees(postSigs);
record.rent_locked_lamports = balStart - balPosted - postFees;
record.fee_lamports = postFees + (await fees(closeSigs));
record.net_cost_lamports = balStart - balEnd;
record.net_cost_sol = record.net_cost_lamports / LAMPORTS_PER_SOL;
record.signatures = { post: postSigs, close: closeSigs };

fs.appendFileSync(RESULTS, JSON.stringify(record) + "\n");
console.log(JSON.stringify(record, null, 2));
