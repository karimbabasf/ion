// Counts 0.1% price moves per day for BTC, ETH, SOL and HYPE over the last 7 days, from
// Hyperliquid mainnet 1-minute candles (public read-only API, no key).
//
//   node count-moves.mjs [days=7] [threshold=0.001]
//
// Model (Karim, 2026-12-12): the relayer runs `check` when any coin has moved at least 0.1%
// since the last check; the circuit takes each coin's high and low since that check, and all
// coins go in one computation, so every check resets every coin's reference price.
// Two counts per series:
//   anchor: walk the candles; a candle whose high or low is >= threshold away from the
//           reference counts one move and resets the reference to that candle's close.
//           Several crossings inside one minute count once, so this is a lower bound.
//   steps:  same walk, but a candle counts floor(excursion / threshold) moves (at least 1),
//           an upper-side estimate for fast minutes.
// Backstop model (plan v2): `check` runs on a 0.1% move or after 60 s, whichever comes first.
// Every check resets the 60 s timer, so at 1-minute resolution a quiet minute gets exactly one
// timer check and a busy minute gets its move checks: checks = sum over minutes of max(1, moves).
const API = "https://api.hyperliquid.xyz/info";
const COINS = ["BTC", "ETH", "SOL", "HYPE"];
const days = Number(process.argv[2] || 7);
const threshold = Number(process.argv[3] || 0.001);
const MINUTE = 60_000;

// The API answers at most 5,000 candles per request and, for a longer range, returns the latest
// 5,000. So ask for 4,000-minute windows from the start forward.
const WINDOW = 4000 * MINUTE;

async function candles(coin, start, end) {
  const out = [];
  for (let from = start; from < end; from += WINDOW) {
    const to = Math.min(from + WINDOW, end);
    const res = await fetch(API, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ type: "candleSnapshot", req: { coin, interval: "1m", startTime: from, endTime: to } }),
    });
    if (!res.ok) throw new Error(`${coin}: HTTP ${res.status}`);
    const batch = await res.json();
    for (const c of batch) if (c.t >= start && c.t < end && (!out.length || c.t > out[out.length - 1].t)) out.push(c);
  }
  return out.map((c) => ({ t: c.t, o: +c.o, h: +c.h, l: +c.l, c: +c.c }));
}

function excursion(ref, k) {
  return Math.max(k.h / ref - 1, 1 - k.l / ref);
}

function countSingle(series) {
  let ref = series[0].o;
  let anchor = 0;
  let steps = 0;
  for (const k of series) {
    const x = excursion(ref, k);
    if (x >= threshold) {
      anchor += 1;
      steps += Math.max(1, Math.floor(x / threshold));
      ref = k.c;
    }
  }
  return { anchor, steps };
}

function countCombined(byCoin) {
  // Align on minutes present for every coin.
  const maps = COINS.map((c) => new Map(byCoin[c].map((k) => [k.t, k])));
  const times = byCoin[COINS[0]].map((k) => k.t).filter((t) => maps.every((m) => m.has(t)));
  const ref = COINS.map((_, i) => maps[i].get(times[0]).o);
  let anchor = 0;
  let steps = 0;
  let backstopSteps = 0;
  for (const t of times) {
    const ks = maps.map((m) => m.get(t));
    const xs = ks.map((k, i) => excursion(ref[i], k));
    const worst = Math.max(...xs);
    if (worst >= threshold) {
      const s = Math.max(1, Math.floor(worst / threshold));
      anchor += 1;
      steps += s;
      backstopSteps += s;
      ks.forEach((k, i) => (ref[i] = k.c));
    } else {
      backstopSteps += 1; // quiet minute: the 60 s timer fires once
    }
  }
  // anchor counts at most one move per minute, so its backstop count is one check per minute.
  return { anchor, steps, minutes: times.length, backstopAnchor: times.length, backstopSteps };
}

const end = Math.floor(Date.now() / MINUTE) * MINUTE;
const start = end - days * 24 * 60 * MINUTE;
console.log(`window ${new Date(start).toISOString()} .. ${new Date(end).toISOString()} (${days} d), threshold ${threshold * 100}%`);
const byCoin = {};
for (const coin of COINS) {
  byCoin[coin] = await candles(coin, start, end);
  const s = byCoin[coin];
  const r = countSingle(s);
  const d = s.length / 1440; // per-day rates use the minutes actually returned
  console.log(
    `${coin.padEnd(5)} candles=${s.length} first=${new Date(s[0].t).toISOString()} last=${new Date(s[s.length - 1].t).toISOString()} ` +
      `anchor=${r.anchor} (${(r.anchor / d).toFixed(0)}/day) steps=${r.steps} (${(r.steps / d).toFixed(0)}/day)`,
  );
}
const comb = countCombined(byCoin);
const cd = comb.minutes / 1440;
console.log(
  `ALL4  minutes=${comb.minutes} anchor=${comb.anchor} (${(comb.anchor / cd).toFixed(0)}/day) ` +
    `steps=${comb.steps} (${(comb.steps / cd).toFixed(0)}/day)  [one computation checks all coins]`,
);
console.log(
  `ALL4  backstop (0.1% move or 60 s): anchor=${comb.backstopAnchor} (${(comb.backstopAnchor / cd).toFixed(0)}/day) ` +
    `steps=${comb.backstopSteps} (${(comb.backstopSteps / cd).toFixed(0)}/day)`,
);
