// Backstop: switches on when the watcher's heartbeat has been missing for 12 s. While on, a check
// runs on a 0.1% move per coin from its last check price, or every 60 s, over the Pyth window since
// the last check. Checks never overlap; a request during a check runs right after it.
import { emit } from "../events.ts";
import { errText, record } from "../log.ts";
import { streamFeed, type PythUpdate } from "./hermes.ts";
import { PriceWindows } from "./window.ts";

export const HEARTBEAT_MISSING_MS = 12_000;

export type Windows = ReturnType<PriceWindows["take"]>;
/** Runs one check; must call `windows.commit(w)` as soon as `post_window` lands. */
export type CheckRunner = (windows: Windows, reason: string) => Promise<void>;

export class Backstop {
  readonly windows: PriceWindows;
  #lastHb = 0;
  #active = false;
  #running = false;
  #pending: string | undefined;
  #streams: Array<{ close(): void }> = [];
  #timer: ReturnType<typeof setInterval> | undefined;

  readonly #apiKey: string;
  readonly #run: CheckRunner;
  readonly #startedAt = Date.now();

  constructor(feeds: Array<{ index: number; feed: string }>, apiKey: string, run: CheckRunner) {
    this.windows = new PriceWindows(feeds);
    this.#apiKey = apiKey;
    this.#run = run;
  }

  #enabled = true;

  get active(): boolean { return this.#active; }
  get enabled(): boolean { return this.#enabled; }

  /** Operator switch (the restart item pauses the backstop so only the new enclave fires). */
  setEnabled(on: boolean): void {
    this.#enabled = on;
    if (!on && this.#active) { this.#active = false; emit("backstop", { on: false, paused: true }); }
    record("backstop_enabled", { on });
  }
  get lastHeartbeatMs(): number { return this.#lastHb; }

  start(): void {
    for (const c of this.windows.coins) this.#streams.push(streamFeed(c.feed, this.#apiKey, (u) => this.#onPrice(u)));
    this.#timer = setInterval(() => this.#tick(), 500);
  }

  stop(): void { for (const s of this.#streams) s.close(); clearInterval(this.#timer); }

  /** A heartbeat from the attested watcher. */
  heartbeat(): void {
    this.#lastHb = Date.now();
    if (this.#active) {
      this.#active = false;
      record("backstop_off", {});
      emit("backstop", { on: false });
    }
    if (!this.#running) this.windows.restart();
  }

  #tick(): void {
    if (!this.#enabled) return;
    const now = Date.now();
    const since = Math.max(this.#lastHb, this.#startedAt);
    if (!this.#active && now - since > HEARTBEAT_MISSING_MS) {
      this.#active = true;
      record("backstop_on", { last_hb_ms: this.#lastHb, missing_ms: now - since });
      emit("backstop", { on: true, last_hb_ms: this.#lastHb });
      this.request("activated");
      return;
    }
    if (this.#active && this.windows.timerDue(now)) this.request("timer");
  }

  #onPrice(u: PythUpdate): void {
    const moved = this.windows.update(u);
    if (this.#active && moved) this.request("move");
  }

  request(reason: string): void {
    if (this.#running) { this.#pending ??= reason; return; }
    void this.#runOnce(reason);
  }

  async #runOnce(reason: string): Promise<void> {
    this.#running = true;
    let w: Windows = [];
    try {
      w = this.windows.take(Date.now());
      if (w.length) await this.#run(w, reason);
    } catch (e) {
      // No-op for coins whose window already reached the program (committed by the runner).
      this.windows.restore(w);
      record("check_error", { reason, err: errText(e) });
    } finally {
      this.#running = false;
      const next = this.#pending;
      this.#pending = undefined;
      if (next && this.#active) this.request(next);
    }
  }
}
