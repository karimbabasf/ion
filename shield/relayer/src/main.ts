// Relayer loop: every tick, release closed funding batches and reclaim computation rent.
//   npm run relayer -- --pool <pool pubkey> [--route standin|cctp] [--tick 10]
import { Connection, PublicKey } from "@solana/web3.js";
import { reclaimRent, runBatches } from "./batcher.js";
import { authority, rpcUrl, sleep } from "./config.js";
import { CctpRoute, StandInRoute } from "./routes.js";
import { ShieldClient } from "./shield.js";

const arg = (k: string, d?: string) => {
  const i = process.argv.indexOf(`--${k}`);
  return i > 0 ? process.argv[i + 1] : d;
};
const pool = new PublicKey(arg("pool") ?? (() => { throw new Error("--pool required"); })());
const client = new ShieldClient(new Connection(rpcUrl(), "confirmed"), authority());
const route = arg("route", "standin") === "cctp" ? new CctpRoute(client) : new StandInRoute(client);
const tick = Number(arg("tick", "10")) * 1000;
console.log(`relayer: pool ${pool.toBase58()}, route ${route.name}${route.custodial ? " (CUSTODIAL STAND-IN, testnet only)" : ""}`);
for (;;) {
  try {
    await runBatches(client, pool, route);
    await reclaimRent(client);
  } catch (e) {
    console.error(`tick failed: ${(e as Error).message}`);
  }
  await sleep(tick);
}
