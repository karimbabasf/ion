// G2 done line, run from the Mac (the phone's stand-in) through `ssh -L 8787:127.0.0.1:8787`.
//   node client/scripts/done-line.ts setup            attest, trade key, approve fast + trade keys
//   node client/scripts/done-line.ts runs [n] [bps]   item 1: n valid hidden-stop runs (default 10, 3 bps)
//   node client/scripts/done-line.ts backstop         item 2: enclave terminated, backstop fires, fast key closes
//   node client/scripts/done-line.ts restart          item 3: >= 3 live stops through an enclave restart
//   node client/scripts/done-line.ts grep             item 4: plaintext grep over relayer storage, logs, journal
//   node client/scripts/done-line.ts cleanup          close every test position and order, retire live stops
// Raw rows go to relayer/results/*.jsonl; relayer/scripts/summary.ts recomputes every number.
import { execFileSync } from "node:child_process";
import { appendFileSync, mkdirSync, readFileSync, existsSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { streamMarks } from "../../relayer/src/hl/client.ts";
import { parseE8, slipped, wire } from "../../relayer/src/hl/wire.ts";
import { asset, cancelOrder, closeEverything, disasterStop, fastKey, fillsFor, markE8, openPosition, positionSize, vault } from "../src/hl-test.ts";
import { getOrCreateHexSecret } from "../src/keys.ts";
import { call, events, waitFor, type RelayerEvent } from "../src/relayer-api.ts";
import { COIN_INDEX, encryptStop, newCancelKey, newStopId } from "../src/stop.ts";
import { requestTradeKey, verifyWatcherDoc } from "../src/watcher-verify.ts";

const RESULTS = new URL("../../relayer/results/", import.meta.url);
mkdirSync(RESULTS, { recursive: true });
const out = (file: string, row: object) =>
  appendFileSync(new URL(file, RESULTS), JSON.stringify({ ts: Date.now(), ...row }, (_k, v) => (typeof v === "bigint" ? v.toString() : v)) + "\n");
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const HOST = process.env.ION_HOST ?? "ec2-user@35.74.239.95";
const SSH = ["-i", `${process.env.HOME}/.ssh/ion-g2-watcher`, HOST];
const ssh = (cmd: string, input?: string) => execFileSync("ssh", [...SSH, cmd], { input, stdio: ["pipe", "pipe", "pipe"] }).toString();

const COIN = "BTC";
const KEY_ID = BigInt(getOrCreateHexSecret("ion-g2-client-key-id", 8));

// Session state: relayer events and Mac-side marks, both with local receive times.
const evs: RelayerEvent[] = [];
const ticks: Array<[number, string]> = [];
let sse: { close(): void } | undefined;
let marks: { close(): void } | undefined;
function startStreams() {
  sse = events((e) => evs.push(e));
  marks = streamMarks([COIN], (t) => ticks.push([t.recvMs, t.markPx]));
}
function stopStreams() { sse?.close(); marks?.close(); }
const lastMark = () => (ticks.length ? parseE8(ticks[ticks.length - 1][1]) : undefined);

/** Verify the registered watcher with a fresh nonce: AWS chain, pinned PCRs, key = chain key. */
async function attestWatcher(): Promise<{ x25519: string; pcr0: string }> {
  const w = await call("GET", "/watcher");
  const nonce = randomBytes(32).toString("hex");
  const { doc } = await call("POST", "/attest", { nonce });
  const v = await verifyWatcherDoc(doc, nonce, w.x25519);
  return { x25519: w.x25519, pcr0: v.pcr0 };
}

async function cmdSetup() {
  const fast = fastKey();
  const v = vault();
  const w = await attestWatcher();
  const tk = await requestTradeKey(w.x25519, KEY_ID);
  // Re-approving an agent that is already approved answers "Extra agent already used".
  const approve = async (addr: string, name: string) => {
    const r = await v.approveAgent(addr, name);
    return r.status === "ok" ? "ok" : /already used/.test(String(r.response)) ? "already approved" : `err: ${String(r.response).slice(0, 80)}`;
  };
  const a1 = { status: await approve(fast.address, "ion-fast") };
  const a2 = { status: await approve(tk.address, "ion-watch") };
  out("setup.jsonl", { watcher_x25519: w.x25519, pcr0: w.pcr0, fast: fast.address, trade_key: tk.address, approve_fast: a1.status, approve_trade: a2.status });
  console.log(JSON.stringify({ watcher: w.x25519.slice(0, 16), pcr0: w.pcr0.slice(0, 16), fast: fast.address, trade_key: tk.address, approve_fast: a1.status, approve_trade: a2.status }));
}

interface Placed { id: string; trigger: bigint; size: bigint; above: boolean; isLong: boolean; submitMs: number; resp: any }

/** Encrypt and submit a hidden reduce-only stop; resolves after the relayer saw the seal. */
async function placeHidden(isLong: boolean, sz: bigint, trigger: bigint): Promise<Placed> {
  const id = newStopId();
  const above = !isLong;
  const enc = encryptStop({ keyId: KEY_ID, coin: COIN_INDEX[COIN], isBuy: !isLong, above, reduceOnly: true, trigger, size: sz, cancelKey: newCancelKey() });
  const submitMs = Date.now();
  const resp = await call("POST", "/stops", { id, ...enc });
  if (!resp.sealed) throw new Error(`stop ${id} not sealed: ${JSON.stringify(resp)}`);
  return { id, trigger, size: sz, above, isLong, submitMs, resp };
}

const crossed = (p: Placed, px: bigint) => (p.above ? px >= p.trigger : px <= p.trigger);

async function oneRun(run: number, isLong: boolean, bps: number): Promise<{ valid: boolean; reason?: string }> {
  const fast = fastKey();
  const user = vault().address;
  const pos = await openPosition(fast, COIN, isLong, 12);
  const disasterOid = await disasterStop(fast, COIN, isLong, pos.sz, 300);
  const tDisaster = Date.now();
  const mark = lastMark() ?? (await markE8(COIN));
  const d = (mark * BigInt(bps)) / 10_000n;
  const trigger = isLong ? mark - d : mark + d;
  let placed: Placed | undefined;
  const row: any = { run, coin: COIN, is_long: isLong, size_e8: pos.sz.toString(), trigger_e8: trigger.toString(), above: !isLong, bps, open_oid: pos.oid, disaster: { oid: disasterOid, placed_ms: tDisaster } };
  try {
    placed = await placeHidden(isLong, pos.sz, trigger);
    row.stop_id = placed.id;
    row.t = { submit_ms: placed.submitMs, stored_ms: placed.resp.stored_ms, sealed_ms: placed.resp.sealed_ms };
    row.sigs = { add: placed.resp.add_sig, seal: placed.resp.seal_sig };
    row.disaster.cancel = await cancelOrder(fast, COIN, disasterOid);
    row.disaster.cancelled_ms = Date.now();
    const id = placed.id;
    const fired = await waitFor(evs, (e) => e.event === "fired" && e.data.id === id, 15 * 60_000);
    row.t.fired_event_ms = fired.recvMs;
    const hb = evs.find((e) => e.event === "hb" && Array.isArray(e.data.stops) && e.data.stops.includes(id));
    if (hb) row.t.armed_hb_ms = hb.data.ts;
    row.enclave = { recv_ms: fired.data.recv_ms, sent_ms: fired.data.sent_ms, ack_ms: fired.data.ack_ms, recv_to_ack_us: fired.data.recv_to_ack_us, ok: fired.data.ok, oid: fired.data.oid, err_kind: fired.data.err_kind };
    row.enclave_clock_offset_ms = fired.data.clock_offset_ms;
    if (fired.data.ok && fired.data.oid) {
      const f = await fillsFor(user, fired.data.oid);
      row.fill = f.length ? { time: f[0].time, px: f[0].px, sz: f.reduce((a, x) => a + Number(x.sz), 0).toString(), oid: f[0].oid, hash: f[0].hash, n: f.length } : null;
    }
    const retired = await waitFor(evs, (e) => e.event === "retired" && e.data.id === id, 30_000).catch(() => undefined);
    row.sigs.retire = retired?.data.sig;
  } catch (e) {
    row.error = String((e as Error).message).slice(0, 300);
  } finally {
    await sleep(2500);
    const from = (row.t?.sealed_ms ?? Date.now()) - 15_000;
    row.mac_ticks = ticks.filter(([t]) => t >= from);
    row.position_after = (await positionSize(user, COIN)).toString();
    if (row.position_after !== "0") row.cleanup = await closeEverything(fast, user);
    out("runs.jsonl", row);
  }
  if (!row.enclave) return { valid: false, reason: row.error ?? "no fire" };
  // Same rule as relayer/scripts/summary.ts.
  const recvHost = row.enclave.recv_ms + (row.enclave_clock_offset_ms ?? 0);
  const safe = row.mac_ticks.some(([t, px]: [number, string]) => t >= row.t.sealed_ms && t < recvHost && !crossed(placed!, parseE8(px)));
  return safe ? { valid: row.enclave.ok } : { valid: false, reason: "crossed when armed" };
}

async function cmdRuns(n: number, bps: number) {
  startStreams();
  await sleep(3000);
  let valid = 0;
  for (let run = 1; valid < n && run <= n + 8; run++) {
    const r = await oneRun(run, run % 2 === 1, bps);
    if (r.valid) valid++;
    console.log(`run ${run}: ${r.valid ? "valid" : `not counted (${r.reason})`}; valid ${valid}/${n}`);
  }
  stopStreams();
}

async function cmdBackstop() {
  startStreams();
  await sleep(3000);
  const fast = fastKey();
  const user = vault().address;
  const tl: Record<string, number | string> = {};
  const isLong = true;
  const pos = await openPosition(fast, COIN, isLong, 12);
  const disasterOid = await disasterStop(fast, COIN, isLong, pos.sz, 300);
  // The backstop compares Pyth, which sits about 120 bps under the testnet mark: a sell stop a few
  // bps under Pyth is out of the watcher's reach (HL mark) and inside Pyth's normal motion.
  const pyth = await pythE8();
  const trigger = pyth - (pyth * 3n) / 10_000n;
  const placed = await placeHidden(isLong, pos.sz, trigger);
  tl.sealed_ms = placed.resp.sealed_ms;
  tl.terminate_ms = Date.now();
  ssh("sudo nitro-cli terminate-enclave --all >/dev/null 2>&1; echo ok");
  const on = await waitFor(evs, (e) => e.event === "backstop" && e.data.on === true && e.recvMs > (tl.terminate_ms as number), 60_000);
  tl.backstop_on_ms = on.data.ts;
  const fired = await waitFor(evs, (e) => e.event === "backstop_fired" && e.data.ids.includes(placed.id), 20 * 60_000);
  tl.stops_fired_relayer_ms = fired.data.ts;
  tl.stops_fired_client_ms = fired.recvMs;
  const m = await asset(COIN);
  const mark = lastMark() ?? (await markE8(COIN));
  const r = await fast.order([{ asset: m.asset, isBuy: !isLong, px: slipped(mark, !isLong, 500, m.szDecimals), sz: pos.sz, reduceOnly: true, tif: "Ioc" }]);
  tl.fast_sent_ms = r.sentMs;
  tl.fast_ack_ms = r.ackMs;
  const st = r.res?.response?.data?.statuses?.[0];
  const oid = st?.filled?.oid;
  const f = oid ? await fillsFor(user, oid) : [];
  if (f.length) tl.hl_fill_ms = f[0].time;
  const ret = await call("POST", `/stops/${placed.id}/retire`);
  tl.retired_ms = Date.now();
  await cancelOrder(fast, COIN, disasterOid).catch(() => "");
  const checks = evs.filter((e) => e.event === "chain" && e.data.name === "StopsFired").length;
  out("backstop.jsonl", {
    kind: "result", stop_id: placed.id, trigger_e8: trigger.toString(), size_e8: pos.sz.toString(), above: false,
    fired_by_fast_key: !!st?.filled, fill: f.length ? { time: f[0].time, oid: f[0].oid, hash: f[0].hash } : null, retire_sig: ret.sig,
    stops_fired_events: checks, timeline: tl,
  });
  console.log(JSON.stringify({ fired_by_fast_key: !!st?.filled, timeline: tl }));
  stopStreams();
}

async function pythE8(): Promise<bigint> {
  const key = execFileSync("security", ["find-generic-password", "-s", "ion-pyth-api-key", "-a", "ion", "-w"]).toString().trim();
  const r = await fetch("https://pyth.dourolabs.app/hermes/v2/updates/price/latest?ids[]=e62df6c8b4a85fe1a67db44dc12de5db330f7ac66b72dc658afedf0f4a415b43&parsed=true", { headers: { authorization: `Bearer ${key}` } });
  const p = (await r.json()).parsed[0].price;
  const shift = 8 + Number(p.expo);
  return shift >= 0 ? BigInt(p.price) * 10n ** BigInt(shift) : BigInt(p.price) / 10n ** BigInt(-shift);
}

async function cmdRestart(relaunch: string) {
  startStreams();
  await sleep(3000);
  const fast = fastKey();
  const user = vault().address;
  const isLong = true;
  const pos = await openPosition(fast, COIN, isLong, 14);
  const disasterOid = await disasterStop(fast, COIN, isLong, pos.sz, 300);
  const mark = lastMark() ?? (await markE8(COIN));
  // Two far stops (2% and 2.5% under) and one near (4 bps under) that should cross after the
  // restart. The backstop is paused for this item so only the new enclave can fire.
  const placed: Placed[] = [];
  for (const bps of [200, 250, 4]) placed.push(await placeHidden(isLong, pos.sz, mark - (mark * BigInt(bps)) / 10_000n));
  const near = placed[2];
  await call("POST", "/backstop", { enabled: false });
  const before = await call("GET", "/watcher");
  const tTerm = Date.now();
  ssh("sudo nitro-cli terminate-enclave --all >/dev/null 2>&1; echo ok");
  ssh(relaunch);
  const onboard = await waitFor(evs, (e) => e.event === "watcher" && e.data.onboarded === true && !e.data.adopted && e.recvMs > tTerm, 10 * 60_000);
  const after = await call("GET", "/watcher");
  const v = await attestWatcher();
  const ids = placed.map((p) => p.id);
  const live = (await call("GET", "/stops")).filter((s: any) => s.status === "live").map((s: any) => s.id);
  const hb = await waitFor(evs, (e) => e.event === "hb" && e.recvMs > onboard.recvMs && e.data.attested && ids.every((id) => (e.data.stops ?? []).includes(id) || !live.includes(id)), 120_000);
  const fired = await waitFor(evs, (e) => e.event === "fired" && e.data.id === near.id && e.recvMs > onboard.recvMs, 20 * 60_000).catch(() => undefined);
  const f = fired?.data.oid ? await fillsFor(user, fired.data.oid) : [];
  await call("POST", "/backstop", { enabled: true });
  for (const p of placed) if (p !== near) await call("POST", `/stops/${p.id}/retire`).catch(() => undefined);
  await cancelOrder(fast, COIN, disasterOid).catch(() => "");
  if ((await positionSize(user, COIN)) !== 0n) await closeEverything(fast, user);
  out("restart.jsonl", {
    kind: "result", stops: placed.map((p) => ({ id: p.id, trigger_e8: p.trigger.toString(), size_e8: p.size.toString(), above: p.above })),
    live_before: placed.length, old_key: before.x25519, new_key: after.x25519, epoch_before: before.epoch, epoch_after: after.epoch,
    attestation_verified: v.x25519 === after.x25519, pcr0: v.pcr0, onboard: onboard.data,
    hb_stops: hb.data.stops, reported_all_live: ids.filter((id) => live.includes(id)).every((id) => hb.data.stops.includes(id)),
    fired_after_restart: fired ? { id: near.id, ok: fired.data.ok, oid: fired.data.oid, recv_to_ack_us: fired.data.recv_to_ack_us, fill_time: f[0]?.time ?? null } : null,
    terminate_ms: tTerm, onboarded_ms: onboard.recvMs,
  });
  console.log(JSON.stringify({ new_key: after.x25519.slice(0, 16), epoch: after.epoch, hb_stops: hb.data.stops.length, fired_after_restart: fired?.data.ok ?? false }));
  stopStreams();
}

function cmdGrep() {
  const read = (f: string) => (existsSync(new URL(f, RESULTS)) ? readFileSync(new URL(f, RESULTS), "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)) : []);
  const stops: Array<{ id: string; trigger_e8: string; size_e8: string }> = [];
  for (const r of read("runs.jsonl")) if (r.stop_id) stops.push({ id: r.stop_id, trigger_e8: r.trigger_e8, size_e8: r.size_e8 });
  for (const r of read("backstop.jsonl")) if (r.stop_id) stops.push({ id: r.stop_id, trigger_e8: r.trigger_e8, size_e8: r.size_e8 });
  for (const r of read("restart.jsonl")) for (const s of r.stops ?? []) stops.push(s);
  const pats = new Set<string>();
  for (const s of stops) for (const v of [s.trigger_e8, s.size_e8]) { pats.add(v); pats.add(wire(BigInt(v))); }
  const patterns = [...pats].join("\n") + "\n";
  const ids = stops.map((s) => s.id).join("\n") + "\n";
  // Patterns travel on stdin and live only in a shell variable on the host: never in argv (sudo
  // logs argv to the journal) and never in a file.
  const script = (label: string) => `P=$(cat); f() { grep -rFwoh -f <(printf '%s\\n' "$P") "$@" 2>/dev/null | wc -l; }; ` +
    `echo "${label} storage $(f ~/ion-relayer --exclude-dir=node_modules)"; ` +
    `echo "${label} journal $(sudo journalctl --no-pager -o cat | grep -Fwo -f <(printf '%s\\n' "$P") | wc -l)"; ` +
    `echo "${label} varlog $(printf '%s\\n' "$P" | sudo grep -rFwoh -f /dev/stdin /var/log 2>/dev/null | wc -l)"; ` +
    `echo "${label} home $(f ~ --exclude-dir=node_modules --exclude-dir=.npm --exclude-dir=.cache)"; ` +
    `echo "${label} tmp $(f /tmp)"`;
  const res = ssh(`bash -c '${script("plain").replace(/'/g, "'\\''")}'`, patterns);
  const ctl = ssh(`bash -c '${script("control").replace(/'/g, "'\\''")}'`, ids);
  const parse = (s: string) => Object.fromEntries(s.trim().split("\n").map((l) => { const [, where, n] = l.split(" "); return [where, Number(n)]; }));
  const plain = parse(res);
  const control = parse(ctl);
  const hits = Object.values(plain).reduce((a, b) => a + b, 0);
  out("grep.jsonl", { kind: "result", stops: stops.length, patterns: pats.size, hits, per_source: plain, positive_control_stop_ids: control, command: script("plain") });
  console.log(JSON.stringify({ stops: stops.length, patterns: pats.size, hits, per_source: plain, positive_control_stop_ids: control }));
}

async function cmdCleanup() {
  const fast = fastKey();
  const user = vault().address;
  const r = await closeEverything(fast, user);
  const live = (await call("GET", "/stops")).filter((s: any) => s.status === "live" || s.status === "fired");
  const retired = [];
  for (const s of live) retired.push(await call("POST", `/stops/${s.id}/retire`).then((x) => x.sig).catch((e) => String(e.message).slice(0, 80)));
  const left = await positionSize(user, COIN);
  out("cleanup.jsonl", { ...r, retired: retired.length, btc_position_after: left.toString() });
  console.log(JSON.stringify({ ...r, retired: retired.length, btc_position_after: left.toString() }));
}

const [cmd, a1, a2] = process.argv.slice(2);
const relaunch = process.env.ION_RELAUNCH ?? "bash ~/ion-relayer/relaunch-enclave.sh";
if (cmd === "setup") await cmdSetup();
else if (cmd === "runs") await cmdRuns(Number(a1 ?? 10), Number(a2 ?? 3));
else if (cmd === "backstop") await cmdBackstop();
else if (cmd === "restart") await cmdRestart(relaunch);
else if (cmd === "grep") cmdGrep();
else if (cmd === "cleanup") await cmdCleanup();
else console.log("usage: done-line.ts setup | runs [n] [bps] | backstop | restart | grep | cleanup");
process.exit(0);
