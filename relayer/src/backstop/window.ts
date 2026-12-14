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
/** The program refuses prices older than 300 s (MAX_PRICE_AGE_S); 60 s of margin to land the post. */
export const PRICE_MAX_AGE_S = 240;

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
   * are left out (the program gives them the no-fire sentinel). Call `commit` once `post_window`
   * lands, or `restore` if the check failed before that.
   */
  take(now: number): TakenWindow[] {
    const out = [];
    const limit = Math.floor(now / 1000) - PRICE_MAX_AGE_S;
    for (const c of this.coins) {
      if (!c.high || !c.low || !c.last) continue;
      // An extreme older than the program's age rule cannot be posted (a window held through
      // failed checks): the latest update stands in for it. `last` was folded into this window, so
      // the other side still brackets it.
      const fresh = c.last.publishTime >= limit && c.last.publishTime > c.postedPublish;
      const high = c.high.publishTime >= limit ? c.high : fresh ? c.last : undefined;
      const low = c.low.publishTime >= limit ? c.low : fresh ? c.last : undefined;
      if (!high || !low) continue;
      out.push({ index: c.index, feed: c.feed, high, low });
      c.lastCheckPx = c.last.priceE8;
      c.lastCheckAt = now;
      c.high = undefined;
      c.low = undefined;
    }
    return out;
  }

  /** The program now holds these updates: later windows must be strictly newer. */
  commit(taken: TakenWindow[]): void {
    for (const t of taken) {
      const c = this.byFeed(t.feed);
      if (!c) continue;
      c.postedPublish = Math.max(c.postedPublish, t.high.publishTime, t.low.publishTime);
      // Rebuild the open window from what is still newer than the program's window.
      const keep = [c.high, c.low, c.last].filter((u): u is PythUpdate => !!u && u.publishTime > c.postedPublish);
      c.high = keep.reduce<PythUpdate | undefined>((a, u) => (!a || u.priceE8 > a.priceE8 ? u : a), undefined);
      c.low = keep.reduce<PythUpdate | undefined>((a, u) => (!a || u.priceE8 < a.priceE8 ? u : a), undefined);
    }
  }

  /**
   * A check failed before `post_window`: fold its extremes back in so a crossing inside it is not
   * lost. Updates the program already holds (committed) are skipped.
   */
  restore(taken: TakenWindow[]): void {
    for (const t of taken) {
      const c = this.byFeed(t.feed);
      if (!c) continue;
      for (const u of [t.high, t.low]) {
        if (u.publishTime <= c.postedPublish) continue;
        if (!c.high || u.priceE8 > c.high.priceE8) c.high = u;
        if (!c.low || u.priceE8 < c.low.priceE8) c.low = u;
      }
    }
  }
}

export interface TakenWindow { index: number; feed: string; high: PythUpdate; low: PythUpdate }
