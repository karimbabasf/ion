// Phase A live check on Hyperliquid TESTNET: approve the client's fast key with the vault key,
// open a tiny BTC long, place and cancel a native trigger stop, close, and read the fills.
import { AgentSigner, VaultSigner, info, meta, orderStatuses, userFills } from "../../relayer/src/hl/client.ts";
import { parseE8, slipped, floorSize, validPrice, wire, E8 } from "../../relayer/src/hl/wire.ts";
import { FAST_KEY_SERVICE, VAULT_KEY_SERVICE, getOrCreateHexSecret, keychainOrThrow } from "../src/keys.ts";

const vault = new VaultSigner(keychainOrThrow(VAULT_KEY_SERVICE));
const fast = new AgentSigner(getOrCreateHexSecret(FAST_KEY_SERVICE));
console.log("vault", vault.address, "fast", fast.address);
console.log("approveAgent", JSON.stringify(await vault.approveAgent(fast.address, "ion-fast")));

const m = (await meta()).get("BTC")!;
const [, ctxs] = await info<[any, any[]]>({ type: "metaAndAssetCtxs" });
const mark = parseE8(ctxs[m.asset].markPx);
const sz = floorSize((12n * E8 * E8) / mark, m.szDecimals);
console.log("BTC asset", m.asset, "szDecimals", m.szDecimals, "size", wire(sz), "notional ~", Number((sz * mark) / E8) / 1e8);

const open = await fast.order([{ asset: m.asset, isBuy: true, px: slipped(mark, true, 100, m.szDecimals), sz, reduceOnly: false, tif: "Ioc" }]);
console.log("open", JSON.stringify(orderStatuses(open.res)), `${open.ackMs - open.sentMs} ms`);

const trig = validPrice((mark * 90n) / 100n, m.szDecimals, false);
const stop = await fast.order([{ asset: m.asset, isBuy: false, px: slipped(trig, false, 1000, m.szDecimals), sz, reduceOnly: true, triggerPx: trig, isMarket: true, tpsl: "sl" }]);
const st = orderStatuses(stop.res);
console.log("trigger stop", JSON.stringify(st));
const oid = st[0].resting?.oid ?? st[0].oid;
if (oid) console.log("cancel", JSON.stringify((await fast.cancel([{ asset: m.asset, oid }])).res));

const close = await fast.order([{ asset: m.asset, isBuy: false, px: slipped(mark, false, 100, m.szDecimals), sz, reduceOnly: true, tif: "Ioc" }]);
console.log("close", JSON.stringify(orderStatuses(close.res)), `${close.ackMs - close.sentMs} ms`);

const fills = (await userFills(vault.address)).slice(0, 2);
console.log("fills", JSON.stringify(fills.map((f) => ({ oid: f.oid, time: f.time, side: f.side, sz: f.sz, dir: f.dir }))));
