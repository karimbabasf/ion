// What the phone does with a stop: encrypt the 8 StopData values to the MXE key with a fresh
// ephemeral X25519 key (ion.ts, the program agent's encoder) and send only ciphertexts.
import { randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import { encryptForMxe, stopValues, type StopData } from "../../relayer/src/ion.ts";

const DEPLOY = JSON.parse(readFileSync(new URL("../../program/deploy.json", import.meta.url), "utf8"));
export const MXE_PUB = Uint8Array.from(Buffer.from(DEPLOY.mxe_x25519, "hex"));
export const COIN_INDEX: Record<string, number> = Object.fromEntries(DEPLOY.coins.map((c: any) => [c.name, c.index]));

const hexOf = (b: number[] | Uint8Array) => Buffer.from(b).toString("hex");

export function newStopId(): string { return randomBytes(16).toString("hex"); }
export function newCancelKey(): bigint { return BigInt("0x" + randomBytes(16).toString("hex")); }

export function encryptStop(s: StopData): { pubkey: string; nonce: string; cts: string[] } {
  const e = encryptForMxe(stopValues(s), MXE_PUB);
  return { pubkey: hexOf(e.pub), nonce: e.nonce.toString(), cts: e.cts.map(hexOf) };
}

export function encryptCancel(cancelKey: bigint): { pubkey: string; nonce: string; ct: string } {
  const e = encryptForMxe([cancelKey], MXE_PUB);
  return { pubkey: hexOf(e.pub), nonce: e.nonce.toString(), ct: hexOf(e.cts[0]) };
}
