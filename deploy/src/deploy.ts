// Full deploy of one profile: build, budget, buffer deploy with a hash check, MXE init, admin
// top-up, then the existing setup scripts (relayer/scripts/setup.ts, shield/relayer/scripts/setup.ts)
// with ION_NETWORK. Idempotent: a step whose result is already on chain is skipped.
//
//   node src/deploy.ts --network <devnet|staging|mainnet> [--build-only] [--skip-build] [--only ion|shield]
//
// Mainnet guard: against a non-local RPC the mainnet profile runs only when the budget passes AND
// ION_CONFIRM_MAINNET=1. A local fork (ION_RPC=http://127.0.0.1:..., ION_ALLOW_LOCAL_RPC=1) needs
// neither. Every signature the deployer and admin made is written to deploy/evidence/.
import { execFileSync, spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import * as arc from "@arcium-hq/client";
import { PublicKey, SystemProgram, Transaction, sendAndConfirmTransaction } from "@solana/web3.js";
import type { Network } from "../../config/networks.ts";
import { programIdentity } from "./arcium.ts";
import { computeBudget, printBudget, type Budget } from "./budget.ts";
import {
  agaveBin,
  arg,
  connection,
  expandHome,
  flag,
  isLocalRpc,
  loadKeypair,
  profileFromArgs,
  ROOT,
  rpcLabel,
  rpcUrl,
  sha256,
  sol,
  writeEvidence,
} from "./lib.ts";
import { buildDir, buildProgram, checkProgramKeypair, programSpecs, soPath, verifyBuild, type ProgramSpec } from "./programs.ts";

export const DEFAULT_DEPLOYER: Record<string, string> = {
  mainnet: "~/.config/solana/ion-mainnet-deployer.json",
  staging: "~/.config/solana/ion-g2.json",
  devnet: "~/.config/solana/ion-g2.json",
};

interface Ctx {
  net: Network;
  url: string;
  deployerPath: string;
  cuPrice: number;
  log: (s: string) => void;
  steps: { step: string; started: string; deployer_delta: number; admin_delta: number; detail?: unknown }[];
}

function solana(ctx: Ctx, args: string[]): string {
  const full = [...args, "--url", ctx.url, "--keypair", ctx.deployerPath, "--commitment", "confirmed"];
  const r = spawnSync(agaveBin("solana"), full, { encoding: "utf8", maxBuffer: 1 << 26 });
  if (r.status !== 0) throw new Error(`solana ${args[0]} ${args[1] ?? ""} failed: ${(r.stderr || r.stdout).replaceAll(ctx.url, rpcLabel(ctx.url)).slice(-800)}`);
  return r.stdout;
}

/** Balance deltas of the deployer and admin around one step, appended to the step log. */
async function step<T>(ctx: Ctx, name: string, fn: () => Promise<T>): Promise<T> {
  const conn = connection(ctx.url);
  const deployer = loadKeypair(ctx.deployerPath).publicKey;
  const admin = ctx.net.admin ? new PublicKey(ctx.net.admin) : null;
  const bal = async () => [await conn.getBalance(deployer, "confirmed"), admin ? await conn.getBalance(admin, "confirmed") : 0];
  const [d0, a0] = await bal();
  const started = new Date().toISOString();
  ctx.log(`== ${name}`);
  const detail = await fn();
  const [d1, a1] = await bal();
  ctx.steps.push({ step: name, started, deployer_delta: d1 - d0, admin_delta: a1 - a0, detail });
  ctx.log(`   deployer ${sol(d1 - d0)} SOL, admin ${sol(a1 - a0)} SOL`);
  return detail;
}

/** Buffer deploy: write the buffer, read it back and compare SHA-256, then deploy it with
 * --max-len = ELF length (SIMD-0433 resizes ProgramData on later upgrades). */
async function deployProgram(ctx: Ctx, spec: ProgramSpec) {
  const conn = connection(ctx.url);
  const so = soPath(ctx.net, spec);
  const elf = verifyBuild(ctx.net, spec);
  const existing = await programIdentity(conn, new PublicKey(spec.programId));
  if (existing.exists) {
    const trimmed = fs.readFileSync(so);
    let end = trimmed.length;
    while (end > 0 && trimmed[end - 1] === 0) end--;
    if (existing.elf_sha256_trimmed === sha256(trimmed.subarray(0, end))) {
      ctx.log(`   ${spec.key}: ${spec.programId} already holds this build, skipped`);
      return { skipped: true, program: spec.programId };
    }
    throw new Error(`${spec.key}: ${spec.programId} is deployed with a different build; upgrades are not part of this tool`);
  }
  const bufferKey = path.join(buildDir(ctx.net), `${spec.crate}-buffer.json`);
  if (!fs.existsSync(bufferKey)) {
    execFileSync(agaveBin("solana-keygen"), ["new", "--no-bip39-passphrase", "--silent", "--outfile", bufferKey]);
    fs.chmodSync(bufferKey, 0o600);
  }
  const buffer = loadKeypair(bufferKey).publicKey.toBase58();
  const t0 = Date.now();
  solana(ctx, ["program", "write-buffer", so, "--buffer", bufferKey, "--with-compute-unit-price", String(ctx.cuPrice), "--max-sign-attempts", "20", "--use-rpc"]);
  const writeMs = Date.now() - t0;
  const dump = path.join(buildDir(ctx.net), `${spec.crate}-buffer-dump.so`);
  solana(ctx, ["program", "dump", buffer, dump]);
  const back = fs.readFileSync(dump).subarray(0, elf.bytes);
  fs.rmSync(dump);
  if (sha256(back) !== elf.sha256) throw new Error(`${spec.key}: buffer ${buffer} hashes ${sha256(back)}, build ${elf.sha256}; not deploying`);
  ctx.log(`   ${spec.key}: buffer ${buffer} written in ${(writeMs / 1000).toFixed(1)} s, sha256 ${elf.sha256.slice(0, 16)} matches`);
  const out = solana(ctx, [
    "program", "deploy", "--buffer", buffer, "--program-id", spec.programKeypair, "--max-len", String(elf.bytes),
    "--with-compute-unit-price", String(ctx.cuPrice), "--output", "json",
  ]);
  const signature = (JSON.parse(out) as { signature?: string }).signature ?? null;
  fs.rmSync(bufferKey);
  ctx.log(`   ${spec.key}: deployed ${spec.programId} (${elf.bytes} bytes, SBPF v${elf.sbpf_version}) ${signature ?? ""}`);
  return { program: spec.programId, buffer, bytes: elf.bytes, sha256: elf.sha256, signature, write_ms: writeMs };
}

/** `arcium deploy --skip-deploy` (init_mxe_part1, part2 with the recovery stake state), then a
 * check that the MXE belongs to this program id and the profile's cluster. */
async function initMxe(ctx: Ctx, spec: ProgramSpec) {
  const conn = connection(ctx.url);
  const pid = new PublicKey(spec.programId);
  const mxe = arc.getMXEAccAddress(pid);
  if (!(await conn.getAccountInfo(mxe))) {
    const r = spawnSync(
      "arcium",
      ["deploy", "--skip-deploy", "--cluster-offset", String(ctx.net.cluster_offset), "--recovery-set-size", "4",
        "--keypair-path", ctx.deployerPath, "--program-keypair", spec.programKeypair, "--program-name", spec.crate, "--rpc-url", ctx.url],
      { cwd: spec.dir, encoding: "utf8", maxBuffer: 1 << 24 },
    );
    const text = `${r.stdout}\n${r.stderr}`.replaceAll(ctx.url, rpcLabel(ctx.url));
    if (r.status !== 0) throw new Error(`${spec.key}: arcium deploy --skip-deploy failed: ${text.slice(-1200)}`);
  } else {
    ctx.log(`   ${spec.key}: MXE ${mxe.toBase58()} exists, skipped`);
  }
  const { arciumProgram } = await import("./arcium.ts");
  const acc = await arciumProgram(conn).account.mxeAccount.fetch(mxe);
  if (!acc.mxeProgramId.equals(pid)) throw new Error(`${spec.key}: MXE ${mxe.toBase58()} is for ${acc.mxeProgramId.toBase58()}`);
  if (acc.cluster !== ctx.net.cluster_offset) throw new Error(`${spec.key}: MXE is on cluster ${acc.cluster}, profile says ${ctx.net.cluster_offset}`);
  ctx.log(`   ${spec.key}: MXE ${mxe.toBase58()} on cluster ${acc.cluster}, authority ${acc.authority?.toBase58()}`);
  return { mxe: mxe.toBase58(), cluster: acc.cluster, authority: acc.authority?.toBase58() ?? null };
}

async function topUpAdmin(ctx: Ctx, budget: Budget) {
  const lamports = budget.totals.admin_topup;
  if (!ctx.net.admin || lamports <= 0) return { lamports: 0 };
  const conn = connection(ctx.url);
  const deployer = loadKeypair(ctx.deployerPath);
  const tx = new Transaction().add(SystemProgram.transfer({ fromPubkey: deployer.publicKey, toPubkey: new PublicKey(ctx.net.admin), lamports }));
  const signature = await sendAndConfirmTransaction(conn, tx, [deployer], { commitment: "confirmed" });
  ctx.log(`   sent ${sol(lamports)} SOL to admin ${ctx.net.admin}: ${signature}`);
  return { lamports, signature };
}

/** Runs a repo setup script unchanged with the profile, RPC and payer in its environment. */
function runSetup(ctx: Ctx, cwd: string, args: string[]) {
  const env = { ...process.env, ION_NETWORK: ctx.net.name, ION_RPC: ctx.url, ION_PAYER: expandHome(ctx.deployerPath) };
  const r = spawnSync(args[0], args.slice(1), { cwd, env, encoding: "utf8", maxBuffer: 1 << 24 });
  const text = `${r.stdout}\n${r.stderr}`.replaceAll(ctx.url, rpcLabel(ctx.url));
  for (const line of text.split("\n").filter(Boolean).slice(-30)) ctx.log(`   | ${line}`);
  if (r.status !== 0) throw new Error(`${path.relative(ROOT, cwd)} setup exited ${r.status}`);
  return { cwd: path.relative(ROOT, cwd), output_tail: text.split("\n").filter(Boolean).slice(-30) };
}

/** Every transaction the deployer and admin signed since `since` (newest first from the RPC). */
async function signaturesSince(url: string, who: PublicKey, sinceMs: number) {
  const conn = connection(url);
  const out: { signature: string; slot: number; err: unknown; fee: number | null; delta: number | null }[] = [];
  let before: string | undefined;
  for (;;) {
    const page = await conn.getSignaturesForAddress(who, { before, limit: 1000 }, "confirmed");
    const fresh = page.filter((s) => (s.blockTime ?? 0) * 1000 >= sinceMs - 5_000);
    for (const s of fresh) {
      const tx = await conn.getTransaction(s.signature, { commitment: "confirmed", maxSupportedTransactionVersion: 0 });
      const keys = tx?.transaction.message.getAccountKeys({ accountKeysFromLookups: tx.meta?.loadedAddresses ?? undefined });
      const idx = keys ? Array.from({ length: keys.length }, (_, i) => keys.get(i)!).findIndex((k) => k.equals(who)) : -1;
      out.push({
        signature: s.signature,
        slot: s.slot,
        err: s.err,
        fee: tx?.meta?.fee ?? null,
        delta: tx?.meta && idx >= 0 ? tx.meta.postBalances[idx] - tx.meta.preBalances[idx] : null,
      });
    }
    if (page.length < 1000 || fresh.length < page.length) break;
    before = page.at(-1)!.signature;
  }
  return out;
}

export async function deploy(opts: { net: Network; url: string; deployerPath: string; only?: string; skipBuild?: boolean; buildOnly?: boolean; evidenceName?: string; log?: (s: string) => void }) {
  const { net, url, deployerPath } = opts;
  const log = opts.log ?? console.log;
  const specs = programSpecs(net).filter((s) => !opts.only || s.key === opts.only);
  for (const s of specs) checkProgramKeypair(s);
  if (!opts.skipBuild) for (const s of specs) {
    const f = await buildProgram(net, s, log);
    log(`   ${s.key}: ${f.bytes} bytes, SBPF v${f.sbpf_version}, sha256 ${f.sha256.slice(0, 16)}, program id embedded`);
  }
  if (opts.buildOnly) return null;
  const local = isLocalRpc(url);

  const budget = await computeBudget(net, url, deployerPath);
  printBudget(budget, log);
  if (!budget.ok) throw new Error(`budget not covered: short ${sol(budget.shortfall_lamports)} SOL; nothing was sent`);
  if (net.name === "mainnet" && !local && process.env.ION_CONFIRM_MAINNET !== "1") {
    throw new Error("mainnet: budget passes; set ION_CONFIRM_MAINNET=1 to send. Nothing was sent.");
  }

  const ctx: Ctx = { net, url, deployerPath, cuPrice: budget.cu_price_micro_lamports, log, steps: [] };
  const started = Date.now();
  const conn = connection(url);
  const deployer = loadKeypair(deployerPath).publicKey;
  const admin = net.admin ? new PublicKey(net.admin) : null;
  const start = { deployer: await conn.getBalance(deployer, "confirmed"), admin: admin ? await conn.getBalance(admin, "confirmed") : 0 };
  let failure: string | null = null;
  try {
    for (const s of specs) await step(ctx, `${s.key} program`, () => deployProgram(ctx, s));
    for (const s of specs) await step(ctx, `${s.key} MXE init`, () => initMxe(ctx, s));
    await step(ctx, "admin top-up", () => topUpAdmin(ctx, budget));
    if (specs.some((s) => s.key === "ion")) await step(ctx, "ion setup", async () => runSetup(ctx, path.join(ROOT, "relayer"), ["node", "scripts/setup.ts"]));
    if (specs.some((s) => s.key === "shield")) {
      const script = fs.readFileSync(path.join(ROOT, "shield/relayer/scripts/setup.ts"), "utf8");
      if (!script.includes("ION_NETWORK") && !script.includes("network(")) throw new Error("shield/relayer/scripts/setup.ts is not network-aware yet; stopping before it");
      await step(ctx, "shield setup", async () => runSetup(ctx, path.join(ROOT, "shield/relayer"), ["npx", "tsx", "scripts/setup.ts"]));
    }
  } catch (e) {
    failure = (e as Error).message;
    log(`FAILED: ${failure}`);
  }
  const end = { deployer: await conn.getBalance(deployer, "confirmed"), admin: admin ? await conn.getBalance(admin, "confirmed") : 0 };
  const record = {
    network: net.name,
    rpc: rpcLabel(url),
    local_fork: local,
    started: new Date(started).toISOString(),
    finished: new Date().toISOString(),
    failure,
    budget,
    steps: ctx.steps,
    balances: { start, end, deployer_delta: end.deployer - start.deployer, admin_delta: end.admin - start.admin },
    signatures: {
      deployer: await signaturesSince(url, deployer, started),
      admin: admin && !admin.equals(deployer) ? await signaturesSince(url, admin, started) : [],
    },
  };
  const file = writeEvidence(opts.evidenceName ?? `deploy-${net.name}${local ? "-fork" : ""}.json`, record);
  log(`deployer ${sol(record.balances.deployer_delta)} SOL, admin ${sol(record.balances.admin_delta)} SOL; ${record.signatures.deployer.length + record.signatures.admin.length} signatures; wrote ${file}`);
  if (failure) throw new Error(failure);
  return record;
}

if (import.meta.main) {
  const net = profileFromArgs();
  const url = flag("build-only") ? "" : rpcUrl(net);
  const deployerPath = expandHome(process.env.ION_PAYER ?? DEFAULT_DEPLOYER[net.name]);
  try {
    await deploy({ net, url, deployerPath, only: arg("only"), skipBuild: flag("skip-build"), buildOnly: flag("build-only") });
  } catch (e) {
    console.error((e as Error).message);
    process.exit(1);
  }
}
