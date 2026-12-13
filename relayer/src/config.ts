// Host configuration. Secrets come from a 600 env file and a 600 keypair file under ION_HOME; their
// values are never logged.
import { existsSync, readFileSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

export const ION_HOME = process.env.ION_HOME ?? join(homedir(), "ion-relayer");
export const ENV_FILE = join(ION_HOME, "relayer.env");
export const KEYPAIR_FILE = join(ION_HOME, "keys", "relayer.json");
export const STORE_FILE = join(ION_HOME, "data", "relayer.jsonl");
export const API_PORT = Number(process.env.ION_API_PORT ?? 8787);
export const CONTROL_PORT = Number(process.env.ION_CONTROL_PORT ?? 7000);

function requirePrivate(path: string): void {
  const mode = statSync(path).mode & 0o777;
  if (mode & 0o077) throw new Error(`${path} must be mode 600 (is ${mode.toString(8)})`);
}

export function loadSecrets(): { rpcUrl: string; pythKey: string } {
  if (!existsSync(ENV_FILE)) throw new Error(`missing ${ENV_FILE}`);
  requirePrivate(ENV_FILE);
  process.loadEnvFile(ENV_FILE);
  const rpcUrl = process.env.SOLANA_RPC_URL;
  const pythKey = process.env.PYTH_API_KEY;
  if (!rpcUrl || !pythKey) throw new Error("relayer.env needs SOLANA_RPC_URL and PYTH_API_KEY");
  if (!/devnet/.test(rpcUrl)) throw new Error("SOLANA_RPC_URL must be a devnet endpoint");
  return { rpcUrl, pythKey };
}

export function loadKeypairBytes(): Uint8Array {
  requirePrivate(KEYPAIR_FILE);
  return Uint8Array.from(JSON.parse(readFileSync(KEYPAIR_FILE, "utf8")));
}
