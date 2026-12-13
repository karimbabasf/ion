// Hyperliquid TESTNET client: info queries, user-signed usdSend (EIP-712, as in
// spikes/g2-setup/hyperliquid/usd-send.mjs) and L1 order signing (msgpack action hash plus the
// phantom-agent EIP-712 message, per the official Python SDK; pinned by test vectors).
import { encode } from "@msgpack/msgpack";
import { AbiCoder, Wallet, concat, getBytes, keccak256, toUtf8Bytes } from "ethers";
import { HL_API } from "./config.js";

const abi = AbiCoder.defaultAbiCoder();
const h = (s: string) => keccak256(toUtf8Bytes(s));

export async function info<T = any>(body: object): Promise<T> {
  const res = await fetch(`${HL_API}/info`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  if (!res.ok) throw new Error(`info ${res.status}`);
  return res.json() as Promise<T>;
}

async function exchange(body: object): Promise<any> {
  const res = await fetch(`${HL_API}/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  const j = await res.json().catch(() => ({ status: "err", response: `http ${res.status}` }));
  if (j.status !== "ok") throw new Error(`exchange: ${JSON.stringify(j)}`);
  return j;
}

export const withdrawable = async (user: string) =>
  Number((await info({ type: "clearinghouseState", user })).withdrawable ?? 0);

// ---- user-signed actions (account key only) ------------------------------------------------
const USER_DOMAIN = keccak256(
  abi.encode(
    ["bytes32", "bytes32", "bytes32", "uint256", "address"],
    [
      h("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
      h("HyperliquidSignTransaction"),
      h("1"),
      421614, // signatureChainId 0x66eee
      "0x0000000000000000000000000000000000000000",
    ],
  ),
);
const USD_SEND_TYPE = h("HyperliquidTransaction:UsdSend(string hyperliquidChain,string destination,string amount,uint64 time)");

/** Moves USDC between perp accounts. A first transfer to a new address arrives 1 USDC short. */
export async function usdSend(from: Wallet, destination: string, amount: string) {
  const time = Date.now();
  const dest = destination.toLowerCase();
  const action = { type: "usdSend", signatureChainId: "0x66eee", hyperliquidChain: "Testnet", destination: dest, amount, time };
  const struct = keccak256(
    abi.encode(["bytes32", "bytes32", "bytes32", "bytes32", "uint64"], [USD_SEND_TYPE, h("Testnet"), h(dest), h(amount), time]),
  );
  const sig = from.signingKey.sign(keccak256(concat(["0x1901", USER_DOMAIN, struct])));
  return exchange({ action, nonce: time, signature: { r: sig.r, s: sig.s, v: sig.v } });
}

// ---- L1 actions (orders) --------------------------------------------------------------------
const L1_DOMAIN = keccak256(
  abi.encode(
    ["bytes32", "bytes32", "bytes32", "uint256", "address"],
    [
      h("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
      h("Exchange"),
      h("1"),
      1337,
      "0x0000000000000000000000000000000000000000",
    ],
  ),
);
const AGENT_TYPE = h("Agent(string source,bytes32 connectionId)");

export function actionHash(action: object, nonce: number): string {
  const n = Buffer.alloc(8);
  n.writeBigUInt64BE(BigInt(nonce));
  return keccak256(concat([encode(action), n, new Uint8Array([0])]));
}

export function signL1(action: object, nonce: number, key: Wallet, mainnet = false) {
  const struct = keccak256(abi.encode(["bytes32", "bytes32", "bytes32"], [AGENT_TYPE, h(mainnet ? "a" : "b"), actionHash(action, nonce)]));
  return key.signingKey.sign(keccak256(concat(["0x1901", L1_DOMAIN, struct])));
}

/** Python SDK float_to_wire: 8 decimals, trailing zeros stripped. */
export function floatToWire(x: number): string {
  const s = x.toFixed(8);
  if (Math.abs(Number(s) - x) >= 1e-12) throw new Error(`float_to_wire rounding: ${x}`);
  return s.includes(".") ? s.replace(/0+$/, "").replace(/\.$/, "") : s;
}

export type OrderWire = { a: number; b: boolean; p: string; s: string; r: boolean; t: { limit: { tif: "Ioc" | "Gtc" | "Alo" } } };

export const orderAction = (orders: OrderWire[]) => ({ type: "order", orders, grouping: "na" });

export async function meta(coin: string) {
  const [m, ctxs] = await info<[{ universe: { name: string; szDecimals: number }[] }, { markPx: string }[]]>({
    type: "metaAndAssetCtxs",
  });
  const asset = m.universe.findIndex((u) => u.name === coin);
  if (asset < 0) throw new Error(`no perp ${coin}`);
  return { asset, szDecimals: m.universe[asset].szDecimals, markPx: Number(ctxs[asset].markPx) };
}

/** Price with at most 5 significant figures and (6 - szDecimals) decimals, as the exchange requires. */
export function roundPx(px: number, szDecimals: number): number {
  return Number(Number(px.toPrecision(5)).toFixed(6 - szDecimals));
}

/** Market order: IOC limit 5% through the mark. Returns the exchange's response. */
export async function marketOrder(key: Wallet, coin: string, isBuy: boolean, size: number, reduceOnly: boolean) {
  const m = await meta(coin);
  const px = roundPx(m.markPx * (isBuy ? 1.05 : 0.95), m.szDecimals);
  const sz = Number(size.toFixed(m.szDecimals));
  const action = orderAction([{ a: m.asset, b: isBuy, p: floatToWire(px), s: floatToWire(sz), r: reduceOnly, t: { limit: { tif: "Ioc" } } }]);
  const nonce = Date.now();
  const sig = signL1(action, nonce, key);
  return exchange({ action, nonce, signature: { r: sig.r, s: sig.s, v: sig.v } });
}

export async function position(user: string, coin: string): Promise<number> {
  const s = await info<{ assetPositions: { position: { coin: string; szi: string } }[] }>({ type: "clearinghouseState", user });
  return Number(s.assetPositions.find((p) => p.position.coin === coin)?.position.szi ?? 0);
}

/** Ledger entries (deposits, transfers) with their hashes, for the transaction trail. */
export const ledger = (user: string, startTime = 0) => info<any[]>({ type: "userNonFundingLedgerUpdates", user, startTime });
export const fills = (user: string) => info<any[]>({ type: "userFills", user });

export { getBytes };
