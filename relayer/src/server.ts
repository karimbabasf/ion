// HTTP API, bound to 127.0.0.1 only. The Mac reaches it through `ssh -L`. JSON in, JSON out;
// GET /events is the SSE stream.
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { subscribe } from "./events.ts";
import { errText, log } from "./log.ts";

export type Handler = (body: any, params: Record<string, string>) => Promise<unknown>;
interface Route { method: string; pattern: RegExp; keys: string[]; handler: Handler }

const routes: Route[] = [];

export function route(method: string, path: string, handler: Handler): void {
  const keys: string[] = [];
  const pattern = new RegExp("^" + path.replace(/:(\w+)/g, (_m, k) => { keys.push(k); return "([^/]+)"; }) + "$");
  routes.push({ method, pattern, keys, handler });
}

async function readBody(req: IncomingMessage): Promise<any> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const c of req) {
    size += (c as Buffer).length;
    if (size > 64 * 1024) throw new Error("body over 64 KiB");
    chunks.push(c as Buffer);
  }
  if (!chunks.length) return {};
  return JSON.parse(Buffer.concat(chunks).toString("utf8"));
}

function send(res: ServerResponse, status: number, data: unknown): void {
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify(data, (_k, v) => (typeof v === "bigint" ? v.toString() : v)));
}

export function listen(port: number): Promise<void> {
  const server = createServer(async (req, res) => {
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    if (req.method === "GET" && url.pathname === "/events") { subscribe(res); return; }
    for (const r of routes) {
      const m = r.method === req.method ? r.pattern.exec(url.pathname) : null;
      if (!m) continue;
      const params = Object.fromEntries(r.keys.map((k, i) => [k, decodeURIComponent(m[i + 1])]));
      const t0 = Date.now();
      try {
        const out = await r.handler(req.method === "GET" ? Object.fromEntries(url.searchParams) : await readBody(req), params);
        send(res, 200, out);
        log("api", { method: req.method, path: r.pattern.source, ms: Date.now() - t0, status: 200 });
      } catch (e) {
        send(res, 400, { error: errText(e) });
        log("api", { method: req.method, path: r.pattern.source, ms: Date.now() - t0, status: 400, err: errText(e) });
      }
      return;
    }
    send(res, 404, { error: "no route" });
  });
  server.requestTimeout = 0;
  return new Promise((resolve) => server.listen(port, "127.0.0.1", () => resolve()));
}
