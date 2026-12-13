// Read-only probe of Pyth price feed accounts on Solana devnet. No dependencies.
// Usage: node poll-feeds.mjs [seconds=150] [intervalMs=1500] [rpc=https://api.devnet.solana.com]
// For each feed it derives the shard-0 price feed PDA under both Pyth Core push
// programs, checks owner and size, decodes PriceUpdateV2, then polls and reports
// distinct publish_time values plus median and max gap between them.
import { createHash } from "node:crypto";

const SECONDS = Number(process.argv[2] ?? 150);
const INTERVAL_MS = Number(process.argv[3] ?? 1500);
const RPC = process.argv[4] ?? "https://api.devnet.solana.com";

// Feed ids from https://docs.pyth.network/pro/price-feed-ids (Hermes ids).
const FEEDS = {
  "BTC/USD": "e62df6c8b4a85fe1a67db44dc12de5db330f7ac66b72dc658afedf0f4a415b43",
  "ETH/USD": "ff61491a931112ddf1bd8147cd1b641375f79f5825126d665480874634fd0ace",
  "SOL/USD": "ef0d8b6fda2ceba41da15d4095d1da392a0d2f8ed0c6c7bc0f4cfac8c280b56d",
  "HYPE/USD": "4279e31cc369bbcc2faf022b382b080e32a8e689ff20fbc530d2a603eb6cd98b",
};
// https://docs.pyth.network/pro/contract-addresses (Solana section)
const PROGRAMS = {
  core: "pythWSnswVUd12oZpeFP8e9CVaEqJg25g1Vtc2biRsT",
  compat: "pyt2F414BA6dPttK6RddPZUdHfapoBN24GL5wbrPCou",
};
const RECEIVERS = {
  rec5EKMGg6MxZYaMdyBfgwp4d5rB9T1VQH5pJv5LtFJ: "core receiver",
  rec2HHDDnjLfj4kE7VyEtFA1HPGQLK33259532cRyHp: "compat receiver",
};

// ---------- base58 ----------
const ALPHA = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";
function b58decode(s) {
  let n = 0n;
  for (const c of s) {
    const i = ALPHA.indexOf(c);
    if (i < 0) throw new Error("bad base58 " + s);
    n = n * 58n + BigInt(i);
  }
  const out = [];
  while (n > 0n) { out.unshift(Number(n & 255n)); n >>= 8n; }
  for (const c of s) { if (c === "1") out.unshift(0); else break; }
  return Buffer.from(out);
}
function b58encode(buf) {
  let n = BigInt("0x" + (Buffer.from(buf).toString("hex") || "0"));
  let s = "";
  while (n > 0n) { s = ALPHA[Number(n % 58n)] + s; n /= 58n; }
  for (const b of buf) { if (b === 0) s = "1" + s; else break; }
  return s;
}

// ---------- PDA derivation (ed25519 on-curve check in BigInt) ----------
const P = 2n ** 255n - 19n;
const D = (-121665n * modInv(121666n)) % P;
function mod(a) { const r = a % P; return r < 0n ? r + P : r; }
function modPow(b, e) { let r = 1n; b = mod(b); while (e > 0n) { if (e & 1n) r = (r * b) % P; b = (b * b) % P; e >>= 1n; } return r; }
function modInv(a) { return modPow(a, P - 2n); }
function isOnCurve(bytes) {
  const le = Buffer.from(bytes).reverse();
  const y = BigInt("0x" + le.toString("hex")) & ((1n << 255n) - 1n);
  if (y >= P) return false;
  const y2 = mod(y * y);
  const x2 = mod((y2 - 1n) * modInv(mod(D * y2 + 1n)));
  if (x2 === 0n) return true;
  return modPow(x2, (P - 1n) / 2n) === 1n; // Euler criterion: x2 is a square
}
function findPda(seeds, programId) {
  const prog = b58decode(programId);
  for (let bump = 255; bump >= 0; bump--) {
    const h = createHash("sha256");
    for (const s of seeds) h.update(s);
    h.update(Buffer.from([bump])); h.update(prog); h.update("ProgramDerivedAddress");
    const k = h.digest();
    if (!isOnCurve(k)) return b58encode(k);
  }
  throw new Error("no pda");
}
function feedAccount(feedHex, programId, shard = 0) {
  const s = Buffer.alloc(2); s.writeUInt16LE(shard);
  return findPda([s, Buffer.from(feedHex, "hex")], programId);
}

// ---------- RPC ----------
async function rpc(method, params) {
  const r = await fetch(RPC, {
    method: "POST", headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
  });
  const j = await r.json();
  if (j.error) throw new Error(JSON.stringify(j.error));
  return j.result;
}

// PriceUpdateV2 (pyth-solana-receiver-sdk): disc[8] write_authority[32]
// verification_level (borsh enum: 0 Partial{u8} | 1 Full) PriceFeedMessage posted_slot u64
function decode(data) {
  let o = 8;
  const writeAuthority = b58encode(data.subarray(o, o + 32)); o += 32;
  const vtag = data[o++];
  let verification = "Full";
  if (vtag === 0) verification = `Partial(${data[o++]} sigs)`;
  const feedId = data.subarray(o, o + 32).toString("hex"); o += 32;
  const price = data.readBigInt64LE(o); o += 8;
  const conf = data.readBigUInt64LE(o); o += 8;
  const exponent = data.readInt32LE(o); o += 4;
  const publishTime = Number(data.readBigInt64LE(o)); o += 8;
  const prevPublishTime = Number(data.readBigInt64LE(o)); o += 8;
  o += 16; // ema_price, ema_conf
  const postedSlot = data.readBigUInt64LE(o);
  return { writeAuthority, verification, feedId, price, conf, exponent, publishTime, prevPublishTime, postedSlot };
}
const human = (p, e) => (Number(p) * 10 ** e).toFixed(4);

const targets = [];
for (const [name, id] of Object.entries(FEEDS))
  for (const [kind, prog] of Object.entries(PROGRAMS))
    targets.push({ name, id, kind, prog, addr: feedAccount(id, prog) });

const log = (...a) => console.log(...a);
log(`# Pyth devnet probe ${new Date().toISOString()} rpc=${RPC}`);
log(`# self-check: SOL/USD core shard0 = ${feedAccount(FEEDS["SOL/USD"], PROGRAMS.core)} (docs mainnet list: 7UVimffxr9ow1uXYxsr4LHAcV58mLzhmwaeKvJ1pjLiE)`);

const infos = await rpc("getMultipleAccounts", [targets.map((t) => t.addr), { encoding: "base64", commitment: "confirmed" }]);
const now = Math.floor(Date.now() / 1000);
const live = [];
log("\n## Snapshot");
targets.forEach((t, i) => {
  const a = infos.value[i];
  if (!a) { log(`${t.name.padEnd(9)} ${t.kind.padEnd(6)} ${t.addr} MISSING (no account on devnet)`); return; }
  const data = Buffer.from(a.data[0], "base64");
  const d = decode(data);
  const ok = d.feedId === t.id ? "feed_id OK" : `feed_id MISMATCH ${d.feedId}`;
  log(`${t.name.padEnd(9)} ${t.kind.padEnd(6)} ${t.addr} owner=${a.owner}(${RECEIVERS[a.owner] ?? "?"}) len=${data.length} ${ok} ` +
    `price=${d.price} expo=${d.exponent} (~${human(d.price, d.exponent)}) conf=${d.conf} publish_time=${d.publishTime} ` +
    `(${new Date(d.publishTime * 1000).toISOString()}, age ${now - d.publishTime}s) verif=${d.verification} posted_slot=${d.postedSlot}`);
  live.push({ ...t, times: new Set([d.publishTime]), last: d.publishTime, slots: new Set([String(d.postedSlot)]) });
});

if (live.length && SECONDS > 0) {
  log(`\n## Polling ${live.length} accounts for ${SECONDS}s every ${INTERVAL_MS}ms`);
  const end = Date.now() + SECONDS * 1000;
  let polls = 0, errors = 0;
  while (Date.now() < end) {
    try {
      const r = await rpc("getMultipleAccounts", [live.map((t) => t.addr), { encoding: "base64", commitment: "confirmed" }]);
      polls++;
      r.value.forEach((a, i) => {
        if (!a) return;
        const d = decode(Buffer.from(a.data[0], "base64"));
        live[i].times.add(d.publishTime); live[i].last = d.publishTime; live[i].slots.add(String(d.postedSlot));
      });
    } catch (e) { errors++; }
    await new Promise((r) => setTimeout(r, INTERVAL_MS));
  }
  const endNow = Math.floor(Date.now() / 1000);
  log(`polls=${polls} rpc_errors=${errors}`);
  log("\n## Update gaps (distinct publish_time values seen during the window)");
  for (const t of live) {
    const ts = [...t.times].sort((a, b) => a - b);
    const gaps = ts.slice(1).map((v, i) => v - ts[i]).sort((a, b) => a - b);
    const med = gaps.length ? gaps[Math.floor((gaps.length - 1) / 2)] : null;
    const max = gaps.length ? gaps[gaps.length - 1] : null;
    log(`${t.name.padEnd(9)} ${t.kind.padEnd(6)} distinct=${ts.length} median_gap=${med === null ? "n/a" : med + "s"} max_gap=${max === null ? "n/a" : max + "s"} ` +
      `distinct_posted_slots=${t.slots.size} last_age_at_end=${endNow - t.last}s`);
  }
}
