// Per-coin price window for the backstop: the high and the low since the last check (or since the
// last healthy heartbeat, while the watcher is up), each with the Hermes payload that proves it.
// Prices stay in memory; nothing here is logged.
import type { PythUpdate } from "./hermes.ts";

export interface CoinWindow {
  index: number;            // Config.coins index
  feed: string;
  high?: PythUpdate;
  low?: PythUpdate;
  last?: PythUpdate;
  lastCheckPx?: bigint;     // price at the last check
  lastCheckAt: number;      // ms
  postedPublish: number;    // newest publish time already in a window (seconds)
}

export const MOVE_PPM = 1_000n;   // 0.1% = 1000 parts per million
export const TIMER_MS = 60_000;

export class PriceWindows {
  readonly coins: CoinWindow[];
  constructor(feeds: Array<{ index: number; feed: string }>) {
    this.coins = feeds.map((f) => ({ index: f.index, feed: f.feed.replace(/^0x/, ""), lastCheckAt: 0, postedPublish: 0 }));
  }

  byFeed(feed: string): CoinWindow | undefined { return this.coins.find((c) => c.feed === feed); }

  /** Fold one update in. Returns true when this coin moved 0.1% from its last check price. */
  update(u: PythUpdate): boolean {
    const c = this.byFeed(u.feed);
    if (!c) return false;
    if (c.last && u.publishTime < c.last.publishTime) return false;
    c.last = u;
    // post_window requires every update to be newer than the coin's last window.
    if (u.publishTime <= c.postedPublish) return false;
    if (!c.high || u.priceE8 > c.high.priceE8) c.high = u;
    if (!c.low || u.priceE8 < c.low.priceE8) c.low = u;
    if (c.lastCheckPx === undefined) return false;
    const d = u.priceE8 > c.lastCheckPx ? u.priceE8 - c.lastCheckPx : c.lastCheckPx - u.priceE8;
    return d * 1_000_000n >= c.lastCheckPx * MOVE_PPM;
  }

  /** True when a coin with a window has a last check 60 s old (or never had one). */
  timerDue(now: number): boolean {
    return this.coins.some((c) => c.high && now - c.lastCheckAt >= TIMER_MS);
  }

  /**
   * Restart every window: the watcher covered the time before now. New windows hold only updates
   * that arrive after this, so every posted update is newer than anything posted before it.
   */
  restart(): void {
    for (const c of this.coins) { c.high = undefined; c.low = undefined; }
  }

  /**
   * Take the windows for a check and start empty ones. Coins with no update since their last check
   * are left out (the program gives them the no-fire sentinel).
   */
  take(now: number): Array<{ index: number; feed: string; high: PythUpdate; low: PythUpdate }> {
    const out = [];
    for (const c of this.coins) {
      if (!c.high || !c.low || !c.last) continue;
      out.push({ index: c.index, feed: c.feed, high: c.high, low: c.low });
      c.lastCheckPx = c.last.priceE8;
      c.postedPublish = Math.max(c.high.publishTime, c.low.publishTime);
      c.lastCheckAt = now;
      c.high = undefined;
      c.low = undefined;
    }
    return out;
  }
}
