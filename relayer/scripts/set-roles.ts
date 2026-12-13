// Hands admin and operator to the host relayer key. Run on the Mac, signed by the current admin.
//   node relayer/scripts/set-roles.ts <relayer pubkey> [admin keypair path]
import { PublicKey } from "@solana/web3.js";
import { homedir } from "node:os";
import { Ion, keychain, loadKeypair } from "../src/ion.ts";

const target = new PublicKey(process.argv[2]);
const admin = loadKeypair(process.argv[3] ?? `${homedir()}/.config/solana/ion-g2.json`);
const ion = new Ion(keychain("ion-solana-devnet-rpc"), admin);
const before = await ion.config();
const ix = await ion.program.methods.setRoles(target, target).accountsPartial({ admin: admin.publicKey, config: ion.configPda }).instruction();
const r = await ion.send([ix], [], 100_000);
const after = await ion.config();
console.log(JSON.stringify({ sig: r.sig, admin_before: before.admin.toBase58(), operator_before: before.operator.toBase58(), admin_after: after.admin.toBase58(), operator_after: after.operator.toBase58() }));
