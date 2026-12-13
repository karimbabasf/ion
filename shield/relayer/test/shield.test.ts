import assert from "node:assert/strict";
import test from "node:test";
import { hyperCoreHookData } from "../src/cctp.js";
import { screenDeposit } from "../src/screening.js";

test("CCTP hook data matches the worked example in CCTP.md and the program's layout", () => {
  const hex = hyperCoreHookData("0xeD5772485AAf2ea4510B611644834418F3Dad982", "perp").toString("hex");
  assert.equal(hex, "636374702d666f72776172640000000000000000000000000000000000000018ed5772485aaf2ea4510b611644834418f3dad98200000000");
});

test("screening refuses a listed depositor and allows others", () => {
  const list = new Set(["Bad1111111111111111111111111111111111111111"]);
  assert.equal(screenDeposit("Bad1111111111111111111111111111111111111111", list).allowed, false);
  assert.equal(screenDeposit("Good111111111111111111111111111111111111111", list).allowed, true);
});

test("close_credit signature instruction has the layout the program checks", async () => {
  const { PublicKey } = await import("@solana/web3.js");
  const { Wallet, Signature, keccak256, recoverAddress, hexlify } = await import("ethers");
  const { returnMessage, returnSignatureIx } = await import("../src/shield.js");
  const anchorMod: any = await import("@anchor-lang/core");
  const BN = (anchorMod.default ?? anchorMod).BN;
  const pool = new PublicKey("BABEvc6k9nAGmKdfbSLk4kbajaCTnZKDd4n9GetcwLvf");
  const enc = { pubkey: Array(32).fill(7), nonce: new BN(5), ct: Array(32).fill(9) };
  const msg = returnMessage(pool, 98_962_307n, enc);
  assert.equal(msg.length, 26 + 32 + 8 + 32 + 16 + 32);
  assert.equal(msg.subarray(58, 66).readBigUInt64LE(), 98_962_307n);
  const d = new Wallet(Wallet.createRandom().privateKey);
  const data = returnSignatureIx(d, msg, 1).data;
  const at = (o: number) => data.readUInt16LE(o);
  assert.equal(data[0], 1);
  assert.deepEqual([data[3], data[6], data[11]], [1, 1, 1]);
  assert.equal(hexlify(data.subarray(at(4), at(4) + 20)), d.address.toLowerCase());
  assert.ok(data.subarray(at(7), at(7) + at(9)).equals(msg));
  const sig = data.subarray(at(1), at(1) + 64);
  const recovered = recoverAddress(keccak256(msg), Signature.from({ r: hexlify(sig.subarray(0, 32)), s: hexlify(sig.subarray(32)), v: 27 + data[at(1) + 64] }));
  assert.equal(recovered, d.address);
});

test("reclaim message matches the program's layout (vector shared with lib.rs reclaim_message_layout)", async () => {
  const { PublicKey } = await import("@solana/web3.js");
  const { reclaimMessage, RECLAIM_DOMAIN } = await import("../src/shield.js");
  const m = reclaimMessage(new PublicKey(Buffer.alloc(32, 7)), 0x0102030405060708n, 0x0a0b, new PublicKey(Buffer.alloc(32, 9)));
  const want = Buffer.concat([RECLAIM_DOMAIN, Buffer.alloc(32, 7), Buffer.from("0807060504030201", "hex"), Buffer.from("0b0a", "hex"), Buffer.alloc(32, 9)]);
  assert.equal(m.toString("hex"), want.toString("hex"));
});

test("a return account is the ATA of the funded marker, which is off the curve", async () => {
  const { Connection, Keypair, PublicKey } = await import("@solana/web3.js");
  const { ShieldClient } = await import("../src/shield.js");
  const client = new ShieldClient(new Connection("http://127.0.0.1:1"), Keypair.generate());
  const pool = new PublicKey(Buffer.alloc(32, 7));
  const marker = client.fundedPda(pool, "0xeD5772485AAf2ea4510B611644834418F3Dad982");
  assert.equal(PublicKey.isOnCurve(marker.toBytes()), false);
  assert.notEqual(client.fundedPda(pool, "0x" + "11".repeat(20)).toBase58(), marker.toBase58());
  assert.ok(client.returnAccount(marker, new PublicKey(Buffer.alloc(32, 3))) instanceof PublicKey);
});
