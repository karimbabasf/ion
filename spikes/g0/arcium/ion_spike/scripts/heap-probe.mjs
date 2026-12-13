// Simulates init_check_512_comp_def with a bigger heap frame to see if the OOM is the 32 KB heap.
import anchorPkg from "@anchor-lang/core";
import * as arc from "@arcium-hq/client";
import { ComputeBudgetProgram, Connection, Keypair } from "@solana/web3.js";
import fs from "fs";
import os from "os";
const anchor = anchorPkg;
const payer = Keypair.fromSecretKey(Uint8Array.from(JSON.parse(fs.readFileSync(`${os.homedir()}/.config/solana/ion-g0.json`, "utf8"))));
const connection = new Connection(process.env.RPC_URL || "https://api.devnet.solana.com", "confirmed");
const provider = new anchor.AnchorProvider(connection, new anchor.Wallet(payer), { commitment: "confirmed" });
const program = new anchor.Program(JSON.parse(fs.readFileSync("target/idl/ion_spike.json", "utf8")), provider);
const arciumProgram = arc.getArciumProgram(provider);
const mxeAccount = arc.getMXEAccAddress(program.programId);
const mxeAcc = await arciumProgram.account.mxeAccount.fetch(mxeAccount);
const lut = arc.getLookupTableAddress(program.programId, mxeAcc.lutOffsetSlot);
const name = process.argv[2] || "check_512";
const off = Buffer.from(arc.getCompDefAccOffset(name)).readUInt32LE();
const pda = arc.getCompDefAccAddress(program.programId, off);
for (const heap of [0, 64 * 1024, 256 * 1024]) {
  const pre = [ComputeBudgetProgram.setComputeUnitLimit({ units: 1_400_000 })];
  if (heap) pre.push(ComputeBudgetProgram.requestHeapFrame({ bytes: heap }));
  const camel = `init${name.replace(/(^|_)([a-z0-9])/g, (_, a, c) => c.toUpperCase())}CompDef`;
  const res = await program.methods[camel](`https://github.com/karimbabasf/ion-circuits/releases/download/g0/${name}.arcis`)
    .accounts({ compDefAccount: pda, payer: payer.publicKey, mxeAccount, addressLookupTable: lut })
    .preInstructions(pre)
    .simulate()
    .then((r) => ({ ok: true, logs: r.raw.slice(-4) }))
    .catch((e) => ({ ok: false, logs: (e.simulationResponse?.logs || e.logs || [String(e.message).slice(0, 200)]).filter((l) => /Error|consumed|failed|success/.test(l)) }));
  console.log(`heap=${heap || "default 32K"} ok=${res.ok}\n  ${res.logs.join("\n  ")}`);
}
process.exit(0);
