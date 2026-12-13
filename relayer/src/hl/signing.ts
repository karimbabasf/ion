// Hyperliquid's two signing schemes (testnet only). They share an endpoint and nothing else.
//
// L1 actions (orders, cancels): msgpack the action, append the nonce and a vault marker, keccak
// it, then sign a "phantom agent" {source, connectionId} as EIP-712 under the domain "Exchange",
// chain id 1337. Agent keys (the phone's fast key, the watcher's trade key) sign these.
//
// User-signed actions (approveAgent): plain EIP-712 over the action's own fields under the domain
// "HyperliquidSignTransaction", chain id 0x66eee. Only the vault key signs these. The digests are
// built by hand because the type names contain a colon.
//
// Every rule here is pinned by the SDK vectors in test/hl-signing.test.ts (the same vectors as
// ios/IonTests/HLSignerTests.swift).
import { AbiCoder, SigningKey, concat, getBytes, keccak256, toUtf8Bytes, zeroPadValue, toBeHex } from "ethers";
import { msgpack, type MsgValue } from "./msgpack.ts";

export const TESTNET = {
  source: "b",
  hyperliquidChain: "Testnet",
  signatureChainId: 0x66eee,
  signatureChainIdHex: "0x66eee",
} as const;

export interface Signature { r: string; s: string; v: number }

const abi = AbiCoder.defaultAbiCoder();
const h = (s: string) => keccak256(toUtf8Bytes(s));
const ZERO = "0x0000000000000000000000000000000000000000";
const DOMAIN_TYPE = h("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

function domain(name: string, chainId: number): string {
  return keccak256(abi.encode(["bytes32", "bytes32", "bytes32", "uint256", "address"], [DOMAIN_TYPE, h(name), h("1"), chainId, ZERO]));
}

const EXCHANGE_DOMAIN = domain("Exchange", 1337);
const USER_DOMAIN = domain("HyperliquidSignTransaction", TESTNET.signatureChainId);
const AGENT_TYPE = h("Agent(string source,bytes32 connectionId)");
const APPROVE_AGENT_TYPE = h("HyperliquidTransaction:ApproveAgent(string hyperliquidChain,address agentAddress,string agentName,uint64 nonce)");

function u64be(n: number | bigint): Uint8Array {
  return getBytes(zeroPadValue(toBeHex(BigInt(n)), 8));
}

/** keccak(msgpack(action) || nonce u64 BE || 0x00, or 0x01 || vault address). */
export function actionHash(action: MsgValue, nonce: number | bigint, vaultAddress?: string): string {
  const parts: Uint8Array[] = [msgpack(action), u64be(nonce)];
  if (vaultAddress) parts.push(Uint8Array.of(1), getBytes(vaultAddress.toLowerCase()));
  else parts.push(Uint8Array.of(0));
  return keccak256(concat(parts));
}

export function l1Digest(action: MsgValue, nonce: number | bigint, source: string = TESTNET.source, vaultAddress?: string): string {
  const connectionId = actionHash(action, nonce, vaultAddress);
  const struct = keccak256(abi.encode(["bytes32", "bytes32", "bytes32"], [AGENT_TYPE, h(source), connectionId]));
  return keccak256(concat(["0x1901", EXCHANGE_DOMAIN, struct]));
}

function sign(key: SigningKey, digest: string): Signature {
  const sig = key.sign(digest);
  return { r: sig.r, s: sig.s, v: sig.v };
}

/** `source` is a parameter only so the tests can replay mainnet vectors; callers never pass it. */
export function signL1(action: MsgValue, nonce: number | bigint, key: SigningKey, source: string = TESTNET.source, vaultAddress?: string): Signature {
  return sign(key, l1Digest(action, nonce, source, vaultAddress));
}

export function approveAgentDigest(agentAddress: string, agentName: string, nonce: number | bigint): string {
  const struct = keccak256(abi.encode(
    ["bytes32", "bytes32", "address", "bytes32", "uint64"],
    [APPROVE_AGENT_TYPE, h(TESTNET.hyperliquidChain), agentAddress.toLowerCase(), h(agentName), BigInt(nonce)],
  ));
  return keccak256(concat(["0x1901", USER_DOMAIN, struct]));
}

export function signApproveAgent(agentAddress: string, agentName: string, nonce: number | bigint, vaultKey: SigningKey): Signature {
  return sign(vaultKey, approveAgentDigest(agentAddress, agentName, nonce));
}

/** For vectors on other user-signed types (usdSend) that share the domain. */
export function userSignedDigest(typeString: string, types: string[], values: unknown[]): string {
  const enc = types.map((t) => (t === "string" ? "bytes32" : t));
  const vals = values.map((v, i) => (types[i] === "string" ? h(v as string) : v));
  const struct = keccak256(abi.encode(["bytes32", ...enc], [h(typeString), ...vals]));
  return keccak256(concat(["0x1901", USER_DOMAIN, struct]));
}
