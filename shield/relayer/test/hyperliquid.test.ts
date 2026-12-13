// Pins Hyperliquid L1 signing to the official Python SDK vectors (the same ones ios/IonTests
// uses), so a msgpack key-order or float-format slip fails here, not on the exchange.
import assert from "node:assert/strict";
import test from "node:test";
import { Wallet } from "ethers";
import { actionHash, floatToWire, orderAction, roundPx, signL1 } from "../src/hyperliquid.js";

const SDK_KEY = "0x0123456789012345678901234567890123456789012345678901234567890123";
const strip = (h: string) => BigInt(h).toString(16);

test("action hash matches the SDK production vector", () => {
  const a = orderAction([{ a: 4, b: true, p: "1670.1", s: "0.0147", r: false, t: { limit: { tif: "Ioc" } } }]);
  assert.equal(actionHash(a, 1_677_777_606_040), "0x0fcbeda5ae3c4950a548021552a4fea2226858c4453571bf3f24ba017eac2908");
});

test("testnet GTC order signature matches the SDK", () => {
  const a = orderAction([{ a: 1, b: true, p: "100", s: "100", r: false, t: { limit: { tif: "Gtc" } } }]);
  const sig = signL1(a, 0, new Wallet(SDK_KEY));
  assert.equal(strip(sig.r), strip("0x82b2ba28e76b3d761093aaded1b1cdad4960b3af30212b343fb2e6cdfa4e3d54"));
  assert.equal(strip(sig.s), strip("0x6b53878fc99d26047f4d7e8c90eb98955a109f44209163f52d8dc4278cbbd9f5"));
  assert.equal(sig.v, 27);
});

test("reduce-only IOC close matches the generated vector", () => {
  const a = orderAction([{ a: 3, b: false, p: "91234", s: "0.00123", r: true, t: { limit: { tif: "Ioc" } } }]);
  assert.equal(actionHash(a, 1_733_000_000_000), "0xbd0a5c7298a6321b77ecb76f3ea4567ca99504b63063baceeddd1906b9f8eca7");
  const sig = signL1(a, 1_733_000_000_000, new Wallet(SDK_KEY));
  assert.equal(strip(sig.r), strip("0x58d2af243c13531c615caa22c59aa5f374a964210c7a5aa0a47d6b71e327bf50"));
});

test("float_to_wire and price rounding follow the exchange rules", () => {
  assert.equal(floatToWire(100), "100");
  assert.equal(floatToWire(0.0147), "0.0147");
  assert.equal(floatToWire(1670.1), "1670.1");
  assert.equal(roundPx(3456.789, 4), 3456.8);
  assert.equal(roundPx(0.123456789, 0), 0.12346);
});
