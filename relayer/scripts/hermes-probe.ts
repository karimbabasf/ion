// Host check: stream BTC from Hermes for a few seconds through the backstop window and report
// counts and timings only (no prices).
import { loadSecrets } from "../src/config.ts";
import { streamFeed } from "../src/backstop/hermes.ts";
import { PriceWindows } from "../src/backstop/window.ts";

const BTC = "e62df6c8b4a85fe1a67db44dc12de5db330f7ac66b72dc658afedf0f4a415b43";
const { pythKey } = loadSecrets();
const w = new PriceWindows([{ index: 0, feed: BTC }]);
let n = 0, lagSum = 0, payloadBytes = 0;
const s = streamFeed(BTC, pythKey, (u) => { n++; lagSum += u.recvMs - u.publishTime * 1000; payloadBytes = u.payload.length; w.update(u); });
await new Promise((r) => setTimeout(r, Number(process.argv[2] ?? 8) * 1000));
s.close();
const t = w.take(Date.now());
console.log(JSON.stringify({ updates: n, mean_lag_ms_vs_publish: n ? Math.round(lagSum / n) : null, payload_b64_chars: payloadBytes, window_coins: t.length, high_low_distinct: t[0] ? t[0].high !== t[0].low : null }));
process.exit(0);
