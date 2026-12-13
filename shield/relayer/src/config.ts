// Relayer configuration. Devnet and Hyperliquid testnet only. Secrets come from the macOS
// Keychain (account "ion") or from keypair files outside the repo; nothing secret is in git.
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { Keypair, PublicKey } from "@solana/web3.js";

export const PROGRAM_ID = new PublicKey("CGARbtNupMSdeCGT1qvULvRcaxmRqZPikhY9H6y6MHDY");
export const CLUSTER_OFFSET = 456;
export const CIRCUIT_BASE_URL = "https://github.com/karimbabasf/ion-circuits/releases/download/shield-v1";
export const HL_API = "https://api.hyperliquid-testnet.xyz";
export const USDC_DECIMALS = 6;
export const SIZES_USDC = [100, 1_000, 10_000];
/** Seconds per funding batch. Production 300; tests pass a shorter one at pool creation. */
export const BATCH_INTERVAL_PROD = 300;

export const STATE_DIR = path.resolve(path.dirname(new URL(import.meta.url).pathname), "../state");

export function keychain(service: string): string {
  return execFileSync("security", ["find-generic-password", "-s", service, "-a", "ion", "-w"]).toString().trim();
}

export function keychainSet(service: string, value: string): void {
  execFileSync("security", ["add-generic-password", "-U", "-s", service, "-a", "ion", "-w", value]);
}

export function keychainHas(service: string): boolean {
  try {
    keychain(service);
    return true;
  } catch {
    return false;
  }
}

export function rpcUrl(): string {
  return process.env.ION_RPC ?? keychain("ion-solana-devnet-rpc");
}

export function loadKeypair(file: string): Keypair {
  const p = file.startsWith("~") ? path.join(os.homedir(), file.slice(1)) : file;
  return Keypair.fromSecretKey(Uint8Array.from(JSON.parse(fs.readFileSync(p, "utf8"))));
}

/** Pool authority and relayer fee payer. */
export const authority = () => loadKeypair("~/.config/solana/ion-shield.json");

export function readState<T>(name: string, fallback: T): T {
  const p = path.join(STATE_DIR, name);
  return fs.existsSync(p) ? (JSON.parse(fs.readFileSync(p, "utf8")) as T) : fallback;
}

export function writeState(name: string, value: unknown): void {
  fs.mkdirSync(STATE_DIR, { recursive: true });
  fs.writeFileSync(path.join(STATE_DIR, name), JSON.stringify(value, null, 2));
}

export const usdc = (whole: number) => BigInt(Math.round(whole * 10 ** USDC_DECIMALS));
export const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
