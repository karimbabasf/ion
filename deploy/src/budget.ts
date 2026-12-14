// SOL budget for a full deploy of one profile: every account the sequence creates, priced at the
// target cluster's live rent (getMinimumBalanceForRentExemption), plus transaction and priority
// fees and the relayer floats. Compares with the deployer's balance and exits 1 when short.
//
//   node src/budget.ts --network mainnet [--json]
//
// Program sizes come from the built .so files (deploy/build/<profile>/). Account sizes of the
// Arcium MXE, the comp defs and the setup state come from the same code deployed on devnet
// (staging BQFxp88, Arcium 0.16.0, same circuits); the fork rehearsal re-measures every step
// (deploy/evidence/fork-rehearsal.json).
import fs from "node:fs";
import { ComputeBudgetProgram, PublicKey, Transaction, TransactionInstruction } from "@solana/web3.js";
import type { Network } from "../../config/networks.ts";
import { priorityFees } from "./check.ts";
import {
  BUFFER_HEADER,
  connection,
  flag,
  keypairPubkey,
  LAMPORTS_PER_SOL,
  PROGRAM_ACCOUNT_SIZE,
  PROGRAMDATA_HEADER,
  profileFromArgs,
  rpcLabel,
  rpcUrl,
  sol,
  UPGRADEABLE_LOADER,
} from "./lib.ts";
import { programSpecs, soPath, verifyBuild } from "./programs.ts";

export type Payer = "deployer" | "admin";

export interface Line {
  step: string;
  item: string;
  payer: Payer;
  lamports: number;
  /** Paid and refunded inside the sequence (buffer rent): counts toward the peak, not the total. */
  transient?: boolean;
  basis: string;
}

const SIG_FEE = 5_000;
/** getRecentPrioritizationFees reports per-slot minimums, usually 0 on mainnet; this floor keeps
 * the ~1,500 buffer writes landing under load and costs at most 0.003 SOL (200k CU each). */
export const CU_PRICE_FLOOR_MICRO_LAMPORTS = 10_000;
const CU_LIMIT_WORST = 200_000;

/** Accounts created by `arcium deploy --skip-deploy` (init_mxe_part1, init_mxe_part2 with the
 * staking program's recovery stake state, then the keygen comp def), byte sizes read from the
 * staging MXE on devnet. The fixed part is what is not rent: the Arcium fee for the keygen and
 * key-recovery-init computations plus 3 signatures. Devnet measured 49,243,850 lamports in all. */
const MXE_INIT = {
  accounts: { recovery_cluster: 16_940, mxe: 323, address_lookup_table: 216, recovery_stake_state: 59, keygen_computation: 187, key_recovery_init_computation: 199, keygen_comp_def: 99 },
  fixed: 512_425 + 3 * SIG_FEE,
};

/** Ion setup (relayer/scripts/setup.ts): Config 426, Secret 173, Window 144 bytes paid by the
 * deployer; seven comp defs paid by the admin (bytes per account) and each extends the MXE lookup
 * table by 32 bytes. Staging measured 2,907,025 (initialize) and 6,733,625 (admin) lamports; the
 * 72,100 not explained by account bytes is carried as fixed. */
const ION_SETUP = {
  state: { config: 426, secret: 173, window: 144 },
  compDefs: { add_stop: 198, seal_to_watcher: 200, reseal_all: 239, check: 256, cancel_stop: 194, store_secret: 190, seal_secret: 190 },
  compDefFixed: 72_100,
};

/** Shield mainnet setup (shield/relayer/scripts/setup.ts on the cctp route). Inbox 48 + 512 * 56
 * bytes, vault and mirror are SPL token accounts. Comp def bytes are placeholders at the ion
 * average until g6-shield's mainnet setup lands; the fork rehearsal measures the real numbers. */
const SHIELD_SETUP = {
  pool: { inbox: 48 + 512 * 56, vault: 165, mirror: 165, pool: 300 },
  compDefs: { deposit_credit: 210, close_credit: 210, absorb: 210, fund_request: 210, withdraw: 210 },
};

/** Floats the relayer keys need after the deploy. Ion: 16 computation accounts awaiting
 * claim_computation_rent (1.7M each), Stop rent for 50 stops (1.34M each), Pyth post accounts in
 * flight, three outage days of backstop checks (G0: about 0.03 SOL a day). Shield: op and batch
 * accounts (reclaimed after close) and CCTP MessageSent event accounts held 5 days. */
export const FLOATS_SOL = { ion_relayer: 0.2, shield_relayer: 0.2 };

/** Write chunk the Agave CLI fits in one 1,232-byte packet: payer signs, Write(offset, bytes). */
export function writeChunkSize(withPriority: boolean): number {
  const payer = PublicKey.unique();
  const tx = new Transaction({ feePayer: payer, recentBlockhash: PublicKey.default.toBase58() });
  if (withPriority) {
    tx.add(ComputeBudgetProgram.setComputeUnitPrice({ microLamports: 1 }), ComputeBudgetProgram.setComputeUnitLimit({ units: 1 }));
  }
  const data = Buffer.alloc(4 + 4 + 8);
  data.writeUInt32LE(1, 0);
  tx.add(new TransactionInstruction({ programId: UPGRADEABLE_LOADER, keys: [{ pubkey: PublicKey.unique(), isSigner: false, isWritable: true }, { pubkey: payer, isSigner: true, isWritable: false }], data }));
  const size = 1 + 64 + tx.serializeMessage().length;
  return 1232 - size - 1;
}

export interface Budget {
  network: string;
  rpc: string;
  at: string;
  rent_lamports_per_byte: number;
  cu_price_micro_lamports: number;
  lines: Line[];
  totals: { deployer_spend: number; admin_spend: number; floats: number; admin_topup: number; deployer_needs: number; peak: number };
  balances: { deployer: string; deployer_lamports: number; admin: string | null; admin_lamports: number };
  ok: boolean;
  shortfall_lamports: number;
}

export async function computeBudget(net: Network, url: string, deployerPath: string): Promise<Budget> {
  const conn = connection(url);
  const rentCache = new Map<number, number>();
  const rent = async (bytes: number) => {
    if (!rentCache.has(bytes)) rentCache.set(bytes, await conn.getMinimumBalanceForRentExemption(bytes));
    return rentCache.get(bytes)!;
  };
  const perByte = (await rent(1000)) - (await rent(0));
  const sum = async (sizes: number[]) => (await Promise.all(sizes.map(rent))).reduce((a, b) => a + b, 0);

  const specs = programSpecs(net);
  const fees = await priorityFees(url, [net.cctp?.message_transmitter, ...specs.map((s) => s.programId)].filter(Boolean) as string[]);
  const cuPrice = Math.max(fees.p75, CU_PRICE_FLOOR_MICRO_LAMPORTS);
  const prio = Math.ceil((cuPrice * CU_LIMIT_WORST) / 1e6);
  const tx = (signatures: number) => signatures * SIG_FEE + prio;
  const lines: Line[] = [];
  const add = (l: Line) => lines.push(l);

  for (const spec of specs) {
    const elf = verifyBuild(net, spec);
    const chunk = writeChunkSize(true);
    const writes = Math.ceil(elf.bytes / chunk);
    const step = `${spec.key} program`;
    add({ step, item: `buffer rent (${BUFFER_HEADER} + ${elf.bytes} bytes), drained back at deploy`, payer: "deployer", lamports: await rent(BUFFER_HEADER + elf.bytes), transient: true, basis: "getMinimumBalanceForRentExemption" });
    add({ step, item: `buffer writes: ${writes} txs of ${chunk} bytes`, payer: "deployer", lamports: writes * tx(1), basis: `${SIG_FEE} + priority ${prio} each` });
    add({ step, item: `ProgramData rent (${PROGRAMDATA_HEADER} + ${elf.bytes} bytes, --max-len = ELF length)`, payer: "deployer", lamports: await rent(PROGRAMDATA_HEADER + elf.bytes), basis: "getMinimumBalanceForRentExemption" });
    add({ step, item: `program account rent (${PROGRAM_ACCOUNT_SIZE} bytes)`, payer: "deployer", lamports: await rent(PROGRAM_ACCOUNT_SIZE), basis: "getMinimumBalanceForRentExemption" });
    add({ step, item: "deploy transaction (payer + program keypair)", payer: "deployer", lamports: tx(2), basis: "2 signatures + priority" });
    add({ step: `${spec.key} MXE init`, item: `arcium deploy --skip-deploy: ${Object.keys(MXE_INIT.accounts).join(", ")}`, payer: "deployer", lamports: (await sum(Object.values(MXE_INIT.accounts))) + MXE_INIT.fixed + 3 * prio, basis: "account bytes from the staging MXE on devnet, Arcium fee and 3 signatures fixed" });
  }

  const ion = specs.find((s) => s.key === "ion");
  if (ion) {
    const s = ION_SETUP;
    add({ step: "ion setup", item: `initialize: Config ${s.state.config}, Secret ${s.state.secret}, Window ${s.state.window} bytes`, payer: "deployer", lamports: (await sum(Object.values(s.state))) + tx(1), basis: "Config::SIZE, Secret::SIZE, Window::SIZE in program/programs/ion/src/lib.rs" });
    add({ step: "ion setup", item: "set_mxe_authority to the admin", payer: "deployer", lamports: tx(1), basis: "1 signature + priority" });
    const n = Object.keys(s.compDefs).length;
    add({ step: "ion setup", item: `${n} comp def transactions (fee payer)`, payer: "deployer", lamports: n * tx(2), basis: "payer + admin signatures" });
    add({
      step: "ion setup",
      item: `${n} comp def accounts (${Object.values(s.compDefs).join(", ")} bytes) and ${n * 32} bytes of lookup table`,
      payer: "admin",
      lamports: (await sum(Object.values(s.compDefs))) + n * 32 * perByte + s.compDefFixed,
      basis: "comp def sizes from staging on devnet; init_comp_def extends the MXE lookup table by 32 bytes",
    });
  }
  const shield = specs.find((s) => s.key === "shield");
  if (shield) {
    const s = SHIELD_SETUP;
    const n = Object.keys(s.compDefs).length;
    add({ step: "shield setup", item: `${n} comp defs (${Object.values(s.compDefs).join(", ")} bytes, placeholder) and ${n * 32} bytes of lookup table`, payer: "deployer", lamports: (await sum(Object.values(s.compDefs))) + n * 32 * perByte + n * tx(1), basis: "placeholder sizes until the shield mainnet setup lands" });
    add({ step: "shield setup", item: `pool init: inbox ${s.pool.inbox}, pool ${s.pool.pool}, vault and mirror token accounts`, payer: "admin", lamports: (await sum(Object.values(s.pool))) + tx(2), basis: "INBOX_CAPACITY 512 x 56 + 48 header; SPL token account 165 bytes" });
  }

  const deployerSpend = lines.filter((l) => l.payer === "deployer" && !l.transient).reduce((a, l) => a + l.lamports, 0);
  const adminSpend = lines.filter((l) => l.payer === "admin").reduce((a, l) => a + l.lamports, 0);
  const floats = Math.round((FLOATS_SOL.ion_relayer * (ion ? 1 : 0) + FLOATS_SOL.shield_relayer * (shield ? 1 : 0)) * LAMPORTS_PER_SOL);

  const deployer = keypairPubkey(deployerPath);
  const adminKey = net.admin ? new PublicKey(net.admin) : null;
  const deployerLamports = await conn.getBalance(deployer, "confirmed");
  const adminLamports = adminKey && !adminKey.equals(deployer) ? await conn.getBalance(adminKey, "confirmed") : 0;
  const adminTopup = adminKey && !adminKey.equals(deployer) ? Math.max(0, adminSpend - adminLamports) : 0;
  if (adminTopup > 0) add({ step: "admin top-up", item: `transfer ${sol(adminTopup)} SOL deployer -> admin ${adminKey!.toBase58()}`, payer: "deployer", lamports: adminTopup + tx(1), basis: "admin share minus its balance" });
  if (floats > 0) add({ step: "relayer floats", item: `ion relayer ${FLOATS_SOL.ion_relayer} SOL${shield ? `, shield relayer ${FLOATS_SOL.shield_relayer} SOL` : ""}`, payer: "deployer", lamports: floats, basis: "held by the deployer until the relayer keys exist" });

  const deployerNeeds = deployerSpend + adminTopup + (adminTopup > 0 ? tx(1) : 0) + floats;
  // Peak: walk the deployer's lines in deploy order. A buffer's rent is drained back into the payer
  // inside its deploy transaction before ProgramData is funded (bpf_loader DeployWithMaxDataLen),
  // so buffer and ProgramData are never held at once.
  let running = 0;
  let peak = 0;
  const drain = new Map<string, number>();
  for (const l of lines.filter((x) => x.payer === "deployer")) {
    if (l.transient) drain.set(l.step, l.lamports);
    else if (l.item.startsWith("ProgramData")) running -= drain.get(l.step) ?? 0;
    running += l.lamports;
    peak = Math.max(peak, running);
  }
  const shortfall = Math.max(0, deployerNeeds - deployerLamports);
  return {
    network: net.name,
    rpc: rpcLabel(url),
    at: new Date().toISOString(),
    rent_lamports_per_byte: perByte,
    cu_price_micro_lamports: cuPrice,
    lines,
    totals: { deployer_spend: deployerSpend, admin_spend: adminSpend, floats, admin_topup: adminTopup, deployer_needs: deployerNeeds, peak },
    balances: { deployer: deployer.toBase58(), deployer_lamports: deployerLamports, admin: adminKey?.toBase58() ?? null, admin_lamports: adminLamports },
    ok: shortfall === 0,
    shortfall_lamports: shortfall,
  };
}

export function printBudget(b: Budget, out: (s: string) => void = console.log): void {
  out(`${b.network} budget at ${b.rpc}: rent ${b.rent_lamports_per_byte} lamports/byte, priority ${b.cu_price_micro_lamports} micro-lamports/CU`);
  let step = "";
  for (const l of b.lines) {
    if (l.step !== step) out(`  ${(step = l.step)}`);
    out(`    ${sol(l.lamports).padStart(13)} SOL  ${l.payer.padEnd(8)} ${l.transient ? "(transient) " : ""}${l.item}`);
  }
  out(`  deployer spends ${sol(b.totals.deployer_spend)}, admin spends ${sol(b.totals.admin_spend)} (top-up ${sol(b.totals.admin_topup)}), floats ${sol(b.totals.floats)}`);
  out(`  TOTAL the deployer needs: ${sol(b.totals.deployer_needs)} SOL (peak during the sequence ${sol(b.totals.peak)})`);
  out(`  deployer ${b.balances.deployer} holds ${sol(b.balances.deployer_lamports)} SOL${b.balances.admin ? `; admin ${b.balances.admin} holds ${sol(b.balances.admin_lamports)}` : ""}`);
  out(b.ok ? "  OK: balance covers the budget" : `  SHORT by ${sol(b.shortfall_lamports)} SOL: fund ${b.balances.deployer} before deploying`);
}

if (import.meta.main) {
  const net = profileFromArgs();
  const url = rpcUrl(net);
  const deployer = process.env.ION_PAYER ?? (net.name === "mainnet" ? "~/.config/solana/ion-mainnet-deployer.json" : "~/.config/solana/ion-g2.json");
  const b = await computeBudget(net, url, deployer);
  if (flag("json")) console.log(JSON.stringify(b, null, 2));
  else printBudget(b);
  if (flag("write")) fs.writeFileSync(new URL(`../evidence/budget-${net.name}.json`, import.meta.url), JSON.stringify(b, null, 2) + "\n");
  process.exit(b.ok ? 0 : 1);
}
