// Control channel with the enclave: newline-delimited JSON over TCP 127.0.0.1:7000 (the parent's
// vsock-proxy forwards the enclave's vsock connection here). One enclave connection at a time; a
// new connection replaces the old one. Nothing on this channel carries a trigger, size, coin or
// side of a live stop.
import { createServer, type Socket } from "node:net";
import { randomUUID } from "node:crypto";
import { errText, log, record } from "./log.ts";

/** store_secret.nonce is the 16 nonce bytes, little-endian, in hex (as Arcium serializes it). */
export interface Hello { type: "hello"; x25519: string; secret_state: string; store_secret?: { pubkey: string; nonce: string; cts: string[] } }
export interface Heartbeat { type: "hb"; seq: number; ts: number; x25519: string; stops: number; ids?: string[]; secret_state: string; mark_age_ms?: Record<string, number | null> }
export interface Fired { type: "fired"; id: string; recv_ms: number; sent_ms: number; ack_ms: number; recv_to_ack_us: number; ok: boolean; oid?: number; err_kind?: string }

export interface ControlHandlers {
  hello(m: Hello): void;
  heartbeat(m: Heartbeat): void;
  fired(m: Fired): void;
  disconnected(): void;
}

export class Control {
  #sock: Socket | undefined;
  #pending = new Map<string, { sock: Socket; resolve: (v: any) => void; reject: (e: Error) => void; timer: ReturnType<typeof setTimeout> }>();
  readonly #h: ControlHandlers;
  connectedAt = 0;

  constructor(handlers: ControlHandlers) { this.#h = handlers; }

  get connected(): boolean { return !!this.#sock && !this.#sock.destroyed; }

  #server: ReturnType<typeof createServer> | undefined;

  listen(port: number): Promise<void> {
    const server = createServer((sock) => this.#accept(sock));
    this.#server = server;
    return new Promise((resolve) => server.listen(port, "127.0.0.1", () => resolve()));
  }

  close(): void { this.#sock?.destroy(); this.#server?.close(); }

  #accept(sock: Socket): void {
    if (this.#sock && !this.#sock.destroyed) this.#sock.destroy();
    this.#sock = sock;
    this.connectedAt = Date.now();
    sock.setNoDelay(true);
    sock.setEncoding("utf8");
    record("control_connected", {});
    let buf = "";
    sock.on("data", (chunk: string) => {
      buf += chunk;
      if (buf.length > 1 << 20) { log("control_overflow", {}); sock.destroy(); return; }
      let i: number;
      while ((i = buf.indexOf("\n")) >= 0) {
        const line = buf.slice(0, i).trim();
        buf = buf.slice(i + 1);
        if (line) this.#onLine(line);
      }
    });
    sock.on("close", () => {
      // Requests sent on this socket can never be answered, even if a new enclave replaced it.
      for (const [rid, p] of this.#pending) if (p.sock === sock) { clearTimeout(p.timer); p.reject(new Error("enclave disconnected")); this.#pending.delete(rid); }
      if (this.#sock !== sock) return;
      this.#sock = undefined;
      record("control_disconnected", {});
      this.#h.disconnected();
    });
    sock.on("error", (e) => log("control_error", { err: errText(e) }));
  }

  #onLine(line: string): void {
    let m: any;
    try { m = JSON.parse(line); } catch { log("control_bad_json", { bytes: line.length }); return; }
    try {
      switch (m.type) {
        case "hello": return this.#h.hello(m);
        case "hb": return this.#h.heartbeat(m);
        case "fired": return this.#h.fired(m);
        case "resp": {
          const p = this.#pending.get(m.rid);
          if (!p) return;
          clearTimeout(p.timer);
          this.#pending.delete(m.rid);
          const err = m.err ?? m.error;
          if (err) p.reject(new Error(`enclave: ${String(err).slice(0, 200)}`));
          else p.resolve(m);
          return;
        }
        default: log("control_unknown", { type: String(m.type).slice(0, 32) });
      }
    } catch (e) {
      record("control_handler_error", { type: String(m.type).slice(0, 32), err: errText(e) });
    }
  }

  /** Send a request and wait for its `resp`. */
  request<T = any>(type: string, fields: Record<string, unknown> = {}, timeoutMs = 10_000): Promise<T> {
    const sock = this.#sock;
    if (!sock || sock.destroyed) return Promise.reject(new Error("no enclave connected"));
    const rid = randomUUID();
    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => { this.#pending.delete(rid); reject(new Error(`enclave ${type} timed out`)); }, timeoutMs);
      this.#pending.set(rid, { sock, resolve, reject, timer });
      sock.write(JSON.stringify({ type, rid, ...fields }) + "\n");
    });
  }
}
