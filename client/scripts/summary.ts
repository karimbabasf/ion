// Recomputes every done-line number from the raw rows in client/results/*.jsonl (the test
// client's own records: they hold its stops' triggers and sizes, so they live with the client, not
// with relayer data). Nothing is taken from a stored summary.
//   node client/scripts/summary.ts [results-dir]
import { existsSync, readFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const dir = process.argv[2] ?? join(dirname(fileURLToPath(import.meta.url)), "..", "results");
const rows = (f: string): any[] => {
  const p = join(dir, f);
  return existsSync(p) ? readFileSync(p, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)) : [];
};

/** Nearest-rank percentile: with n = 10, p95 is the largest value. */
function pct(xs: number[], p: number): number | null {
  if (!xs.length) return null;
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.max(0, Math.ceil((p / 100) * s.length) - 1)];
}
const stats = (xs: number[]) => ({ n: xs.length, min: pct(xs, 0.0001), p50: pct(xs, 50), p95: pct(xs, 95), max: pct(xs, 100) });

const E8 = 100_000_000n;
function toE8(s: string): bigint {
  const [i, f = ""] = s.split(".");
  return BigInt(i) * E8 + BigInt((f + "00000000").slice(0, 8));
}

// 1. Hidden stop latency runs.
interface Verdict { run: number; stop_id: string; valid: boolean; reason?: string; enclave_ms?: number; enclave_ack_minus_recv_ms?: number; fill_minus_recv_ms?: number; fill_minus_mac_cross_ms?: number; recv_minus_mac_cross_ms?: number }
const verdicts: Verdict[] = [];
for (const r of rows("runs.jsonl")) {
  const trigger = BigInt(r.trigger_e8);
  const crossed = (px: string) => (r.above ? toE8(px) >= trigger : toE8(px) <= trigger);
  const v: Verdict = { run: r.run, stop_id: r.stop_id, valid: false };
  verdicts.push(v);
  if (!r.enclave) { v.reason = r.error ?? "no fire report"; continue; }
  if (!r.enclave.ok) { v.reason = `enclave order failed: ${r.enclave.err_kind}`; continue; }
  // The enclave cannot arm before the seal callback, which the relayer saw at sealed_ms. The run
  // counts only if the Mac saw a tick on the safe side after sealed_ms and before the enclave
  // received its crossing mark (enclave clock moved to host time with the heartbeat offset). The
  // Mac receives every tick later than Tokyo, so this order is conservative.
  const ticks: Array<[number, string]> = r.mac_ticks ?? [];
  const recvHost = r.enclave.recv_ms + (r.enclave_clock_offset_ms ?? 0);
  const safe = ticks.filter(([t, px]) => t >= r.t.sealed_ms && t < recvHost && !crossed(px));
  if (!safe.length) { v.reason = "no safe-side Mac tick between seal and fire: crossed when armed"; continue; }
  const lastSafe = safe[safe.length - 1][0];
  const cross = ticks.find(([t, px]) => t > lastSafe && crossed(px));
  v.valid = true;
  v.enclave_ms = r.enclave.recv_to_ack_us / 1000;
  v.enclave_ack_minus_recv_ms = r.enclave.ack_ms - r.enclave.recv_ms;
  if (r.fill) v.fill_minus_recv_ms = r.fill.time - recvHost;
  if (cross) {
    v.recv_minus_mac_cross_ms = recvHost - cross[0];
    if (r.fill) v.fill_minus_mac_cross_ms = r.fill.time - cross[0];
  }
}
const valid = verdicts.filter((v) => v.valid);
const ten = valid.slice(0, 10);
const enclaveMs = ten.map((v) => v.enclave_ms!);
const latency = {
  attempts: verdicts.length,
  valid: valid.length,
  not_counted: verdicts.filter((v) => !v.valid).map((v) => ({ run: v.run, reason: v.reason })),
  first_10_valid: ten.map((v) => v.run),
  enclave_recv_to_ack_ms: stats(enclaveMs),
  enclave_ack_minus_recv_ms: stats(ten.map((v) => v.enclave_ack_minus_recv_ms!)),
  hl_fill_minus_enclave_recv_ms: stats(ten.filter((v) => v.fill_minus_recv_ms !== undefined).map((v) => v.fill_minus_recv_ms!)),
  hl_fill_minus_mac_cross_ms: stats(ten.filter((v) => v.fill_minus_mac_cross_ms !== undefined).map((v) => v.fill_minus_mac_cross_ms!)),
  enclave_recv_minus_mac_cross_ms: stats(ten.filter((v) => v.recv_minus_mac_cross_ms !== undefined).map((v) => v.recv_minus_mac_cross_ms!)),
  within_1s: enclaveMs.filter((x) => x <= 1000).length,
};
const pass1 = ten.length === 10 && latency.within_1s === 10 && (pct(enclaveMs, 95) ?? Infinity) <= 1000;

// 2. Backstop timeline.
const bs = rows("backstop.jsonl");
const bsEnd = bs.findLast((r) => r.kind === "result");
const pass2 = !!bsEnd?.fired_by_fast_key && !!bsEnd?.fill;

// 3. Restart.
const rs = rows("restart.jsonl");
const rsEnd = rs.findLast((r) => r.kind === "result");
const pass3 = !!rsEnd && !rsEnd.error && rsEnd.live_before >= 3 && rsEnd.attestation_verified && rsEnd.resealed_to_new_epoch && rsEnd.reported_all_live && rsEnd.all_fired;

// 4. Grep proof.
const gp = rows("grep.jsonl");
const gpEnd = gp.findLast((r) => r.kind === "result");
// The positive control (stop ids, which storage and logs do hold) must hit, or the grep proves nothing.
const controlHits = gpEnd ? Object.values(gpEnd.positive_control_stop_ids as Record<string, number>).reduce((a, b) => a + b, 0) : 0;
const pass4 = !!gpEnd && gpEnd.patterns > 0 && gpEnd.hits === 0 && controlHits > 0;

console.log(JSON.stringify({
  "1_latency": { pass: pass1, ...latency, runs: verdicts },
  "2_backstop": { pass: pass2, timeline: bsEnd?.timeline ?? null },
  "3_restart": { pass: pass3, result: rsEnd ?? null },
  "4_grep": { pass: pass4, result: gpEnd ?? null },
  all_pass: pass1 && pass2 && pass3 && pass4,
}, null, 2));
