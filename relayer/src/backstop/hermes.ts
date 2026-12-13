// Pyth Hermes price stream, one SSE connection per feed so each update payload proves exactly one
// feed (posting it creates exactly one PriceUpdateV2 account). Reconnects on close; Hermes ends
// streams after 24 h.
import { errText, log } from "../log.ts";

export const HERMES = "https://pyth.dourolabs.app/hermes";

export interface PythUpdate {
  feed: string;          // hex feed id, no 0x
  priceE8: bigint;       // price scaled to 1e8 (the program's unit)
  publishTime: number;   // seconds
  payload: string;       // base64 accumulator update (what the receiver program verifies)
  recvMs: number;
}

/** Pyth price (integer with a negative exponent) to the 1e8 unit, truncated. */
export function pythToE8(price: string, expo: number): bigint {
  const p = BigInt(price);
  const shift = 8 + expo;
  return shift >= 0 ? p * 10n ** BigInt(shift) : p / 10n ** BigInt(-shift);
}

export function streamFeed(feed: string, apiKey: string, onUpdate: (u: PythUpdate) => void): { close(): void } {
  let closed = false;
  let ctrl: AbortController | undefined;
  const id = feed.replace(/^0x/, "");
  const run = async () => {
    while (!closed) {
      ctrl = new AbortController();
      try {
        const url = `${HERMES}/v2/updates/price/stream?ids[]=${id}&encoding=base64&parsed=true`;
        const res = await fetch(url, { headers: { authorization: `Bearer ${apiKey}`, accept: "text/event-stream" }, signal: ctrl.signal });
        if (!res.ok || !res.body) throw new Error(`hermes HTTP ${res.status}`);
        log("hermes_open", { feed: id.slice(0, 8) });
        let buf = "";
        const dec = new TextDecoder();
        for await (const chunk of res.body as unknown as AsyncIterable<Uint8Array>) {
          const recvMs = Date.now();
          buf += dec.decode(chunk, { stream: true });
          let i: number;
          while ((i = buf.indexOf("\n\n")) >= 0) {
            const frame = buf.slice(0, i);
            buf = buf.slice(i + 2);
            const data = frame.split("\n").filter((l) => l.startsWith("data:")).map((l) => l.slice(5).trim()).join("");
            if (!data) continue;
            const msg = JSON.parse(data);
            const p = msg.parsed?.[0];
            const payload = msg.binary?.data?.[0];
            if (!p || !payload) continue;
            onUpdate({ feed: id, priceE8: pythToE8(p.price.price, p.price.expo), publishTime: p.price.publish_time, payload, recvMs });
          }
        }
      } catch (e) {
        if (!closed) log("hermes_error", { feed: id.slice(0, 8), err: errText(e) });
      }
      if (!closed) await new Promise((r) => setTimeout(r, 1000));
    }
  };
  void run();
  return { close() { closed = true; ctrl?.abort(); } };
}
