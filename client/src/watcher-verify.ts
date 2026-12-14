// Client-side checks of the watcher (the phone's job): the attestation and the attested
// trade-key address, through the watcher agent's verifier (watcher/verify/) and the PCRs pinned
// in watcher/pcrs.json. Reuses the relayer's attestation wrapper so both sides run one verifier.
import { verifyAttestation, watcherDir, type StoreSecret } from "../../relayer/src/attest.ts";
import { call } from "./relayer-api.ts";

/**
 * Checks a `POST /attest` answer. While the enclave offers its seed the answer also carries that
 * store_secret offer, and the document must bind exactly those bytes in user_data, the same check
 * the relayer runs before it stores a seed (security review I5).
 */
export async function verifyWatcherDoc(docB64: string, nonceHex: string, x25519: string, storeSecret?: StoreSecret): Promise<{ publicKey: string; pcr0: string }> {
  return verifyAttestation(docB64, nonceHex, x25519, storeSecret);
}

/** Asks the enclave for the trade-key address of `keyId` and checks its attestation binding. */
export async function requestTradeKey(watcherX25519: string, keyId: bigint): Promise<{ address: string }> {
  const dir = watcherDir();
  const tk = await import(new URL("verify/trade-key.ts", dir).href);
  const att = await import(new URL("verify/attestation.ts", dir).href);
  const watcherPub = Uint8Array.from(Buffer.from(watcherX25519, "hex"));
  const { request, challenge, shared } = tk.buildRequest(watcherPub, keyId);
  const resp = await call("POST", "/trade-key", { client_pub: request.client_pub, box_nonce: request.box_nonce, box: request.box });
  const address = tk.checkResponse(resp, { watcherPub, keyId, challenge, shared, pcrs: att.loadPcrs(new URL("pcrs.json", dir).pathname) });
  return { address };
}
