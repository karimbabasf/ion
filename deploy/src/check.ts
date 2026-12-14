// Read-only mainnet check. Sends nothing, signs nothing. Writes deploy/evidence/mainnet-check.json.
//
//   node src/check.ts            (profile mainnet; ION_RPC_URL overrides the Keychain URL)
//
// Covers: cluster version, rent, the SBPF and loader feature gates, that the Ion program ids are
// still free, Arcium program identity and every known cluster, priority fee levels, Pyth push
// staleness and Hermes freshness, and the Circle CCTP V2 state Shield depends on.
import { PublicKey } from "@solana/web3.js";
import { network } from "../../config/networks.ts";
import { ARCIUM_PROGRAM, ARCIUM_STAKING_PROGRAM, arciumClock, clusterReport, programIdentity } from "./arcium.ts";
import { connection, keychain, keypairPubkey, rpc, rpcLabel, rpcUrl, writeEvidence } from "./lib.ts";

export const KNOWN_MAINNET_CLUSTERS = [10000, 2026, 20000, 202601, 999, 2027000];

/** Feature gates that decide which SBPF version mainnet deploys and how ProgramData is sized. */
export const LOADER_FEATURES: Record<string, string> = {
  "SIMD-0166 enable SBPF v1": "JE86WkYvTrzW8HgNmrHY7dFYpCmSptUpKupbo2AdQ9cG",
  "SIMD-0173/0174 enable SBPF v2": "F6UVKh1ujTEFK3en2SyAL3cdVnqko1FVEXWhmdLRu6WP",
  "SIMD-0178/0189/0377 enable SBPF v3": "5cC3foj77CWun58pC51ebHFUWavHWKarWyR5UUik7dnC",
  "SIMD-0500 disable SBPF v0/v1/v2 deployment": "B8JJXCy5amZyWG9r7EnUYLwzXSXTxG7GZ1qZ1qggo83g",
  "SIMD-0433 loader-v3 ProgramData follows ELF length": "EhisBfVtGvEA8bVCVN5VMaYEaX6iTfoUrmcDi8LY7Kxy",
  "SIMD-0431 minimum ExtendProgram 10 KiB": "YbbRLkvenrocjGPGyoQE4wjnvYzTgfsk38NFmcYK7a5",
  "minimum loaded data size for ProgramData": "8whkDenELnfwYLirBc4Wb4H2Z1z5K7tiykpdxJS7cWg1",
};

const PUSH_ORACLE = new PublicKey("pythWSnswVUd12oZpeFP8e9CVaEqJg25g1Vtc2biRsT");
const MIN_FEE_MULTIPLIER = 10_000_000;

const pk = (b: Buffer, o: number) => new PublicKey(b.subarray(o, o + 32)).toBase58();
const pda = (seeds: (string | Buffer)[], program: PublicKey) =>
  PublicKey.findProgramAddressSync(seeds.map((s) => (typeof s === "string" ? Buffer.from(s) : s)), program)[0];

export async function featureStatus(conn: ReturnType<typeof connection>, features: Record<string, string>) {
  const ids = Object.values(features).map((f) => new PublicKey(f));
  const infos = await conn.getMultipleAccountsInfo(ids);
  return Object.fromEntries(
    Object.entries(features).map(([name, id], i) => {
      const d = infos[i]?.data;
      const activeSlot = d && d.length >= 9 && d[0] === 1 ? Number(d.readBigUInt64LE(1)) : null;
      return [name, { id, status: activeSlot !== null ? "active" : d ? "pending" : "inactive", since_slot: activeSlot }];
    }),
  );
}

/** Percentiles of getRecentPrioritizationFees (micro-lamports per CU) over the last 150 slots. */
export async function priorityFees(url: string, accounts: string[] = []) {
  const result = await rpc<{ prioritizationFee: number }[]>(url, "getRecentPrioritizationFees", accounts.length ? [accounts] : []);
  const rows = result.map((r) => r.prioritizationFee).sort((a, b) => a - b);
  const q = (p: number) => rows[Math.min(rows.length - 1, Math.floor(p * rows.length))] ?? 0;
  return { slots: rows.length, p50: q(0.5), p75: q(0.75), p90: q(0.9), max: rows.at(-1) ?? 0 };
}

async function pythReport(conn: ReturnType<typeof connection>, coins: { name: string; pyth_feed: string }[], hermes: string, apiKey: string) {
  const now = Math.floor(Date.now() / 1000);
  const ids = coins.map((c) => pda([Buffer.from([0, 0]), Buffer.from(c.pyth_feed, "hex")], PUSH_ORACLE));
  const infos = await conn.getMultipleAccountsInfo(ids);
  const push = coins.map((c, i) => {
    const d = infos[i]?.data;
    if (!d) return { coin: c.name, account: ids[i].toBase58(), exists: false };
    // PriceUpdateV2: disc 8, write_authority 32, verification_level (1 byte Full, 2 bytes Partial), message.
    const full = d[40] === 1;
    const m = full ? 41 : 42;
    const publish = Number(d.readBigInt64LE(m + 32 + 8 + 8 + 4));
    return { coin: c.name, account: ids[i].toBase58(), verification: full ? "full" : "partial", publish_time: publish, age_s: now - publish };
  });
  const qs = coins.map((c) => `ids[]=${c.pyth_feed}`).join("&");
  const t0 = Date.now();
  const res = await fetch(`${hermes}/v2/updates/price/latest?${qs}&parsed=true`, { headers: { Authorization: `Bearer ${apiKey}` } });
  const latency = Date.now() - t0;
  const body = res.ok ? ((await res.json()) as { parsed: { id: string; price: { publish_time: number } }[] }) : null;
  const hermesOut = coins.map((c) => {
    const p = body?.parsed.find((x) => x.id === c.pyth_feed);
    return { coin: c.name, publish_time: p?.price.publish_time ?? null, age_s: p ? now - p.price.publish_time : null };
  });
  return { push_shard0: push, hermes: { status: res.status, latency_ms: latency, feeds: hermesOut } };
}

async function cctpReport(conn: ReturnType<typeof connection>, tmmId: string, mtId: string, usdc: string, remoteDomain: number) {
  const tmm = new PublicKey(tmmId);
  const mt = new PublicKey(mtId);
  const mint = new PublicKey(usdc);
  const addr = {
    token_messenger: pda(["token_messenger"], tmm),
    remote_token_messenger: pda(["remote_token_messenger", String(remoteDomain)], tmm),
    token_minter: pda(["token_minter"], tmm),
    local_token: pda(["local_token", mint.toBuffer()], tmm),
    message_transmitter: pda(["message_transmitter"], mt),
  };
  const [tm, rtm, minter, lt, mtState] = await conn.getMultipleAccountsInfo(Object.values(addr));
  if (!tm || !rtm || !minter || !lt || !mtState) throw new Error("a CCTP state account is missing");
  const d = { tm: tm.data, rtm: rtm.data, mi: minter.data, lt: lt.data, mt: mtState.data };
  const minFee = d.tm.readUInt32LE(8 + 32 * 3 + 4 + 1 + 32 * 2);
  const attesters = d.mt.readUInt32LE(8 + 32 * 4 + 1 + 12);
  return {
    addresses: Object.fromEntries(Object.entries(addr).map(([k, v]) => [k, v.toBase58()])),
    token_messenger: {
      owner: pk(d.tm, 8 + 32),
      message_body_version: d.tm.readUInt32LE(8 + 96),
      min_fee_raw: minFee,
      min_fee_fraction: minFee / MIN_FEE_MULTIPLIER,
      min_fee_bps: (minFee / MIN_FEE_MULTIPLIER) * 10_000,
    },
    remote_token_messenger: { domain: d.rtm.readUInt32LE(8), token_messenger: "0x" + d.rtm.subarray(12 + 12, 12 + 32).toString("hex") },
    token_minter: { paused: d.mi[8 + 64] === 1 },
    local_token_usdc: {
      mint: pk(d.lt, 8 + 32),
      custody: pk(d.lt, 8),
      burn_limit_per_message_usdc: Number(d.lt.readBigUInt64LE(8 + 64)) / 1e6,
      messages_sent: Number(d.lt.readBigUInt64LE(8 + 72)),
    },
    message_transmitter: {
      paused: d.mt[8 + 128] === 1,
      local_domain: d.mt.readUInt32LE(8 + 129),
      version: d.mt.readUInt32LE(8 + 133),
      signature_threshold: d.mt.readUInt32LE(8 + 137),
      enabled_attesters: attesters,
      max_message_body_size: Number(d.mt.readBigUInt64LE(8 + 145 + 32 * attesters)),
    },
  };
}

export async function mainnetCheck() {
  const net = network("mainnet");
  const url = rpcUrl(net);
  const conn = connection(url);
  const [version, slot, epoch] = await Promise.all([conn.getVersion(), conn.getSlot("confirmed"), conn.getEpochInfo("confirmed")]);
  const [r0, r1000] = await Promise.all([conn.getMinimumBalanceForRentExemption(0), conn.getMinimumBalanceForRentExemption(1000)]);
  const deployer = keypairPubkey("~/.config/solana/ion-mainnet-deployer.json");
  const ids = {
    program: net.program_id!,
    shield_program: net.shield_program_id!,
    deployer: deployer.toBase58(),
    admin: net.admin!,
  };
  const idInfos = await conn.getMultipleAccountsInfo(Object.values(ids).map((x) => new PublicKey(x)));
  const accounts = Object.fromEntries(
    Object.entries(ids).map(([k, v], i) => [k, { address: v, exists: !!idInfos[i], lamports: idInfos[i]?.lamports ?? 0, executable: idInfos[i]?.executable ?? false }]),
  );
  const clusters = [];
  for (const off of [...new Set([net.cluster_offset, ...KNOWN_MAINNET_CLUSTERS])]) {
    try {
      clusters.push(await clusterReport(conn, off));
    } catch (e) {
      clusters.push({ offset: off, error: (e as Error).message.slice(0, 200) });
    }
  }
  const cctp = net.cctp!;
  const mempool = (clusters.find((c) => c.offset === net.cluster_offset) as { mempool?: { address: string } })?.mempool?.address;
  const out = {
    at: new Date().toISOString(),
    rpc: rpcLabel(url),
    cluster_version: version["solana-core"],
    slot,
    epoch: epoch.epoch,
    rent: { exempt_0_bytes: r0, lamports_per_byte: (r1000 - r0) / 1000 },
    loader_features: await featureStatus(conn, LOADER_FEATURES),
    ion_accounts: accounts,
    arcium: {
      program: await programIdentity(conn, ARCIUM_PROGRAM),
      staking_program: await programIdentity(conn, ARCIUM_STAKING_PROGRAM),
      clock: await arciumClock(conn),
      profile_cluster_offset: net.cluster_offset,
      clusters,
    },
    priority_fees_micro_lamports_per_cu: {
      global: await priorityFees(url),
      arcium_mempool: mempool ? await priorityFees(url, [mempool]) : null,
      cctp_message_transmitter: await priorityFees(url, [cctp.message_transmitter]),
      pyth_receiver: await priorityFees(url, [net.pyth.receiver]),
    },
    pyth: await pythReport(conn, net.coins, net.pyth.hermes, keychain(net.pyth.hermes_keychain)),
    cctp: await cctpReport(conn, cctp.token_messenger_minter, cctp.message_transmitter, cctp.usdc_mint, cctp.hyperevm_domain),
  };
  return out;
}

if (import.meta.main) {
  const out = await mainnetCheck();
  const file = writeEvidence("mainnet-check.json", out);
  const pick = out.arcium.clusters.find((c) => c.offset === out.arcium.profile_cluster_offset) as { mempool?: { queue: { latest_age_s: number | null } } };
  console.log(`mainnet ${out.cluster_version} slot ${out.slot}; rent ${out.rent.lamports_per_byte} lamports/byte`);
  for (const [k, v] of Object.entries(out.loader_features)) console.log(`  ${v.status.padEnd(8)} ${k}${v.since_slot ? ` (slot ${v.since_slot})` : ""}`);
  for (const [k, v] of Object.entries(out.ion_accounts)) console.log(`  ${k} ${v.address} ${v.exists ? `EXISTS ${v.lamports} lamports` : "free"}`);
  console.log(`  arcium cluster ${out.arcium.profile_cluster_offset}: last queue activity ${pick?.mempool?.queue.latest_age_s ?? "?"} s ago`);
  console.log(`  pyth push ages s: ${out.pyth.push_shard0.map((p) => `${p.coin} ${"age_s" in p ? p.age_s : "none"}`).join(", ")}`);
  console.log(`  hermes ages s: ${out.pyth.hermes.feeds.map((p) => `${p.coin} ${p.age_s}`).join(", ")} (${out.pyth.hermes.latency_ms} ms)`);
  console.log(`  cctp: domain ${out.cctp.remote_token_messenger.domain}, burn limit ${out.cctp.local_token_usdc.burn_limit_per_message_usdc} USDC, min fee ${out.cctp.token_messenger.min_fee_bps} bps, minter paused ${out.cctp.token_minter.paused}, transmitter paused ${out.cctp.message_transmitter.paused}, attesters ${out.cctp.message_transmitter.signature_threshold}/${out.cctp.message_transmitter.enabled_attesters}`);
  console.log(`wrote ${file}`);
}
