// Ion G2 relayer: operator, admin and fee payer on devnet; network proxy and liveness for the
// watcher; the backstop when the watcher is down. Never receives a plaintext stop.
import { Keypair } from "@solana/web3.js";
import type { StoreSecret } from "./attest.ts";
import { Backstop } from "./backstop/index.ts";
import { Chain } from "./chain.ts";
import { API_PORT, CONTROL_PORT, STORE_FILE, loadKeypairBytes, loadSecrets } from "./config.ts";
import { Control } from "./control.ts";
import { clientCount, emit } from "./events.ts";
import { hex } from "./ion.ts";
import { errText, openStore, record } from "./log.ts";
import { listen, route } from "./server.ts";
import { Watcher } from "./watcher.ts";

const HEX = (n: number) => new RegExp(`^(0x)?[0-9a-fA-F]{${2 * n}}$`);
function need(cond: boolean, what: string): void { if (!cond) throw new Error(`bad request: ${what}`); }

const { rpcUrl, pythKey } = loadSecrets();
openStore(STORE_FILE);
const chain = new Chain(rpcUrl, Keypair.fromSecretKey(loadKeypairBytes()));
const cfg = await chain.ion.config();
const feeds = cfg.coins.slice(0, cfg.nCoins).map((c: any, index: number) => ({ index, feed: hex(c.pythFeed) }));

const backstop = new Backstop(feeds, pythKey, async (windows, reason) => {
  const fired = await chain.backstopCheck(windows, reason, watcher.firedIds, () => backstop.windows.commit(windows));
  if (fired.length) emit("backstop_fired", { ids: fired, reason });
});
const watcher = new Watcher(chain, backstop);
chain.onEvent = (e) => { if (e.name === "StopCancelled" || e.name === "StopRetired") watcher.refresh(String(e.name)); };

// Port 7000 is shared with the watcher agent's stub until its gate is done: off unless asked.
if (process.env.ION_CONTROL === "1") {
  watcher.control = new Control({
    hello: (m) => watcher.hello(m),
    heartbeat: (m) => watcher.heartbeat(m),
    fired: (m) => watcher.fired(m),
    disconnected: () => watcher.disconnected(),
  });
  await watcher.control.listen(CONTROL_PORT);
}
if (process.env.ION_BACKSTOP !== "0") backstop.start();

route("GET", "/health", async () => {
  const st = await chain.watcherState();
  return {
    ok: true, relayer: chain.payer.toBase58(), sol: (await chain.ion.connection.getBalance(chain.payer)) / 1e9,
    watcher: { chain_x25519: st.x25519, epoch: st.epoch, attested: watcher.attestedKey ?? null, connected: !!watcher.control?.connected, last_hb_age_ms: watcher.lastHbRecv ? Date.now() - watcher.lastHbRecv : null, clock_offset_ms: watcher.clockOffsetMs },
    secret: st.secret, live_stops: st.liveStops, backstop: { active: backstop.active, enabled: backstop.enabled, streams: process.env.ION_BACKSTOP !== "0" }, sse_clients: clientCount(),
  };
});

route("GET", "/watcher", async () => {
  const st = await chain.watcherState();
  return { x25519: st.x25519, epoch: st.epoch, attested: watcher.attestedKey === st.x25519, doc: watcher.lastDoc ?? null, pcr0: watcher.lastPcr0 ?? null, last_hb: watcher.lastHb ?? null, clock_offset_ms: watcher.clockOffsetMs };
});

route("POST", "/attest", async (b) => {
  need(HEX(32).test(b.nonce ?? ""), "nonce: 32 bytes hex");
  if (!watcher.control) throw new Error("control channel off");
  const r = await watcher.control.request<{ doc: string; store_secret?: StoreSecret }>("attest", { nonce: b.nonce });
  // While the enclave offers its seed, the document binds this offer in user_data (verify both).
  return { doc: r.doc, ...(r.store_secret ? { store_secret: r.store_secret } : {}) };
});

route("POST", "/trade-key", async (b) => {
  need(HEX(32).test(b.client_pub ?? "") && HEX(12).test(b.box_nonce ?? "") && /^[0-9a-fA-F]+$/.test(b.box ?? ""), "client_pub, box_nonce, box");
  if (!watcher.control) throw new Error("control channel off");
  const r = await watcher.control.request<{ address: string; doc: string }>("trade_key", { client_pub: b.client_pub, box_nonce: b.box_nonce, box: b.box });
  return { address: r.address, doc: r.doc };
});

route("POST", "/stops", async (b) => {
  need(HEX(16).test(b.id ?? "") && HEX(32).test(b.pubkey ?? "") && /^\d+$/.test(b.nonce ?? "") && Array.isArray(b.cts) && b.cts.length === 8 && b.cts.every((c: string) => HEX(32).test(c)), "id, pubkey, nonce, cts[8]");
  const t0 = Date.now();
  const add = await chain.addStop(b.id, b.pubkey, b.nonce, b.cts);
  const stored = add.events.some((e) => e.name === "StopStored");
  if (!stored) throw new Error(`add_stop callback stored nothing (${add.callback_sig})`);
  const tStored = Date.now();
  const st = await chain.watcherState();
  if (/^0+$/.test(st.x25519)) return { id: b.id, add_sig: add.callback_sig, stored_ms: tStored, sealed: false };
  const seal = await chain.sealStop(b.id);
  const sealed = seal.events.some((e) => e.name === "StopSealed");
  return { id: b.id, add_sig: add.callback_sig, seal_sig: seal.callback_sig, stored_ms: tStored, sealed_ms: Date.now(), sealed, epoch: st.epoch, total_ms: Date.now() - t0 };
});

// A stop stored by POST /stops whose seal failed is live but unarmed until the next watcher
// onboards: the phone retries the seal here.
route("POST", "/stops/:id/seal", async (_b, p) => {
  need(HEX(16).test(p.id), "id");
  const st = await chain.watcherState();
  if (/^0+$/.test(st.x25519)) throw new Error("no watcher registered");
  const seal = await chain.sealStop(p.id);
  return { id: p.id, seal_sig: seal.callback_sig, sealed: seal.events.some((e) => e.name === "StopSealed"), epoch: st.epoch, sealed_ms: Date.now() };
});

route("POST", "/stops/:id/cancel", async (b, p) => {
  need(HEX(16).test(p.id) && HEX(32).test(b.pubkey ?? "") && /^\d+$/.test(b.nonce ?? "") && HEX(32).test(b.ct ?? ""), "pubkey, nonce, ct");
  const cb = await chain.cancelStop(p.id, b.pubkey, b.nonce, b.ct);
  return { id: p.id, sig: cb.callback_sig, cancelled: cb.events.some((e) => e.name === "StopCancelled"), rejected: cb.events.some((e) => e.name === "CancelRejected") };
});

route("POST", "/stops/:id/retire", async (_b, p) => {
  need(HEX(16).test(p.id), "id");
  const r = await watcher.retire(p.id);
  return { id: p.id, sig: r.sig };
});

route("GET", "/stops", async () => chain.stops());

route("POST", "/backstop", async (b) => {
  need(typeof b.enabled === "boolean", "enabled: boolean");
  backstop.setEnabled(b.enabled);
  return { enabled: backstop.enabled, active: backstop.active };
});

await listen(API_PORT);
record("relayer_started", {
  relayer: chain.payer.toBase58(), network: process.env.ION_NETWORK ?? "devnet", api_port: API_PORT,
  control: process.env.ION_CONTROL === "1", coins: feeds.length,
  // Operator only means set_watcher and store_secret wait for the offline admin (scripts/admin.ts).
  role: (await chain.isAdmin()) ? "admin and operator" : "operator only",
});

process.on("unhandledRejection", (e) => record("unhandled", { err: errText(e) }));
