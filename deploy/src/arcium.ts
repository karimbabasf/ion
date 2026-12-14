// Read-only Arcium reads: program identity (deploy slot, authority, ELF hash), cluster state, node
// liveness and recent queue activity. Used by check.ts (mainnet evidence) and the cluster pick.
import * as anchor from "@anchor-lang/core";
import * as arc from "@arcium-hq/client";
import { type Connection, Keypair, PublicKey } from "@solana/web3.js";
import { programDataAddress, sha256 } from "./lib.ts";

/** Anchor account discriminator: first 8 bytes of sha256("account:<Name>"). */
const accountDisc = (name: string) => Buffer.from(sha256(Buffer.from(`account:${name}`)), "hex").subarray(0, 8);

export const ARCIUM_PROGRAM = arc.getArciumProgramId();
export const ARCIUM_STAKING_PROGRAM = arc.getArciumStakingProgramId();

export function arciumProgram(conn: Connection) {
  const provider = new anchor.AnchorProvider(conn, new anchor.Wallet(Keypair.generate()), {});
  return arc.getArciumProgram(provider);
}

/** ProgramData facts. The ELF hash ignores trailing zero padding, so two ProgramData accounts
 * deployed with different --max-len but the same ELF hash the same. */
export async function programIdentity(conn: Connection, programId: PublicKey) {
  const pd = programDataAddress(programId);
  const info = await conn.getAccountInfo(pd);
  if (!info) return { program: programId.toBase58(), programdata: pd.toBase58(), exists: false };
  const elf = info.data.subarray(45);
  let end = elf.length;
  while (end > 0 && elf[end - 1] === 0) end--;
  return {
    program: programId.toBase58(),
    programdata: pd.toBase58(),
    exists: true,
    programdata_len: info.data.length,
    deploy_slot: Number(info.data.readBigUInt64LE(4)),
    upgrade_authority: info.data[12] === 1 ? new PublicKey(info.data.subarray(13, 45)).toBase58() : null,
    elf_len_trimmed: end,
    elf_sha256_trimmed: sha256(elf.subarray(0, end)),
  };
}

const MEMPOOL_TIERS = ["TinyMempool", "SmallMempool", "MediumMempool", "LargeMempool"] as const;

async function latestActivity(conn: Connection, address: PublicKey, limit = 100) {
  const sigs = await conn.getSignaturesForAddress(address, { limit }, "confirmed");
  const now = Math.floor(Date.now() / 1000);
  const times = sigs.map((s) => s.blockTime ?? 0).filter((t) => t > 0);
  return {
    sampled: sigs.length,
    latest_age_s: times.length ? now - Math.max(...times) : null,
    in_last_hour: times.filter((t) => now - t <= 3600).length,
    in_last_day: times.filter((t) => now - t <= 86400).length,
    failed_in_sample: sigs.filter((s) => s.err).length,
  };
}

/** One cluster: config, every node (active flag, membership, last callback it signed) and queue
 * activity on its mempool. Never throws for a missing node; reports it instead. */
export async function clusterReport(conn: Connection, offset: number) {
  const program = arciumProgram(conn);
  const address = arc.getClusterAccAddress(offset);
  const c = await program.account.cluster.fetch(address);
  const nodes = [];
  for (const n of c.nodes) {
    const nodeAddr = arc.getArxNodeAccAddress(n.offset);
    try {
      const node = await program.account.arxNode.fetch(nodeAddr);
      const membership = Object.keys(node.clusterMembership)[0];
      nodes.push({
        offset: n.offset,
        address: nodeAddr.toBase58(),
        is_active: node.isActive,
        membership,
        membership_cluster: (Object.values(node.clusterMembership)[0] as Record<string, number> | undefined)?.["0"] ?? null,
        cu_capacity_claim: node.cuCapacityClaim.toString(),
        callback_authority: node.config.callbackAuthority.toBase58(),
        callbacks: await latestActivity(conn, node.config.callbackAuthority, 50),
      });
    } catch (e) {
      nodes.push({ offset: n.offset, address: nodeAddr.toBase58(), error: (e as Error).message.slice(0, 160) });
    }
  }
  const mempool = arc.getMempoolAccAddress(offset);
  const mempoolInfo = await conn.getAccountInfo(mempool);
  let tier: string | null = null;
  if (mempoolInfo) {
    for (const t of MEMPOOL_TIERS) if (mempoolInfo.data.subarray(0, 8).equals(accountDisc(t))) tier = t;
  }
  const mxes = await conn.getProgramAccounts(ARCIUM_PROGRAM, {
    commitment: "confirmed",
    dataSlice: { offset: 0, length: 0 },
    filters: [
      { memcmp: { offset: 0, bytes: anchor.utils.bytes.bs58.encode(accountDisc("MXEAccount")) } },
      { memcmp: { offset: 9, bytes: anchor.utils.bytes.bs58.encode(Buffer.from(new Uint32Array([offset]).buffer)) } },
    ],
  });
  return {
    offset,
    address: address.toBase58(),
    authority: c.authority?.toBase58() ?? null,
    cluster_size: c.clusterSize,
    activation_epoch: c.activation.activationEpoch[0].toString(),
    deactivation_epoch: c.activation.deactivationEpoch[0].toString(),
    last_updated_epoch: c.lastUpdatedEpoch[0].toString(),
    max_capacity: c.maxCapacity.toString(),
    cu_price_micro_lamports: c.cuPrice.toString(),
    bls_key_set: "set" in c.blsPublicKey,
    td_info_set: c.tdInfo !== null,
    pending_nodes: c.pendingNodes,
    nodes,
    mempool: { address: mempool.toBase58(), bytes: mempoolInfo?.data.length ?? null, tier, queue: await latestActivity(conn, mempool, 100) },
    mxe_count: mxes.length,
  };
}

/** Arcium clock: the current Arcium epoch, to judge how fresh a cluster's last update is. */
export async function arciumClock(conn: Connection) {
  const clock = await arciumProgram(conn).account.clockAccount.fetch(arc.getClockAccAddress());
  return { current_epoch: clock.currentEpoch[0].toString(), start_epoch: clock.startEpoch[0].toString() };
}
