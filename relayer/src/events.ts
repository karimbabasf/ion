// Server-sent events to clients (the phone, the test client). Events carry ids, signatures and
// timings; the same rule as storage applies.
import type { ServerResponse } from "node:http";
import type { Row } from "./log.ts";

const clients = new Set<ServerResponse>();
let seq = 0;

export function subscribe(res: ServerResponse): void {
  res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
  res.write(": ion relayer\n\n");
  clients.add(res);
  const keepalive = setInterval(() => res.write(": ka\n\n"), 15_000);
  res.on("close", () => { clearInterval(keepalive); clients.delete(res); });
}

export function emit(event: string, data: Row | Record<string, unknown>): void {
  const frame = `id: ${++seq}\nevent: ${event}\ndata: ${JSON.stringify({ ts: Date.now(), ...data })}\n\n`;
  for (const c of clients) c.write(frame);
}

export const clientCount = () => clients.size;
