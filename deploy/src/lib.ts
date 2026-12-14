// Shared helpers for the deploy tooling. Secrets never leave this process: key-bearing RPC URLs
// come from the Keychain and are never printed (rpcLabel shows the host only), keypair files are
// read only where a signature is needed and only their public key is ever logged.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { Connection, Keypair, PublicKey } from "@solana/web3.js";
import { checkRpcUrl, network, type Network } from "../../config/networks.ts";

export const ROOT = path.resolve(import.meta.dirname, "../..");
export const DEPLOY_DIR = path.join(ROOT, "deploy");
export const EVIDENCE_DIR = path.join(DEPLOY_DIR, "evidence");
export const LAMPORTS_PER_SOL = 1_000_000_000;

export const UPGRADEABLE_LOADER = new PublicKey("BPFLoaderUpgradeab1e11111111111111111111111");
// Loader-v3 account headers (solana-loader-v3-interface): Buffer 37 bytes, ProgramData 45, Program 36.
export const BUFFER_HEADER = 37;
export const PROGRAMDATA_HEADER = 45;
export const PROGRAM_ACCOUNT_SIZE = 36;

/** Agave 4.4.2 release binaries (solana, cargo-build-sbf, solana-test-validator). */
export function agaveBin(name: string): string {
  const dir =
    process.env.ION_AGAVE_BIN ??
    "/private/tmp/claude-501/-Users-karimbaba/45480430-2fb0-4b19-8783-a591c133df44/scratchpad/agave-4.4.2/solana-release/bin";
  const p = path.join(dir, name);
  if (!fs.existsSync(p)) throw new Error(`${p} not found: set ION_AGAVE_BIN to an Agave 4.4.x release bin directory`);
  return p;
}

export function keychain(service: string): string {
  return execFileSync("security", ["find-generic-password", "-s", service, "-a", "ion", "-w"]).toString().trim();
}

export function expandHome(p: string): string {
  return p.startsWith("~") ? path.join(os.homedir(), p.slice(1)) : p;
}

/** Profile from --network <p> or ION_NETWORK (default devnet). */
export function profileFromArgs(argv = process.argv): Network {
  const i = argv.indexOf("--network");
  return network(i > 0 ? argv[i + 1] : process.env.ION_NETWORK);
}

export function arg(name: string, argv = process.argv): string | undefined {
  const i = argv.indexOf(`--${name}`);
  return i > 0 ? argv[i + 1] : undefined;
}

export const flag = (name: string, argv = process.argv) => argv.includes(`--${name}`);

/** ION_RPC overrides the profile's Keychain URL; either way the host must match the cluster. */
export function rpcUrl(net: Network): string {
  const url = process.env.ION_RPC ?? keychain(net.solana_rpc_keychain);
  return checkRpcUrl(url, net);
}

export const isLocalRpc = (url: string) => /^(127\.0\.0\.1|localhost)(:\d+)?$/.test(new URL(url).host);

/** Safe to print: scheme and host, never the path or query that carry API keys. */
export function rpcLabel(url: string): string {
  const u = new URL(url);
  return `${u.protocol}//${u.host}`;
}

export function connection(url: string): Connection {
  return new Connection(url, { commitment: "confirmed", disableRetryOnRateLimit: false });
}

export function loadKeypair(file: string): Keypair {
  return Keypair.fromSecretKey(Uint8Array.from(JSON.parse(fs.readFileSync(expandHome(file), "utf8"))));
}

/** Public key of a keypair file; the secret is dropped as soon as the key is derived. */
export function keypairPubkey(file: string): PublicKey {
  return loadKeypair(file).publicKey;
}

export const sol = (lamports: number | bigint) => (Number(lamports) / LAMPORTS_PER_SOL).toFixed(9);
export const sha256 = (b: Buffer | Uint8Array) => createHash("sha256").update(b).digest("hex");

export function programDataAddress(programId: PublicKey): PublicKey {
  return PublicKey.findProgramAddressSync([programId.toBuffer()], UPGRADEABLE_LOADER)[0];
}

/** Raw JSON-RPC call; used for simulateTransaction options web3.js 1.x does not expose. */
export async function rpc<T = unknown>(url: string, method: string, params: unknown[]): Promise<T> {
  for (let attempt = 0; ; attempt++) {
    const res = await fetch(url, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    });
    if (res.status === 429 && attempt < 5) {
      await new Promise((r) => setTimeout(r, 500 * 2 ** attempt));
      continue;
    }
    const j = (await res.json()) as { result?: T; error?: { code: number; message: string } };
    if (j.error) throw new Error(`${method}: ${j.error.code} ${j.error.message}`);
    return j.result as T;
  }
}

export function writeEvidence(name: string, data: unknown): string {
  fs.mkdirSync(EVIDENCE_DIR, { recursive: true });
  const file = path.join(EVIDENCE_DIR, name);
  fs.writeFileSync(file, JSON.stringify(data, null, 2) + "\n");
  return path.relative(ROOT, file);
}
