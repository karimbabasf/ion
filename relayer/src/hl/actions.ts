// Hyperliquid action builders. Key order is the documented one and is part of the hash.
import type { MsgValue } from "./msgpack.ts";
import { TESTNET } from "./signing.ts";
import { wire } from "./wire.ts";

export type Tif = "Ioc" | "Gtc" | "Alo";

export interface LimitOrder {
  asset: number; isBuy: boolean; px: bigint; sz: bigint; reduceOnly: boolean; tif: Tif; cloid?: string;
}

export interface TriggerOrder {
  asset: number; isBuy: boolean; px: bigint; sz: bigint; reduceOnly: boolean;
  triggerPx: bigint; isMarket: boolean; tpsl: "sl" | "tp"; cloid?: string;
}

function orderWire(o: LimitOrder | TriggerOrder): MsgValue {
  const t: MsgValue = "triggerPx" in o
    ? { trigger: { isMarket: o.isMarket, triggerPx: wire(o.triggerPx), tpsl: o.tpsl } }
    : { limit: { tif: o.tif } };
  const w: { [k: string]: MsgValue } = { a: o.asset, b: o.isBuy, p: wire(o.px), s: wire(o.sz), r: o.reduceOnly, t };
  // Present only when set: an unexpected key changes the hash.
  if (o.cloid) w.c = o.cloid;
  return w;
}

export function order(orders: Array<LimitOrder | TriggerOrder>): MsgValue {
  return { type: "order", orders: orders.map(orderWire), grouping: "na" };
}

export function cancel(cancels: Array<{ asset: number; oid: number }>): MsgValue {
  return { type: "cancel", cancels: cancels.map((c) => ({ a: c.asset, o: c.oid })) };
}

/** The posted half of approveAgent; its EIP-712 twin is approveAgentDigest. */
export function approveAgent(agentAddress: string, agentName: string, nonce: number): MsgValue {
  return {
    type: "approveAgent",
    hyperliquidChain: TESTNET.hyperliquidChain,
    signatureChainId: TESTNET.signatureChainIdHex,
    agentAddress: agentAddress.toLowerCase(),
    agentName,
    nonce,
  };
}
