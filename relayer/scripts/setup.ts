// One-time devnet setup for the ion program: initialize (Config, Secret, Window), the seven
// comp defs with their off-chain circuit URLs, then the MXE key into program/deploy.json.
// Idempotent: existing accounts are skipped.
//
//   node scripts/setup.ts
//
// Needs Keychain `ion-solana-devnet-rpc` and ~/.config/solana/ion-g2.json (admin, operator,
// fee payer and upgrade authority in G2).
import os from "node:os";
import { PublicKey, SystemProgram } from "@solana/web3.js";
import * as arc from "@arcium-hq/client";
import {
  appendResult,
  CIRCUIT_BASE_URL,
  CIRCUITS,
  CLUSTER_OFFSET,
  COINS,
  hex,
  Ion,
  keychain,
  loadKeypair,
  PROGRAM_ID,
  writeDeployJson,
} from "../src/ion.ts";

const WALLET = `${os.homedir()}/.config/solana/ion-g2.json`;
const payer = loadKeypair(WALLET);
const ion = new Ion(keychain("ion-solana-devnet-rpc"), payer);
const camel = (s: string) => s.replace(/_([a-z0-9])/g, (_, c) => c.toUpperCase());
const UPGRADEABLE_LOADER = new PublicKey("BPFLoaderUpgradeab1e11111111111111111111111");

const startBalance = await ion.connection.getBalance(payer.publicKey, "confirmed");

if (!(await ion.connection.getAccountInfo(ion.configPda))) {
  const programData = PublicKey.findProgramAddressSync([PROGRAM_ID.toBuffer()], UPGRADEABLE_LOADER)[0];
  const coins = COINS.map((c) => ({
    name: Array.from(Buffer.concat([Buffer.from(c.name), Buffer.alloc(8)]).subarray(0, 8)),
    hlAsset: c.hlAsset,
    pythFeed: Array.from(Buffer.from(c.pythFeed, "hex")),
  }));
  const ix = await ion.program.methods
    .initialize(payer.publicKey, payer.publicKey, coins)
    .accountsPartial({
      payer: payer.publicKey,
      config: ion.configPda,
      secret: ion.secretPda,
      window: ion.windowPda,
      program: PROGRAM_ID,
      programData,
      systemProgram: SystemProgram.programId,
    })
    .instruction();
  const r = await ion.send([ix], [], 200_000);
  appendResult("setup.jsonl", { step: "initialize", at: new Date().toISOString(), ...r });
  console.log(`initialize ${r.sig} fee ${r.fee} payer ${r.payer_delta}`);
} else {
  console.log("initialize: Config exists");
}

const mxeAccount = arc.getMXEAccAddress(PROGRAM_ID);
const mxeAcc = await ion.arcium.account.mxeAccount.fetch(mxeAccount);
const lut = arc.getLookupTableAddress(PROGRAM_ID, mxeAcc.lutOffsetSlot);
for (const name of CIRCUITS) {
  const compDef = ion.compDefPda(name);
  if (await ion.connection.getAccountInfo(compDef)) {
    console.log(`${name}: comp def exists ${compDef.toBase58()}`);
    continue;
  }
  const ix = await ion.program.methods[camel(`init_${name}_comp_def`)](`${CIRCUIT_BASE_URL}/${name}.arcis`)
    .accountsPartial({ admin: payer.publicKey, config: ion.configPda, mxeAccount, compDefAccount: compDef, addressLookupTable: lut })
    .instruction();
  const r = await ion.send([ix], [], 400_000);
  appendResult("setup.jsonl", { step: `init_${name}_comp_def`, comp_def: compDef.toBase58(), at: new Date().toISOString(), ...r });
  console.log(`${name}: init ${r.sig} payer ${r.payer_delta}`);
}

const mxePub = await ion.mxePublicKey(60);
const compDefs = Object.fromEntries(CIRCUITS.map((c) => [c, ion.compDefPda(c).toBase58()]));
const deploy = writeDeployJson({
  network: "solana-devnet",
  program_id: PROGRAM_ID.toBase58(),
  mxe_x25519: hex(mxePub),
  cluster_offset: CLUSTER_OFFSET,
  mxe_account: mxeAccount.toBase58(),
  pdas: { config: ion.configPda.toBase58(), secret: ion.secretPda.toBase58(), window: ion.windowPda.toBase58() },
  coins: COINS.map((c, i) => ({ index: i, name: c.name, hl_asset_testnet: c.hlAsset, pyth_feed: c.pythFeed })),
  comp_defs: compDefs,
  circuits_url: CIRCUIT_BASE_URL,
  idl: "relayer/src/idl/ion.json",
  stop_layout: {
    size: 391,
    offsets: { id: 8, status: 24, bump: 25, master_nonce: 26, master: 42, sealed_epoch: 298, sealed_nonce: 302, sealed_index: 318, sealed: 319, created_at: 383 },
    status: { pending: 0, live: 1, fired: 2 },
  },
});
const endBalance = await ion.connection.getBalance(payer.publicKey, "confirmed");
appendResult("setup.jsonl", { step: "deploy.json", at: new Date().toISOString(), mxe_x25519: deploy.mxe_x25519, setup_lamports: startBalance - endBalance });
console.log(`MXE x25519 ${deploy.mxe_x25519}; setup spent ${startBalance - endBalance} lamports; wrote program/deploy.json`);
process.exit(0);
