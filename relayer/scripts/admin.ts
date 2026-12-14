// The admin role, run on the Mac: the admin key lives in the Keychain (`ion-<network>-admin`) and
// never on the relayer host. The relayer is operator only on staging and mainnet, so these are the
// only paths to set_watcher, store_secret, reset_secret and set_roles.
//
//   ION_NETWORK=mainnet node scripts/admin.ts status
//   ION_NETWORK=mainnet node scripts/admin.ts onboard [--api http://127.0.0.1:8791]
//   ION_NETWORK=mainnet node scripts/admin.ts set-roles <admin> <operator>
//   ION_NETWORK=mainnet node scripts/admin.ts reset-secret --revokes-every-agent
//
// onboard: the relayer API (through the SSH tunnel) only carries bytes. The admin asks the enclave
// for a document with its own fresh nonce, verifies it here (AWS root, PCRs pinned for this network,
// age, and the store_secret binding in user_data when the Secret is empty), then signs set_watcher
// and store_secret itself and sends them straight to the RPC. The relayer finishes with the operator
// steps (seal_secret, reseal) once the chain names the attested key.
// ION_ADMIN_KEYPAIR=<file> replaces the Keychain on devnet, where the admin is a file key.
import { createHash, randomBytes } from "node:crypto";
import { PublicKey } from "@solana/web3.js";
import * as arc from "@arcium-hq/client";
import { verifyAttestation, PCRS_FILE, type StoreSecret } from "../src/attest.ts";
import { Chain } from "../src/chain.ts";
import { ADMIN_KEYCHAIN, keychainKeypair, loadKeypair, NET, PROGRAM_ID, rpcUrl, SECRET_STATUS, sleep } from "../src/ion.ts";

const [cmd, ...rest] = process.argv.slice(2);
const flag = (name: string) => { const i = rest.indexOf(name); return i >= 0 ? rest[i + 1] : undefined; };
function adminKey() {
  if (process.env.ION_ADMIN_KEYPAIR) return loadKeypair(process.env.ION_ADMIN_KEYPAIR);
  if (NET.name === "devnet") throw new Error("devnet's admin is a file key: set ION_ADMIN_KEYPAIR");
  try { return keychainKeypair(ADMIN_KEYCHAIN); } catch { throw new Error(`no Keychain item ${ADMIN_KEYCHAIN} (account ion) on this Mac`); }
}
let admin: ReturnType<typeof adminKey>;
let chain: Chain;
try { admin = adminKey(); chain = new Chain(rpcUrl(), admin); } catch (e) {
  console.error(`admin: ${e instanceof Error ? e.message : String(e)}`);
  process.exit(1);
}
const api = flag("--api") ?? `http://127.0.0.1:${NET.relayer.api_port}`;
const offerNonce = (o: StoreSecret) => BigInt("0x" + Buffer.from(o.nonce, "hex").reverse().toString("hex")).toString();

async function http<T>(path: string, body?: unknown): Promise<T> {
  const res = await fetch(api + path, body === undefined ? {} : { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
  const out = await res.json() as T & { error?: string };
  if (!res.ok) throw new Error(`${path}: ${out.error ?? res.status}`);
  return out;
}

async function requireAdmin(): Promise<void> {
  const cfg = await chain.ion.config();
  if (!cfg.admin.equals(admin.publicKey)) throw new Error(`Config.admin is ${cfg.admin.toBase58()}, this key is ${admin.publicKey.toBase58()}`);
}

async function status() {
  const cfg = await chain.ion.config();
  const secret = await chain.ion.secret();
  const mxe = await chain.ion.arcium.account.mxeAccount.fetch(arc.getMXEAccAddress(PROGRAM_ID));
  console.log(JSON.stringify({
    network: NET.name, program: PROGRAM_ID.toBase58(), this_key: admin.publicKey.toBase58(),
    admin: cfg.admin.toBase58(), operator: cfg.operator.toBase58(), mxe_authority: mxe.authority?.toBase58() ?? null,
    watcher_x25519: Buffer.from(cfg.watcherX25519).toString("hex"), watcher_epoch: cfg.watcherEpoch,
    secret: SECRET_STATUS[secret.status], secret_sealed_epoch: secret.sealedEpoch, live_stops: cfg.liveStops,
    admin_lamports: await chain.ion.connection.getBalance(admin.publicKey, "confirmed"),
  }, null, 2));
}

async function onboard() {
  await requireAdmin();
  const w = await http<{ last_hb: { x25519: string } | null }>("/watcher");
  const key = w.last_hb?.x25519;
  if (!key || !/^[0-9a-f]{64}$/i.test(key)) throw new Error("no enclave heartbeat at the relayer yet");
  const before = await chain.watcherState();
  const nonce = randomBytes(32).toString("hex");
  const att = await http<{ doc: string; store_secret?: StoreSecret }>("/attest", { nonce });
  const offer = before.secret === "empty" ? att.store_secret : undefined;
  if (before.secret === "empty" && !offer) throw new Error("the Secret is empty and the attested enclave offers no seed");
  if (before.secret === "pending") throw new Error("the Secret is pending (an aborted store_secret): run reset-secret first");
  // Throws unless: AWS chain and signature, PCR0 to PCR2 equal watcher/<PCRS_FILE>, our nonce, the
  // heartbeat's key as public_key, under 5 minutes old, and (seed case) user_data = the offer binding.
  const v = await verifyAttestation(att.doc, nonce, key, offer);
  const sha = createHash("sha256").update(Buffer.from(att.doc, "base64")).digest("hex");
  console.log(`attested ${key} (pcr0 ${v.pcr0.slice(0, 16)}..., ${PCRS_FILE}), document sha256 ${sha}`);
  if (before.x25519 !== key) {
    const sw = await chain.setWatcher(key, sha, v.pcr0);
    console.log(`set_watcher ${sw.sig}`);
  } else console.log(`set_watcher: the chain already names ${key}`);
  if (offer) {
    // The exact attested bytes, nothing else: the host relayed them and could have swapped them,
    // which the binding check above would have caught (security review I5).
    const st = await chain.storeSecret(offer.pubkey, offerNonce(offer), offer.cts);
    console.log(`store_secret callback ${st.callback_sig ?? "?"} (offer pubkey ${offer.pubkey}, document ${sha})`);
    await chain.flushClaims();
  }
  // The relayer (operator) seals the seed and every live stop to the new epoch on its own.
  for (let i = 0; i < 60; i++) {
    const h = await http<{ watcher: { attested: string | null }; secret: string }>("/health").catch(() => undefined);
    const st = await chain.watcherState();
    if (h?.watcher.attested === key && st.secret === "stored" && st.secretSealedEpoch === st.epoch) {
      console.log(`onboarded: epoch ${st.epoch}, seed sealed, ${st.liveStops} live stops`);
      return;
    }
    await sleep(5_000);
  }
  throw new Error("the relayer did not finish seal_secret and reseal within 5 minutes; check its log");
}

async function setRoles(newAdmin: string, operator: string) {
  await requireAdmin();
  const r = await chain.setRoles(new PublicKey(newAdmin), new PublicKey(operator));
  console.log(`set_roles ${r.sig}: admin ${newAdmin}, operator ${operator}`);
}

async function resetSecret() {
  // Every agent key derives from this seed: a reset revokes every approved agent (each user
  // approves the new trade key with Face ID again). A fresh seed is then stored through onboard.
  if (!rest.includes("--revokes-every-agent")) throw new Error("reset-secret needs --revokes-every-agent");
  await requireAdmin();
  const r = await chain.resetSecret();
  console.log(`reset_secret ${r.sig}`);
}

try {
  if (cmd === "status") await status();
  else if (cmd === "onboard") await onboard();
  else if (cmd === "set-roles" && rest.length >= 2) await setRoles(rest[0], rest[1]);
  else if (cmd === "reset-secret") await resetSecret();
  else throw new Error("usage: admin.ts status | onboard [--api URL] | set-roles <admin> <operator> | reset-secret --revokes-every-agent");
  process.exit(0);
} catch (e) {
  console.error(`admin ${cmd}: ${e instanceof Error ? e.message : String(e)}`);
  process.exit(1);
}
