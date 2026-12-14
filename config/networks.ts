// One network setting for every Ion component: ION_NETWORK picks a profile from networks.json
// (devnet, staging or mainnet). Dependency free so the relayers, scripts and tests can all import
// it by relative path. Secrets are never here: key-bearing RPC URLs and API keys are Keychain
// service names (account "ion") on the Mac, or a 600 env file on the relayer host.
import { readFileSync } from "node:fs";

export type Profile = "devnet" | "staging" | "mainnet";
export const PROFILES: readonly Profile[] = ["devnet", "staging", "mainnet"];

export interface Coin {
  index: number;
  name: string;
  hl_asset: number;
  pyth_feed: string;
}

export interface Cctp {
  message_transmitter: string;
  token_messenger_minter: string;
  usdc_mint: string;
  solana_domain: number;
  hyperevm_domain: number;
  hypercore_forwarder: string;
  core_deposit_wallet: string;
  hyperevm_token_messenger: string;
  hyperevm_message_transmitter: string;
  iris: string;
}

export interface ShieldNet {
  route: "standin" | "cctp";
  pool_mint: string;
  authority: string;
  operator: string | null;
  sizes_usdc: number[];
  batch_interval_s: number;
}

export interface Network {
  name: Profile;
  description: string;
  solana_cluster: "devnet" | "mainnet-beta";
  solana_rpc_host: string;
  solana_rpc_keychain: string;
  program_id: string | null;
  mxe_x25519: string | null;
  shield_program_id: string | null;
  shield_mxe_x25519: string | null;
  cluster_offset: number;
  cargo_feature: string | null;
  admin: string | null;
  operator: string | null;
  circuits_url: string;
  shield_circuits_url: string | null;
  hl_network: "testnet" | "mainnet";
  hl_api: string;
  hl_chain: "Testnet" | "Mainnet";
  hl_signature_chain_id: string;
  coins: Coin[];
  pyth: { source: "pull"; receiver: string; hermes: string; hermes_keychain: string };
  cctp: Cctp | null;
  shield: ShieldNet | null;
  relayer: { api_port: number; control_port: number };
}

const FILE = new URL("./networks.json", import.meta.url);

export function loadNetworks(): Record<Profile, Network> {
  const raw = JSON.parse(readFileSync(FILE, "utf8")) as Record<string, Omit<Network, "name">>;
  const out = {} as Record<Profile, Network>;
  for (const p of PROFILES) {
    if (!raw[p]) throw new Error(`config/networks.json has no "${p}" profile`);
    out[p] = { name: p, ...raw[p] };
  }
  return out;
}

/** The profile named by `name`, else ION_NETWORK, else devnet. Unknown names throw. */
export function network(name: string | undefined = process.env.ION_NETWORK): Network {
  const p = (name ?? "devnet") as Profile;
  if (!PROFILES.includes(p)) throw new Error(`unknown network "${name}" (expected ${PROFILES.join(", ")})`);
  return loadNetworks()[p];
}

/** Throws unless the value is set: deploy-time fields stay null in git until a deploy fills them. */
export function required<T>(value: T | null | undefined, what: string, net: Network): T {
  if (value === null || value === undefined) throw new Error(`${net.name}: ${what} is not set in config/networks.json`);
  return value;
}

/** The URL's host must match the profile's cluster: a devnet key never reaches mainnet and back. */
export function checkRpcUrl(url: string, net: Network): string {
  const host = new URL(url).host;
  const ok = net.solana_cluster === "devnet" ? /devnet/.test(host) : /mainnet/.test(host) && !/devnet|testnet/.test(host);
  const local = /^(127\.0\.0\.1|localhost)(:\d+)?$/.test(host) && process.env.ION_ALLOW_LOCAL_RPC === "1";
  if (!ok && !local) throw new Error(`${net.name}: RPC host ${host} does not look like ${net.solana_cluster}`);
  return url;
}
