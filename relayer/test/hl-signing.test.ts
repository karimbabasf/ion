// Vectors from the Hyperliquid Python SDK, the same ones ios/IonTests/HLSignerTests.swift pins.
// "SDK test" vectors come from tests/signing_test.py (hyperliquid-python-sdk commit 2fdb18f);
// "SDK generated" vectors were produced by running hyperliquid-python-sdk 0.24.1 on the same
// throwaway key. The SDK strips leading zeros from r and s, so parts compare as numbers.
import { test } from "node:test";
import assert from "node:assert/strict";
import { SigningKey } from "ethers";
import * as A from "../src/hl/actions.ts";
import type { MsgValue } from "../src/hl/msgpack.ts";
import { actionHash, signApproveAgent, signL1, approveAgentDigest, userSignedDigest, type Signature } from "../src/hl/signing.ts";
import { toE8, wire, validPrice, floorSize, slipped } from "../src/hl/wire.ts";

const key = new SigningKey("0x0123456789012345678901234567890123456789012345678901234567890123");
const VAULT = "0x1719884eb866cb12b2287399b15f7db5e7d775ea";

function expectSig(sig: Signature, r: string, s: string, v: number, what: string) {
  assert.equal(BigInt(sig.r), BigInt(r), `${what}: r`);
  assert.equal(BigInt(sig.s), BigInt(s), `${what}: s`);
  assert.equal(sig.v, v, `${what}: v`);
  assert.equal(sig.r.length, 66, `${what}: r posted as 32 bytes`);
}

const lim = (asset: number, isBuy: boolean, px: string, sz: string, reduceOnly: boolean, tif: A.Tif, cloid?: string): A.LimitOrder =>
  ({ asset, isBuy, px: toE8(px), sz: toE8(sz), reduceOnly, tif, cloid });

const gtc = A.order([lim(1, true, "100", "100", false, "Gtc")]);
const cloid = A.order([lim(1, true, "100", "100", false, "Gtc", "0x00000000000000000000000000000001")]);
const dummy: MsgValue = { type: "dummy", num: 100_000_000_000 };

test("production action hash (SDK test_phantom_agent_creation_matches_production)", () => {
  const action = A.order([lim(4, true, "1670.1", "0.0147", false, "Ioc")]);
  assert.equal(actionHash(action, 1_677_777_606_040), "0x0fcbeda5ae3c4950a548021552a4fea2226858c4453571bf3f24ba017eac2908");
});

test("testnet Gtc order", () => {
  expectSig(signL1(gtc, 0, key), "0x82b2ba28e76b3d761093aaded1b1cdad4960b3af30212b343fb2e6cdfa4e3d54", "0x6b53878fc99d26047f4d7e8c90eb98955a109f44209163f52d8dc4278cbbd9f5", 27, "Gtc");
});

test("testnet order with cloid", () => {
  expectSig(signL1(cloid, 0, key), "0xeba0664bed2676fc4e5a743bf89e5c7501aa6d870bdb9446e122c9466c5cd16d", "0x7f3e74825c9114bc59086f1eebea2928c190fdfbfde144827cb02b85bbe90988", 28, "cloid");
});

test("testnet dummy with and without vault", () => {
  expectSig(signL1(dummy, 0, key), "0x542af61ef1f429707e3c76c5293c80d01f74ef853e34b76efffcb57e574f9510", "0x17b8b32f086e8cdede991f1e2c529f5dd5297cbe8128500e00cbaf766204a613", 28, "dummy");
  expectSig(signL1(dummy, 0, key, "b", VAULT), "0xe281d2fb5c6e25ca01601f878e4d69c965bb598b88fac58e475dd1f5e56c362b", "0x7ddad27e9a238d045c035bc606349d075d5c5cd00a6cd1da23ab5c39d4ef0f60", 27, "dummy vault");
});

test("testnet trigger (tpsl) order pins nested key order", () => {
  const tpsl = A.order([{ asset: 1, isBuy: true, px: toE8("100"), sz: toE8("100"), reduceOnly: false, triggerPx: toE8("103"), isMarket: true, tpsl: "sl" }]);
  expectSig(signL1(tpsl, 0, key), "0x971c554d917c44e0e1b6cc45d8f9404f32172a9d3b3566262347d0302896a2e4", "0x206257b104788f80450f8e786c329daa589aa0b32ba96948201ae556d5637eac", 28, "tpsl");
});

test("mainnet column differs only by source", () => {
  expectSig(signL1(gtc, 0, key, "a"), "0xd65369825a9df5d80099e513cce430311d7d26ddf477f5b3a33d2806b100d78e", "0x2b54116ff64054968aa237c20ca9ff68000f977c93289157748a3162b6ea940e", 28, "mainnet Gtc");
  expectSig(signL1(dummy, 0, key, "a"), "0x53749d5b30552aeb2fca34b530185976545bb22d0b3ce6f62e31be961a59298", "0x755c40ba9bf05223521753995abb2f73ab3229be8ec921f350cb447e384d8ed8", 27, "mainnet dummy");
});

test("reduce-only IOC close (SDK generated)", () => {
  const action = A.order([lim(3, false, "91234", "0.00123", true, "Ioc")]);
  assert.equal(actionHash(action, 1_733_000_000_000), "0xbd0a5c7298a6321b77ecb76f3ea4567ca99504b63063baceeddd1906b9f8eca7");
  expectSig(signL1(action, 1_733_000_000_000, key), "0x58d2af243c13531c615caa22c59aa5f374a964210c7a5aa0a47d6b71e327bf50", "0x51727d452ee25bd46dd3a6653be617eda0cfd810871d45a283f00cea59864abc", 27, "IOC close");
});

test("cancel (SDK generated)", () => {
  expectSig(signL1(A.cancel([{ asset: 3, oid: 123_456_789 }]), 1_733_000_000_001, key), "0x788d04e6b1cea307e665cbccf95cfa99ebdf1fc696303d5f14509d025bc87935", "0x782db179a03139fac10d2fb0fa599016f6d466a8bd54add408ef87658a891cbd", 27, "cancel");
});

test("approveAgent named and unnamed (SDK generated)", () => {
  const agent = "0x5e9ee1089755c3435139848e47e6635505d5a13a";
  expectSig(signApproveAgent(agent, "ion", 1_700_000_000_000, key), "0xf0bf88fc2f8739d37571ccbdcd7056d69d5c7215f8bf2981cc5f42745f919f9f", "0x7b44989e2f08d0f5caefbbb30b44aef54db93229e0c79946a0db4ebd85ce80e0", 28, "named");
  expectSig(signApproveAgent(agent, "", 1_700_000_000_000, key), "0x524862e2b34223c4eb528fc24097be7cfc62eae3341856ee0eb2146948511ad6", "0x5fe72cee4d895e2632e457f9b42ee7688b3737950e188cd6a936713b992cf109", 28, "unnamed");
  assert.equal(approveAgentDigest(agent, "ion", 1), approveAgentDigest(agent.toUpperCase().replace("0X", "0x"), "ion", 1));
});

test("usdSend user-signed vector (SDK test_sign_usd_transfer_action)", () => {
  const d = userSignedDigest("HyperliquidTransaction:UsdSend(string hyperliquidChain,string destination,string amount,uint64 time)",
    ["string", "string", "string", "uint64"], ["Testnet", "0x5e9ee1089755c3435139848e47e6635505d5a13a", "1", 1_687_816_341_423n]);
  const sig = key.sign(d);
  expectSig({ r: sig.r, s: sig.s, v: sig.v }, "0x637b37dd731507cdd24f46532ca8ba6eec616952c56218baeff04144e4a77073", "0x11a6a24900e6e314136d2592e2f8d502cd89b7c15b198e1bee043c9589f9fad7", 27, "usdSend");
});

test("nonce above 2^32 is not truncated", () => {
  assert.notEqual(actionHash(gtc, 1_700_000_000_000), actionHash(gtc, 1_700_000_000_000 + 2 ** 32));
});

test("approveAgent payload carries the signed values", () => {
  const a = A.approveAgent("0xABCDEF0000000000000000000000000000000001", "ion", 42) as Record<string, MsgValue>;
  assert.equal(a.hyperliquidChain, "Testnet");
  assert.equal(a.signatureChainId, "0x66eee");
  assert.equal(a.agentAddress, "0xabcdef0000000000000000000000000000000001");
});

test("wire formatting and price grid", () => {
  assert.equal(wire(toE8("1.50")), "1.5");
  assert.equal(wire(toE8("0")), "0");
  assert.equal(wire(toE8("91234")), "91234");
  // BTC szDecimals 5: max 1 decimal by the 6 - sz rule, 5 sig figs: 91234.56 -> integer.
  assert.equal(wire(validPrice(toE8("91234.56"), 5, true)), "91234");
  assert.equal(wire(validPrice(toE8("91234.56"), 5, false)), "91235");
  assert.equal(wire(validPrice(toE8("3012.345"), 4, true)), "3012.3");
  assert.equal(wire(validPrice(toE8("0.00058512"), 0, true)), "0.000585");
  assert.equal(wire(floorSize(toE8("0.000129"), 5)), "0.00012");
  assert.equal(wire(slipped(toE8("100000"), true, 500, 5)), "105000");
  assert.equal(wire(slipped(toE8("100000"), false, 500, 5)), "95000");
});
