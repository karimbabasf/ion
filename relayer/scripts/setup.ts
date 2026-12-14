// One-time setup of an ion deployment: initialize (Config, Secret, Window), the seven comp defs
// with their off-chain circuit URLs, then the MXE key into the profile's deploy record. Idempotent:
// existing accounts are skipped.
//
//   ION_NETWORK=staging node scripts/setup.ts [--operator <base58>]
//
// Keys: the fee payer is the program's upgrade authority (initialize requires it): ION_PAYER, else
// ~/.config/solana/ion-g2.json on devnet and staging, ion-mainnet-deployer.json on mainnet. devnet
// keeps one key for every role (G2). staging and mainnet take the admin from the Keychain
// (`ion-<network>-admin`, never on a server); it signs and pays the comp defs, so it needs a little
// SOL. The operator is --operator, else networks.json `operator`, else the admin until set_roles
// hands it to the relayer host key.
import os from "node:os";
import { PublicKey, SystemProgram, type Keypair } from "@solana/web3.js";
import * as arc from "@arcium-hq/client";
import {
  ADMIN_KEYCHAIN,
  appendResult,
  CIRCUIT_BASE_URL,
  CIRCUITS,
  CLUSTER_OFFSET,
  COINS,
  DEPLOY_JSON,
  hex,
  Ion,
  keychainKeypair,
  loadKeypair,
  NET,
  PROGRAM_ID,
  rpcUrl,
  writeDeployJson,
} from "../src/ion.ts";

const arg = (name: string) => {
  const i = process.argv.indexOf(name);
  return i > 0 ? process.argv[i + 1] : undefined;
};
const defaultPayer = NET.name === "mainnet" ? "ion-mainnet-deployer.json" : "ion-g2.json";
const payer = loadKeypair(process.env.ION_PAYER ?? `${os.homedir()}/.config/solana/${defaultPayer}`);
const admin: Keypair = NET.name === "devnet" ? payer : keychainKeypair(ADMIN_KEYCHAIN);
if (NET.admin && admin.publicKey.toBase58() !== NET.admin) {
  throw new Error(`${ADMIN_KEYCHAIN} holds ${admin.publicKey.toBase58()}, networks.json says ${NET.admin}`);
}
const operator = new PublicKey(arg("--operator") ?? NET.operator ?? admin.publicKey.toBase58());
const ion = new Ion(rpcUrl(), payer);
const camel = (s: string) => s.replace(/_([a-z0-9])/g, (_, c) => c.toUpperCase());
const UPGRADEABLE_LOADER = new PublicKey("BPFLoaderUpgradeab1e11111111111111111111111");
const balances = async () => ({
  payer: await ion.connection.getBalance(payer.publicKey, "confirmed"),
  admin: admin === payer ? 0 : await ion.connection.getBalance(admin.publicKey, "confirmed"),
});

console.log(`${NET.name}: program ${PROGRAM_ID.toBase58()}, cluster ${CLUSTER_OFFSET}, admin ${admin.publicKey.toBase58()}, operator ${operator.toBase58()}`);
const start = await balances();

if (!(await ion.connection.getAccountInfo(ion.configPda))) {
  const programData = PublicKey.findProgramAddressSync([PROGRAM_ID.toBuffer()], UPGRADEABLE_LOADER)[0];
  const coins = COINS.map((c) => ({
    name: Array.from(Buffer.concat([Buffer.from(c.name), Buffer.alloc(8)]).subarray(0, 8)),
    hlAsset: c.hlAsset,
    pythFeed: Array.from(Buffer.from(c.pythFeed, "hex")),
  }));
  const ix = await ion.program.methods
    .initialize(admin.publicKey, operator, coins)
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
  appendResult("setup.jsonl", { step: "initialize", at: new Date().toISOString(), admin: admin.publicKey.toBase58(), operator: operator.toBase58(), ...r });
  console.log(`initialize ${r.sig} fee ${r.fee} payer ${r.payer_delta}`);
} else {
  console.log("initialize: Config exists");
}

const mxeAccount = arc.getMXEAccAddress(PROGRAM_ID);
const mxeAcc = await ion.arcium.account.mxeAccount.fetch(mxeAccount);
const lut = arc.getLookupTableAddress(PROGRAM_ID, mxeAcc.lutOffsetSlot);
// The MXE authority (whoever ran init-mxe: the upgrade authority) must sign every comp def, and
// it can also start Arcium key recovery of this MXE into a backup MXE. It belongs with the
// offline admin, never with a hot deployer or the relayer: hand it over once.
const mxeAuthority: PublicKey | null = mxeAcc.authority ?? null;
if (mxeAuthority && !mxeAuthority.equals(admin.publicKey)) {
  if (!mxeAuthority.equals(payer.publicKey)) throw new Error(`MXE authority is ${mxeAuthority.toBase58()}, neither the payer nor the admin`);
  const ix = await ion.arcium.methods
    .setMxeAuthority()
    .accountsPartial({ signer: payer.publicKey, newMxeAuthority: admin.publicKey, mxe: mxeAccount, mxeProgram: PROGRAM_ID })
    .instruction();
  const r = await ion.send([ix], [], 100_000);
  appendResult("setup.jsonl", { step: "set_mxe_authority", at: new Date().toISOString(), to: admin.publicKey.toBase58(), ...r });
  console.log(`set_mxe_authority -> admin ${r.sig}`);
}
for (const name of CIRCUITS) {
  const compDef = ion.compDefPda(name);
  if (await ion.connection.getAccountInfo(compDef)) {
    console.log(`${name}: comp def exists ${compDef.toBase58()}`);
    continue;
  }
  const ix = await ion.program.methods[camel(`init_${name}_comp_def`)](`${CIRCUIT_BASE_URL}/${name}.arcis`)
    .accountsPartial({ admin: admin.publicKey, config: ion.configPda, mxeAccount, compDefAccount: compDef, addressLookupTable: lut })
    .instruction();
  const r = await ion.send([ix], admin === payer ? [] : [admin], 400_000);
  appendResult("setup.jsonl", { step: `init_${name}_comp_def`, comp_def: compDef.toBase58(), at: new Date().toISOString(), ...r });
  console.log(`${name}: init ${r.sig} payer ${r.payer_delta}`);
}

const mxePub = await ion.mxePublicKey(60);
const compDefs = Object.fromEntries(CIRCUITS.map((c) => [c, ion.compDefPda(c).toBase58()]));
const deploy = writeDeployJson({
  network: NET.name,
  program_id: PROGRAM_ID.toBase58(),
  mxe_x25519: hex(mxePub),
  cluster_offset: CLUSTER_OFFSET,
  mxe_account: mxeAccount.toBase58(),
  pdas: { config: ion.configPda.toBase58(), secret: ion.secretPda.toBase58(), window: ion.windowPda.toBase58() },
  coins: COINS.map((c, i) => ({ index: i, name: c.name, [`hl_asset_${NET.hl_network}`]: c.hlAsset, pyth_feed: c.pythFeed })),
  comp_defs: compDefs,
  circuits_url: CIRCUIT_BASE_URL,
  idl: "relayer/src/idl/ion.json",
  stop_layout: {
    size: 391,
    offsets: { id: 8, status: 24, bump: 25, master_nonce: 26, master: 42, sealed_epoch: 298, sealed_nonce: 302, sealed_index: 318, sealed: 319, created_at: 383 },
    status: { pending: 0, live: 1, fired: 2 },
  },
});
const end = await balances();
const spent = { payer: start.payer - end.payer, admin: start.admin - end.admin };
appendResult("setup.jsonl", { step: "deploy record", at: new Date().toISOString(), mxe_x25519: deploy.mxe_x25519, setup_lamports: spent });
console.log(`MXE x25519 ${deploy.mxe_x25519}; setup spent payer ${spent.payer}, admin ${spent.admin} lamports; wrote ${DEPLOY_JSON.pathname.split("/").slice(-2).join("/")}`);
console.log(`Put mxe_x25519 into config/networks.json (${NET.name}) if it is not there yet.`);
process.exit(0);
