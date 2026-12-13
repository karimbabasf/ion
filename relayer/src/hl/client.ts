// Hyperliquid TESTNET client: /info, /exchange and the WebSocket. No mainnet host exists here.
import { SigningKey, computeAddress } from "ethers";
import * as A from "./actions.ts";
import type { MsgValue } from "./msgpack.ts";
import { signApproveAgent, signL1, type Signature } from "./signing.ts";

export const HL_API = "https://api.hyperliquid-testnet.xyz";
export const HL_WS = "wss://api.hyperliquid-testnet.xyz/ws";

export interface AssetMeta { name: string; asset: number; szDecimals: number; maxLeverage: number }
export interface Fill { coin: string; px: string; sz: string; side: string; time: number; oid: number; tid: number; hash: string; crossed: boolean; dir: string; closedPnl: string }

export async function info<T = any>(body: object): Promise<T> {
  const res = await fetch(`${HL_API}/info`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
  if (!res.ok) throw new Error(`info ${JSON.stringify(body)}: HTTP ${res.status}`);
  return res.json() as Promise<T>;
}

export async function meta(): Promise<Map<string, AssetMeta>> {
  const m = await info<{ universe: Array<{ name: string; szDecimals: number; maxLeverage: number }> }>({ type: "meta" });
  return new Map(m.universe.map((u, asset) => [u.name, { ...u, asset }]));
}

export const userFills = (user: string) => info<Fill[]>({ type: "userFills", user });
export const openOrders = (user: string) => info<Array<{ coin: string; oid: number; side: string; sz: string; limitPx: string }>>({ type: "frontendOpenOrders", user });
export const clearinghouse = (user: string) => info<any>({ type: "clearinghouseState", user });
export const orderStatus = (user: string, oid: number) => info<any>({ type: "orderStatus", user, oid });

export async function exchange(action: MsgValue, nonce: number, signature: Signature): Promise<any> {
  const res = await fetch(`${HL_API}/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ action, nonce, signature }, (_k, v) => (typeof v === "bigint" ? Number(v) : v)),
  });
  const text = await res.text();
  try { return JSON.parse(text); } catch { throw new Error(`exchange: HTTP ${res.status} ${text.slice(0, 200)}`); }
}

/** Nonces are ms timestamps, unique per signer: strictly increasing even within one ms. */
class NonceClock {
  #last = 0;
  next(): number { this.#last = Math.max(Date.now(), this.#last + 1); return this.#last; }
}

/** An agent key (fast key or trade key): signs L1 actions for its master account. */
export class AgentSigner {
  readonly key: SigningKey;
  readonly address: string;
  #clock = new NonceClock();
  constructor(privateKeyHex: string) { this.key = new SigningKey(privateKeyHex); this.address = computeAddress(this.key); }

  async send(action: MsgValue): Promise<{ res: any; nonce: number; sentMs: number; ackMs: number }> {
    const nonce = this.#clock.next();
    const signature = signL1(action, nonce, this.key);
    const sentMs = Date.now();
    const res = await exchange(action, nonce, signature);
    return { res, nonce, sentMs, ackMs: Date.now() };
  }

  order(orders: Array<A.LimitOrder | A.TriggerOrder>) { return this.send(A.order(orders)); }
  cancel(cancels: Array<{ asset: number; oid: number }>) { return this.send(A.cancel(cancels)); }
}

/** The vault key: user-signed actions only (agent approval). */
export class VaultSigner {
  readonly key: SigningKey;
  readonly address: string;
  #clock = new NonceClock();
  constructor(privateKeyHex: string) { this.key = new SigningKey(privateKeyHex); this.address = computeAddress(this.key); }

  async approveAgent(agentAddress: string, agentName: string): Promise<any> {
    const nonce = this.#clock.next();
    const sig = signApproveAgent(agentAddress, agentName, nonce, this.key);
    return exchange(A.approveAgent(agentAddress, agentName, nonce), nonce, sig);
  }
}

/** Order statuses from an /exchange order response, one per order. */
export function orderStatuses(res: any): Array<{ oid?: number; filled?: { totalSz: string; avgPx: string; oid: number }; resting?: { oid: number }; error?: string }> {
  if (res?.status !== "ok") throw new Error(`exchange rejected: ${JSON.stringify(res).slice(0, 300)}`);
  return (res.response?.data?.statuses ?? []).map((s: any) => ({
    ...s, oid: s.filled?.oid ?? s.resting?.oid,
  }));
}

export interface MarkTick { coin: string; markPx: string; oraclePx: string; recvMs: number }

/**
 * activeAssetCtx stream for a set of coins, with reconnect. `onTick` runs for every update with the
 * local receive time taken before any parsing beyond the frame.
 */
export function streamMarks(coins: string[], onTick: (t: MarkTick) => void, onState?: (s: string) => void): { close(): void } {
  let ws: WebSocket | undefined;
  let closed = false;
  let ping: ReturnType<typeof setInterval> | undefined;
  const open = () => {
    ws = new WebSocket(HL_WS);
    ws.onopen = () => {
      onState?.("open");
      for (const coin of coins) ws!.send(JSON.stringify({ method: "subscribe", subscription: { type: "activeAssetCtx", coin } }));
      ping = setInterval(() => ws?.readyState === 1 && ws.send(JSON.stringify({ method: "ping" })), 30_000);
    };
    ws.onmessage = (ev) => {
      const recvMs = Date.now();
      const msg = JSON.parse(String(ev.data));
      if (msg.channel !== "activeAssetCtx") return;
      const ctx = msg.data?.ctx;
      if (ctx?.markPx) onTick({ coin: msg.data.coin, markPx: ctx.markPx, oraclePx: ctx.oraclePx, recvMs });
    };
    ws.onclose = () => {
      clearInterval(ping);
      onState?.("closed");
      if (!closed) setTimeout(open, 1000);
    };
    ws.onerror = () => onState?.("error");
  };
  open();
  return { close() { closed = true; clearInterval(ping); ws?.close(); } };
}
