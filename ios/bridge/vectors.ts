// Writes ios/IonTests/Vectors/shield-tx.json: Solana v0 messages built the way the bridge builds
// them (anchor instruction builders, the ComputeBudget prefix, an address lookup table) and the
// close_credit return message and signature built the way shield/relayer does. The phone's
// message check and return signing must reproduce them (IonTests/ShieldTxTests.swift).
//
//   ios/bridge/node_modules/.bin/tsx ios/bridge/vectors.ts      (after ios/bridge/run.sh linked node_modules)
//
// Every input is fixed, so a rerun gives the same file.
import { createHash } from "node:crypto";
import { writeFileSync } from "node:fs";
import anchorPkg from "@anchor-lang/core";
import { AddressLookupTableAccount, ComputeBudgetProgram, Connection, Keypair, PublicKey, SystemProgram, TransactionMessage } from "@solana/web3.js";
import { Wallet } from "ethers";
import { returnMessage, returnSignatureIx, ShieldClient } from "../../shield/relayer/src/shield.js";

const { BN } = anchorPkg as unknown as { BN: any };
const seed = (label: string) => createHash("sha256").update(`ion-g4-shield-vectors/${label}`).digest();
const payer = Keypair.fromSeed(seed("payer"));
const owner = Keypair.fromSeed(seed("owner"));
const recipient = Keypair.fromSeed(seed("recipient"));
const client = new ShieldClient(new Connection("http://127.0.0.1:1"), payer);
const pool = new PublicKey("BABEvc6k9nAGmKdfbSLk4kbajaCTnZKDd4n9GetcwLvf");
const inbox = new PublicKey("D1gPfBfGYgEgY6NAfmHxbGK1LDQieePHGR73YyCrxz6d");
const vault = new PublicKey("51d6oTxvx5zpGrwDeQmgbTNqWtWMnE9j7bXLLAZgQVZm");
const blockhash = new PublicKey(seed("blockhash")).toBase58();
const offset = new BN(seed("offset").subarray(0, 8), "le");
const slotId = BigInt("0x" + seed("slot").subarray(0, 16).toString("hex"));
const slot = client.slotPda(pool, slotId);
const accounts = (name: string) => client.arciumAccounts(name, offset);
const lut = new AddressLookupTableAccount({
  key: new PublicKey(seed("lut")),
  state: { deactivationSlot: BigInt("18446744073709551615"), lastExtendedSlot: 0, lastExtendedSlotStartIndex: 0, authority: undefined,
    addresses: Object.values(accounts("withdraw")).filter((k) => !k.equals(accounts("withdraw").computationAccount)) },
});

async function message(ix: any, extra: any[] = []) {
  return Buffer.from(new TransactionMessage({
    payerKey: payer.publicKey, recentBlockhash: blockhash,
    instructions: [ComputeBudgetProgram.setComputeUnitLimit({ units: 400_000 }), ...extra, ix],
  }).compileToV0Message([lut]).serialize()).toString("hex");
}

const base = { payer: payer.publicKey, owner: owner.publicKey, shieldPool: pool, inbox, slot };
const size = 100_000_000n;
const destination = "0x" + seed("destination").subarray(0, 20).toString("hex");
const fund = await client.program.methods
  .fundRequest(offset, new BN(size.toString()), Array.from(Buffer.from(destination.slice(2), "hex")), new BN(59_000_000))
  .accountsPartial({ ...base, ...accounts("fund_request") }).instruction();
const amount = 10_000_000n;
const recipientAta = PublicKey.findProgramAddressSync(
  [recipient.publicKey.toBuffer(), new PublicKey("TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA").toBuffer(), new PublicKey("6xrXy8HFMpp4ELfUidCjEASNcbGxLDBu5EBeBAUedLSR").toBuffer()],
  new PublicKey("ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL"))[0];
const withdraw = await client.program.methods.withdraw(offset, new BN(amount.toString()))
  .accountsPartial({ ...base, recipient: recipientAta, vault, ...accounts("withdraw") }).instruction();
const stranger = Keypair.fromSeed(seed("stranger")).publicKey;
const withdrawElsewhere = await client.program.methods.withdraw(offset, new BN(amount.toString()))
  .accountsPartial({ ...base, recipient: stranger, vault, ...accounts("withdraw") }).instruction();
const drain = SystemProgram.transfer({ fromPubkey: owner.publicKey, toPubkey: stranger, lamports: 1 });

// Security review C2: the bridge puts its own key B in the owner position and the phone's key O in
// as an extra signer the program ignores. The data bytes match what the phone asked for.
const bridgeOwner = Keypair.fromSeed(seed("bridge-owner"));
const phoneAsExtraSigner = [{ pubkey: owner.publicKey, isSigner: true, isWritable: false }];
const viewPub = seed("view-pub");
const slotNonce = new BN(seed("slot-nonce").subarray(0, 8), "le");
const zeroCt = seed("zero-ct");
const cursor = 3;
const openSlot = await client.program.methods.openSlot(new BN(slotId.toString()), Array.from(viewPub), slotNonce, Array.from(zeroCt), cursor)
  .accountsPartial({ payer: payer.publicKey, owner: owner.publicKey, shieldPool: pool, inbox }).instruction();
const openSlotForBridge = await client.program.methods.openSlot(new BN(slotId.toString()), Array.from(viewPub), slotNonce, Array.from(zeroCt), cursor)
  .accountsPartial({ payer: payer.publicKey, owner: bridgeOwner.publicKey, shieldPool: pool, inbox })
  .remainingAccounts(phoneAsExtraSigner).instruction();
const fundForBridge = await client.program.methods.fundRequest(offset, new BN(size.toString()), Array.from(Buffer.from(destination.slice(2), "hex")), new BN(7))
  .accountsPartial({ ...base, owner: bridgeOwner.publicKey, ...accounts("fund_request") })
  .remainingAccounts(phoneAsExtraSigner).instruction();

// close_credit: the funded address signs the exact credit (shield/relayer returnSignatureIx).
const funded = new Wallet("0x" + seed("funded").toString("hex"));
const enc = { pubkey: Array.from(seed("enc-pub")), nonce: new BN(seed("enc-nonce").subarray(0, 8), "le"), ct: Array.from(seed("enc-ct")) };
const returned = 98_962_307n;
const msg = returnMessage(pool, returned, enc);
const ix = returnSignatureIx(funded, msg, 1);
// Secp256k1 instruction data: 1 + 11 offsets, then eth address (20), signature (64), recovery id (1), message.
const data = ix.data;
const out = {
  note: "Built with shield/relayer (anchor 1.2.2 builders, @solana/web3.js) from fixed seeds. Hex throughout.",
  owner: owner.publicKey.toBuffer().toString("hex"),
  payer: payer.publicKey.toBuffer().toString("hex"),
  recipient_owner: recipient.publicKey.toBuffer().toString("hex"),
  recipient_ata: recipientAta.toBuffer().toString("hex"),
  fund_request: { message: await message(fund), size: size.toString(), destination },
  fund_request_with_transfer: await message(fund, [drain]),
  withdraw: { message: await message(withdraw), amount: amount.toString() },
  withdraw_elsewhere: await message(withdrawElsewhere),
  pool: pool.toBuffer().toString("hex"),
  slot_id: slotId.toString(),
  slot: slot.toBuffer().toString("hex"),
  open_slot: { message: await message(openSlot), view_pub: viewPub.toString("hex"), nonce: slotNonce.toString(), zero_ct: zeroCt.toString("hex"), cursor },
  open_slot_owned_by_bridge: await message(openSlotForBridge),
  fund_request_owned_by_bridge: await message(fundForBridge),
  close_credit: {
    funded_key: "0x" + seed("funded").toString("hex"), funded_address: funded.address.toLowerCase(), pool: pool.toBuffer().toString("hex"),
    amount: returned.toString(), pubkey: Buffer.from(enc.pubkey).toString("hex"), nonce: enc.nonce.toString(), ct: Buffer.from(enc.ct).toString("hex"),
    message: msg.toString("hex"),
    signature: Buffer.from(data.subarray(12 + 20, 12 + 20 + 64)).toString("hex"), recovery_id: data[12 + 20 + 64],
  },
};
writeFileSync(new URL("../IonTests/Vectors/shield-tx.json", import.meta.url), JSON.stringify(out, null, 1) + "\n");
console.log("wrote ios/IonTests/Vectors/shield-tx.json");
