// The test client's view of the relayer: JSON over HTTP and the SSE event stream, through
// `ssh -L 8787:127.0.0.1:8787` to the host (see client/README.md).
export const RELAYER = process.env.ION_RELAYER ?? "http://127.0.0.1:8787";

export async function call<T = any>(method: "GET" | "POST", path: string, body?: unknown, timeoutMs = 600_000): Promise<T> {
  const res = await fetch(RELAYER + path, {
    method,
    headers: body ? { "content-type": "application/json" } : undefined,
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(timeoutMs),
  });
  const data = await res.json();
  if (!res.ok) throw new Error(`${method} ${path}: ${data.error ?? res.status}`);
  return data as T;
}

export interface RelayerEvent { event: string; data: any; recvMs: number }

/** Subscribes to /events; every event is pushed to `on` with the local receive time. */
export function events(on: (e: RelayerEvent) => void): { close(): void } {
  const ctrl = new AbortController();
  void (async () => {
    while (!ctrl.signal.aborted) {
      try {
        const res = await fetch(RELAYER + "/events", { signal: ctrl.signal });
        const dec = new TextDecoder();
        let buf = "";
        for await (const chunk of res.body as unknown as AsyncIterable<Uint8Array>) {
          const recvMs = Date.now();
          buf += dec.decode(chunk, { stream: true });
          let i: number;
          while ((i = buf.indexOf("\n\n")) >= 0) {
            const frame = buf.slice(0, i);
            buf = buf.slice(i + 2);
            let event = "message", data = "";
            for (const l of frame.split("\n")) {
              if (l.startsWith("event:")) event = l.slice(6).trim();
              else if (l.startsWith("data:")) data += l.slice(5).trim();
            }
            if (data) on({ event, data: JSON.parse(data), recvMs });
          }
        }
      } catch {
        if (ctrl.signal.aborted) return;
      }
      await new Promise((r) => setTimeout(r, 1000));
    }
  })();
  return { close: () => ctrl.abort() };
}

/** Resolves with the first event matching `pred`, or rejects after `timeoutMs`. */
export function waitFor(buffer: RelayerEvent[], pred: (e: RelayerEvent) => boolean, timeoutMs: number): Promise<RelayerEvent> {
  return new Promise((resolve, reject) => {
    const t0 = Date.now();
    const tick = () => {
      const hit = buffer.find(pred);
      if (hit) return resolve(hit);
      if (Date.now() - t0 > timeoutMs) return reject(new Error("timed out waiting for relayer event"));
      setTimeout(tick, 50);
    };
    tick();
  });
}
