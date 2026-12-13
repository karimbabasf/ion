// Keys of the test client (the phone's stand-in). Secrets live in the macOS Keychain (account
// "ion") and are never printed. New secrets reach the Keychain through `security -i` on stdin, so
// they never appear in a process list.
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";

export function keychain(service: string): string | undefined {
  try {
    return execFileSync("security", ["find-generic-password", "-s", service, "-a", "ion", "-w"], { stdio: ["ignore", "pipe", "ignore"] }).toString().trim();
  } catch {
    return undefined;
  }
}

export function keychainOrThrow(service: string): string {
  const v = keychain(service);
  if (!v) throw new Error(`Keychain item ${service} (account ion) is missing`);
  return v;
}

function store(service: string, value: string): void {
  if (!/^[0-9a-fx]+$/i.test(value)) throw new Error("only hex secrets go through this path");
  execFileSync("security", ["-i"], { input: `add-generic-password -U -s ${service} -a ion -w ${value}\n`, stdio: ["pipe", "ignore", "inherit"] });
  if (keychain(service) !== value) throw new Error(`Keychain write to ${service} did not read back`);
}

/** A 32-byte hex secret kept in the Keychain under `service`, created on first use. */
export function getOrCreateHexSecret(service: string, bytes = 32): string {
  const existing = keychain(service);
  if (existing) return existing;
  const fresh = "0x" + randomBytes(bytes).toString("hex");
  store(service, fresh);
  return fresh;
}

export const VAULT_KEY_SERVICE = "ion-hl-testnet-wallet-1";
export const FAST_KEY_SERVICE = "ion-g2-client-fast-key";
