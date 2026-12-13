// Phase B check through the relayer API: add + seal a stop, cancel with a wrong key (rejected),
// cancel with the right key (closed); add + seal another and retire it. Prints ids, signatures
// and timings only.
import { call, events, type RelayerEvent } from "../src/relayer-api.ts";
import { COIN_INDEX, encryptCancel, encryptStop, newCancelKey, newStopId } from "../src/stop.ts";

const evs: RelayerEvent[] = [];
const sse = events((e) => evs.push(e));
const stop = (cancelKey: bigint) => ({ keyId: 1n, coin: COIN_INDEX.BTC, isBuy: false, above: false, reduceOnly: true, trigger: 1_000_00000000n, size: 1000n, cancelKey });

const k1 = newCancelKey();
const id1 = newStopId();
let t = Date.now();
const a = await call("POST", "/stops", { id: id1, ...encryptStop(stop(k1)) });
console.log("add+seal", id1.slice(0, 8), "sealed", a.sealed, "epoch", a.epoch, `${Date.now() - t} ms`);
t = Date.now();
const bad = await call("POST", `/stops/${id1}/cancel`, encryptCancel(k1 ^ 1n));
console.log("cancel wrong key: cancelled", bad.cancelled, "rejected", bad.rejected, `${Date.now() - t} ms`);
t = Date.now();
const good = await call("POST", `/stops/${id1}/cancel`, encryptCancel(k1));
console.log("cancel right key: cancelled", good.cancelled, "rejected", good.rejected, `${Date.now() - t} ms`);
const id2 = newStopId();
await call("POST", "/stops", { id: id2, ...encryptStop(stop(newCancelKey())) });
const r = await call("POST", `/stops/${id2}/retire`);
const stops = await call("GET", "/stops");
console.log("retire", r.sig.slice(0, 12), "id1 gone", !stops.some((s: any) => s.id === id1), "id2 gone", !stops.some((s: any) => s.id === id2));
await new Promise((res) => setTimeout(res, 2000));
console.log("sse events:", [...new Set(evs.map((e) => e.event + ":" + (e.data.name ?? "")))].join(" "));
sse.close();
process.exit(0);
