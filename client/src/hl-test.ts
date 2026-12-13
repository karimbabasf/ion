// Hyperliquid TESTNET helpers for the done-line runs: tiny positions, the public disaster stop,
// fills and the final clean-up. Wallet 1 is the test user's account; the fast key trades for it.
import { AgentSigner, VaultSigner, clearinghouse, info, meta, openOrders, orderStatuses, userFills, type AssetMeta, type Fill } from "../../relayer/src/hl/client.ts";
import { E8, floorSize, parseE8, slipped, validPrice } from "../../relayer/src/hl/wire.ts";
import { FAST_KEY_SERVICE, VAULT_KEY_SERVICE, getOrCreateHexSecret, keychainOrThrow } from "./keys.ts";

export const vault = () => new VaultSigner(keychainOrThrow(VAULT_KEY_SERVICE));
export const fastKey = () => new AgentSigner(getOrCreateHexSecret(FAST_KEY_SERVICE));

let metaCache: Map<string, AssetMeta> | undefined;
export async function asset(coin: string): Promise<AssetMeta> {
  metaCache ??= await meta();
  const m = metaCache.get(coin);
  if (!m) throw new Error(`no testnet asset ${coin}`);
  return m;
}

export async function markE8(coin: string): Promise<bigint> {
  const m = await asset(coin);
  const [, ctxs] = await info<[any, any[]]>({ type: "metaAndAssetCtxs" });
  return parseE8(ctxs[m.asset].markPx);
}

/** IOC open of about `usd` notional. Returns the filled size (1e8 units) and the order id. */
export async function openPosition(fast: AgentSigner, coin: string, isLong: boolean, usd: number): Promise<{ sz: bigint; oid: number; mark: bigint }> {
  const m = await asset(coin);
  const mark = await markE8(coin);
  const sz = floorSize((BigInt(Math.round(usd * 100)) * E8 * E8) / (mark * 100n), m.szDecimals);
  const r = await fast.order([{ asset: m.asset, isBuy: isLong, px: slipped(mark, isLong, 100, m.szDecimals), sz, reduceOnly: false, tif: "Ioc" }]);
  const st = orderStatuses(r.res)[0];
  if (!st.filled) throw new Error(`open did not fill: ${JSON.stringify(st)}`);
  return { sz: parseE8(st.filled.totalSz), oid: st.filled.oid, mark };
}

/** Native reduce-only stop-market `distanceBps` beyond the mark on the losing side. */
export async function disasterStop(fast: AgentSigner, coin: string, isLong: boolean, sz: bigint, distanceBps: number): Promise<number> {
  const m = await asset(coin);
  const mark = await markE8(coin);
  const isBuy = !isLong;
  const raw = isLong ? (mark * BigInt(10_000 - distanceBps)) / 10_000n : (mark * BigInt(10_000 + distanceBps)) / 10_000n;
  const triggerPx = validPrice(raw, m.szDecimals, isBuy);
  const r = await fast.order([{ asset: m.asset, isBuy, px: slipped(triggerPx, isBuy, 1000, m.szDecimals), sz, reduceOnly: true, triggerPx, isMarket: true, tpsl: "sl" }]);
  const st = orderStatuses(r.res)[0];
  const oid = st.resting?.oid ?? st.oid;
  if (!oid) throw new Error(`disaster stop rejected: ${JSON.stringify(st)}`);
  return oid;
}

export async function cancelOrder(fast: AgentSigner, coin: string, oid: number): Promise<string> {
  const m = await asset(coin);
  const r = await fast.cancel([{ asset: m.asset, oid }]);
  return JSON.stringify(r.res?.response?.data?.statuses ?? r.res);
}

/** The fill(s) of one order id, polled until present or the timeout passes. */
export async function fillsFor(user: string, oid: number, timeoutMs = 15_000): Promise<Fill[]> {
  const until = Date.now() + timeoutMs;
  for (;;) {
    const f = (await userFills(user)).filter((x) => x.oid === oid);
    if (f.length || Date.now() > until) return f;
    await new Promise((r) => setTimeout(r, 750));
  }
}

export async function positionSize(user: string, coin: string): Promise<bigint> {
  const s = await clearinghouse(user);
  const p = (s.assetPositions ?? []).find((a: any) => a.position?.coin === coin);
  if (!p) return 0n;
  const szi: string = p.position.szi;
  return szi.startsWith("-") ? -parseE8(szi.slice(1)) : parseE8(szi);
}

/** Cancel every open order and close every position of `user` with reduce-only IOCs. */
export async function closeEverything(fast: AgentSigner, user: string): Promise<{ cancelled: number; closed: string[] }> {
  const orders = await openOrders(user);
  for (const o of orders) await cancelOrder(fast, o.coin, o.oid);
  const s = await clearinghouse(user);
  const closed: string[] = [];
  for (const ap of s.assetPositions ?? []) {
    const coin: string = ap.position.coin;
    const szi: string = ap.position.szi;
    if (/^-?0(\.0*)?$/.test(szi)) continue;
    const isLong = !szi.startsWith("-");
    const m = await asset(coin);
    const mark = await markE8(coin);
    const r = await fast.order([{ asset: m.asset, isBuy: !isLong, px: slipped(mark, !isLong, 200, m.szDecimals), sz: parseE8(szi.replace("-", "")), reduceOnly: true, tif: "Ioc" }]);
    closed.push(`${coin}:${JSON.stringify(orderStatuses(r.res)[0]).slice(0, 80)}`);
  }
  return { cancelled: orders.length, closed };
}
