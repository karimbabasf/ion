// The two Ion programs per profile, how to build them, and the checks a build must pass before any
// transaction: circuits match their pinned SHA-256, the ELF is SBPF v3, the program id is inside.
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { PublicKey } from "@solana/web3.js";
import type { Network } from "../../config/networks.ts";
import { agaveBin, DEPLOY_DIR, expandHome, keypairPubkey, ROOT, sha256 } from "./lib.ts";

export interface ProgramSpec {
  key: "ion" | "shield";
  /** Anchor workspace directory (program/ or shield/). */
  dir: string;
  /** Crate and .so name. */
  crate: string;
  programId: string;
  programKeypair: string;
  circuitsUrl: string;
  cargoFeature: string | null;
}

/** Program keypair files per profile. ION_PROGRAM_KEYPAIR / ION_SHIELD_PROGRAM_KEYPAIR override. */
const KEYPAIRS: Record<string, { ion: string; shield: string }> = {
  mainnet: { ion: "~/.config/solana/ion-mainnet-program.json", shield: "~/.config/solana/ion-shield-mainnet-program.json" },
  staging: { ion: "~/.config/solana/ion-staging-program.json", shield: "" },
  devnet: { ion: path.join(ROOT, "program/target/deploy/ion-keypair.json"), shield: "~/.config/solana/ion-shield-program.json" },
};

export function programSpecs(net: Network): ProgramSpec[] {
  const out: ProgramSpec[] = [];
  const kp = KEYPAIRS[net.name];
  if (net.program_id) {
    out.push({
      key: "ion",
      dir: path.join(ROOT, "program"),
      crate: "ion",
      programId: net.program_id,
      programKeypair: expandHome(process.env.ION_PROGRAM_KEYPAIR ?? kp.ion),
      circuitsUrl: net.circuits_url,
      cargoFeature: net.cargo_feature,
    });
  }
  if (net.shield_program_id && net.shield_circuits_url) {
    out.push({
      key: "shield",
      dir: path.join(ROOT, "shield"),
      crate: "ion_shield",
      programId: net.shield_program_id,
      programKeypair: expandHome(process.env.ION_SHIELD_PROGRAM_KEYPAIR ?? kp.shield),
      circuitsUrl: net.shield_circuits_url,
      cargoFeature: net.cargo_feature,
    });
  }
  return out;
}

export const buildDir = (net: Network) => path.join(DEPLOY_DIR, "build", net.name);
export const soPath = (net: Network, spec: ProgramSpec) => path.join(buildDir(net), `${spec.crate}.so`);

/** The keypair file must hold the profile's program id: a wrong file would deploy a stranger id. */
export function checkProgramKeypair(spec: ProgramSpec): void {
  if (!fs.existsSync(spec.programKeypair)) throw new Error(`${spec.key}: program keypair ${spec.programKeypair} not found`);
  const pub = keypairPubkey(spec.programKeypair).toBase58();
  if (pub !== spec.programId) throw new Error(`${spec.key}: ${spec.programKeypair} holds ${pub}, networks.json says ${spec.programId}`);
}

/** Every circuit the program pins (build/<name>.hash, SHA-256 as a JSON byte array) must be on
 * disk with that hash; a missing one is fetched from the profile's circuits release. */
export async function ensureCircuits(spec: ProgramSpec): Promise<{ name: string; sha256: string; fetched: boolean }[]> {
  const dir = path.join(spec.dir, "build");
  const out = [];
  for (const f of fs.readdirSync(dir).filter((x) => x.endsWith(".hash")).sort()) {
    const name = f.slice(0, -5);
    const want = Buffer.from(JSON.parse(fs.readFileSync(path.join(dir, f), "utf8")) as number[]).toString("hex");
    const file = path.join(dir, `${name}.arcis`);
    let fetched = false;
    if (!fs.existsSync(file) || sha256(fs.readFileSync(file)) !== want) {
      const res = await fetch(`${spec.circuitsUrl}/${name}.arcis`);
      if (!res.ok) throw new Error(`${spec.key}: ${spec.circuitsUrl}/${name}.arcis -> HTTP ${res.status}`);
      const body = Buffer.from(await res.arrayBuffer());
      if (sha256(body) !== want) throw new Error(`${spec.key}: ${name}.arcis from the release hashes ${sha256(body)}, the program pins ${want}`);
      fs.writeFileSync(file, body);
      fetched = true;
    }
    out.push({ name, sha256: want, fetched });
  }
  if (!out.length) throw new Error(`${spec.key}: no circuit hash files in ${dir}`);
  return out;
}

export interface ElfFacts {
  bytes: number;
  sha256: string;
  e_machine: number;
  sbpf_version: number;
  program_id_embedded: boolean;
}

/** SBPF version is the ELF e_flags field (v0 = 0 ... v3 = 3). The program id must appear in the
 * binary: declare_id! puts it in rodata, so a build without the profile's feature fails here. */
export function elfFacts(file: string, programId: string): ElfFacts {
  const d = fs.readFileSync(file);
  if (d.readUInt32BE(0) !== 0x7f454c46) throw new Error(`${file} is not an ELF`);
  return {
    bytes: d.length,
    sha256: sha256(d),
    e_machine: d.readUInt16LE(0x12),
    sbpf_version: d.readUInt32LE(0x30),
    program_id_embedded: d.includes(new PublicKey(programId).toBuffer()),
  };
}

/** Agave 4.4.2 cargo-build-sbf: SBPF v3 by default, the only version mainnet deploys (SIMD-0500). */
export async function buildProgram(net: Network, spec: ProgramSpec, log: (s: string) => void = console.log) {
  const circuits = await ensureCircuits(spec);
  log(`${spec.key}: ${circuits.length} circuits match their pinned hashes (${circuits.filter((c) => c.fetched).length} fetched)`);
  fs.mkdirSync(buildDir(net), { recursive: true });
  const args = ["--manifest-path", path.join(spec.dir, "programs", spec.crate, "Cargo.toml"), "--sbf-out-dir", buildDir(net)];
  if (spec.cargoFeature) args.push("--features", spec.cargoFeature);
  log(`${spec.key}: cargo-build-sbf ${spec.cargoFeature ? `--features ${spec.cargoFeature}` : "(no feature)"}`);
  execFileSync(agaveBin("cargo-build-sbf"), args, { stdio: ["ignore", "ignore", "pipe"], maxBuffer: 1 << 28 });
  // cargo-build-sbf drops a fresh random <crate>-keypair.json next to the .so; it is never the
  // program id (that keypair lives in ~/.config/solana), so remove it before anyone deploys with it.
  fs.rmSync(path.join(buildDir(net), `${spec.crate}-keypair.json`), { force: true });
  return verifyBuild(net, spec);
}

export function verifyBuild(net: Network, spec: ProgramSpec): ElfFacts {
  const file = soPath(net, spec);
  if (!fs.existsSync(file)) throw new Error(`${spec.key}: ${path.relative(ROOT, file)} missing; run node src/deploy.ts --network ${net.name} --build-only`);
  const f = elfFacts(file, spec.programId);
  if (f.sbpf_version !== 3) throw new Error(`${spec.key}: ${file} is SBPF v${f.sbpf_version}; mainnet and devnet deploy v3 only`);
  if (!f.program_id_embedded) throw new Error(`${spec.key}: ${file} does not contain ${spec.programId}; built without --features ${spec.cargoFeature}?`);
  return f;
}
