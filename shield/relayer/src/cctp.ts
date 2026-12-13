// Circle CCTP V2 between Solana (domain 5) and HyperCore through HyperEVM (domain 19).
// Solana to HyperCore: deposit_for_burn_with_hook with the CctpForwarder as mint recipient and caller.
// HyperCore to Solana: the Hyperliquid user-signed action sendToEvmWithData.
// Spec, sources and probe results: shield/CCTP.md.
import { createHash } from "node:crypto";
import { type AccountMeta, Keypair, PublicKey, SystemProgram, TransactionInstruction } from "@solana/web3.js";
import { AbiCoder, Signature, Wallet, concat, getAddress, keccak256, toUtf8Bytes } from "ethers";

export const MESSAGE_TRANSMITTER_V2 = new PublicKey("CCTPV2Sm4AdWt5296sk4P66VBZ7bEhcARwFaaS9YPbeC");
export const TOKEN_MESSENGER_MINTER_V2 = new PublicKey("CCTPV2vPZJS2u2BBsUoscuikbYjnpFmbFsvVuJdgUMQe");
export const TOKEN_PROGRAM_ID = new PublicKey("TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA");
export const ASSOCIATED_TOKEN_PROGRAM_ID = new PublicKey("ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL");

export const DOMAIN_SOLANA = 5;
export const DOMAIN_HYPEREVM = 19;
export const FINALITY_FAST = 1000;
export const FINALITY_STANDARD = 2000;
export const SPOT_DEX = 0xffffffff;

export const NETWORKS = {
  testnet: {
    solanaUsdcMint: new PublicKey("4zMMC9srt5Ri5X14GAgXhaHii3GnPAEERYPJgZJDncDU"),
    iris: "https://iris-api-sandbox.circle.com",
    hyperliquidApi: "https://api.hyperliquid-testnet.xyz",
    hyperliquidChain: "Testnet",
    signatureChainId: "0x66eee",
    hyperEvm: {
      chainId: 998,
      rpc: "https://rpc.hyperliquid-testnet.xyz/evm",
      cctpForwarder: "0x02e39ECb8368b41bF68FF99ff351aC9864e5E2a2",
      coreDepositWallet: "0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206",
      tokenMessengerV2: "0x8FE6B999Dc680CcFDD5Bf7EB0974218be2542DAA",
      messageTransmitterV2: "0xE737e5cEBEEBa77EFE34D4aa090756590b1CE275",
    },
  },
  // Data only: nothing in Ion sends on mainnet yet.
  mainnet: {
    solanaUsdcMint: new PublicKey("EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v"),
    iris: "https://iris-api.circle.com",
    hyperliquidApi: "https://api.hyperliquid.xyz",
    hyperliquidChain: "Mainnet",
    signatureChainId: "0xa4b1",
    hyperEvm: {
      chainId: 999,
      rpc: "https://rpc.hyperliquid.xyz/evm",
      cctpForwarder: "0xb21D281DEdb17AE5B501F6AA8256fe38C4e45757",
      coreDepositWallet: "0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24",
      tokenMessengerV2: "0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d",
      messageTransmitterV2: "0x81D40F21F12A8F0E3252Bccb954D722d4c464B64",
    },
  },
} as const;
export type Network = keyof typeof NETWORKS;

const anchorDisc = (name: string) => createHash("sha256").update(`global:${name}`).digest().subarray(0, 8);
export const DEPOSIT_FOR_BURN_WITH_HOOK_DISCRIMINATOR = anchorDisc("deposit_for_burn_with_hook"); // 6ff53e83cc6cdf9b
export const RECEIVE_MESSAGE_DISCRIMINATOR = anchorDisc("receive_message"); // 26907fe11fe1ee19

const pda = (seeds: (string | Buffer | PublicKey)[], program: PublicKey) =>
  PublicKey.findProgramAddressSync(
    seeds.map((s) => (typeof s === "string" ? Buffer.from(s) : s instanceof PublicKey ? s.toBuffer() : s)),
    program,
  )[0];

/** A 20-byte EVM address as the 32-byte left-padded Pubkey CCTP uses on Solana. */
export function evmAddressToPubkey(address: string): PublicKey {
  const hex = getAddress(address).slice(2);
  return new PublicKey(Buffer.concat([Buffer.alloc(12), Buffer.from(hex, "hex")]));
}

export function usdcAta(owner: PublicKey, mint: PublicKey): PublicKey {
  return pda([owner, TOKEN_PROGRAM_ID, mint], ASSOCIATED_TOKEN_PROGRAM_ID);
}

export function createAtaIdempotentIx(payer: PublicKey, owner: PublicKey, mint: PublicKey): TransactionInstruction {
  return new TransactionInstruction({
    programId: ASSOCIATED_TOKEN_PROGRAM_ID,
    keys: [
      { pubkey: payer, isSigner: true, isWritable: true },
      { pubkey: usdcAta(owner, mint), isSigner: false, isWritable: true },
      { pubkey: owner, isSigner: false, isWritable: false },
      { pubkey: mint, isSigner: false, isWritable: false },
      { pubkey: SystemProgram.programId, isSigner: false, isWritable: false },
      { pubkey: TOKEN_PROGRAM_ID, isSigner: false, isWritable: false },
    ],
    data: Buffer.from([1]),
  });
}

/** CCTP PDAs. Domain seeds are the decimal domain as ASCII ("19"), as the program derives them. */
export function cctpPdas(mint: PublicKey, remoteDomain: number) {
  const tmm = TOKEN_MESSENGER_MINTER_V2;
  const mt = MESSAGE_TRANSMITTER_V2;
  return {
    messageTransmitter: pda(["message_transmitter"], mt),
    tokenMessenger: pda(["token_messenger"], tmm),
    tokenMinter: pda(["token_minter"], tmm),
    senderAuthority: pda(["sender_authority"], tmm),
    localToken: pda(["local_token", mint], tmm),
    remoteTokenMessenger: pda(["remote_token_messenger", String(remoteDomain)], tmm),
    custody: pda(["custody", mint], tmm),
    tmmEventAuthority: pda(["__event_authority"], tmm),
    mtEventAuthority: pda(["__event_authority"], mt),
    mtAuthorityForTmm: pda(["message_transmitter_authority", tmm], mt),
  };
}

const meta = (pubkey: PublicKey, isSigner: boolean, isWritable: boolean): AccountMeta => ({ pubkey, isSigner, isWritable });

/** Accounts of deposit_for_burn_with_hook (and deposit_for_burn) in program order, for a CPI or a client ix. */
export function cctpBurnAccounts(a: {
  owner: PublicKey;
  eventRentPayer: PublicKey;
  burnTokenAccount: PublicKey;
  mint: PublicKey;
  destinationDomain: number;
  messageSentEventData: PublicKey;
}): AccountMeta[] {
  const p = cctpPdas(a.mint, a.destinationDomain);
  return [
    meta(a.owner, true, false),
    meta(a.eventRentPayer, true, true),
    meta(p.senderAuthority, false, false),
    meta(a.burnTokenAccount, false, true),
    meta(pda(["denylist_account", a.owner], TOKEN_MESSENGER_MINTER_V2), false, false),
    meta(p.messageTransmitter, false, true),
    meta(p.tokenMessenger, false, false),
    meta(p.remoteTokenMessenger, false, false),
    meta(p.tokenMinter, false, false),
    meta(p.localToken, false, true),
    meta(a.mint, false, true),
    meta(a.messageSentEventData, true, true),
    meta(MESSAGE_TRANSMITTER_V2, false, false),
    meta(TOKEN_MESSENGER_MINTER_V2, false, false),
    meta(TOKEN_PROGRAM_ID, false, false),
    meta(SystemProgram.programId, false, false),
    meta(p.tmmEventAuthority, false, false),
    meta(TOKEN_MESSENGER_MINTER_V2, false, false),
  ];
}

const u32le = (n: number) => {
  const b = Buffer.alloc(4);
  b.writeUInt32LE(n);
  return b;
};
const u64le = (n: bigint) => {
  const b = Buffer.alloc(8);
  b.writeBigUInt64LE(n);
  return b;
};

export function encodeDepositForBurnWithHookParams(p: {
  amount: bigint;
  destinationDomain: number;
  mintRecipient: PublicKey;
  destinationCaller: PublicKey;
  maxFee: bigint;
  minFinalityThreshold: number;
  hookData: Buffer;
}): Buffer {
  return Buffer.concat([
    DEPOSIT_FOR_BURN_WITH_HOOK_DISCRIMINATOR,
    u64le(p.amount),
    u32le(p.destinationDomain),
    p.mintRecipient.toBuffer(),
    p.destinationCaller.toBuffer(),
    u64le(p.maxFee),
    u32le(p.minFinalityThreshold),
    u32le(p.hookData.length),
    p.hookData,
  ]);
}

/**
 * deposit_for_burn_with_hook for an owner that signs. `messageSentEventData` must also sign the
 * transaction (a fresh Keypair per burn); `payer` pays its rent.
 */
export function depositForBurnWithHookIx(p: {
  owner: PublicKey;
  payer: PublicKey;
  burnTokenAccount: PublicKey;
  mint: PublicKey;
  amount: bigint;
  destinationDomain: number;
  mintRecipient: PublicKey;
  destinationCaller: PublicKey;
  maxFee: bigint;
  minFinalityThreshold: number;
  hookData: Buffer;
  messageSentEventData: Keypair | PublicKey;
}): TransactionInstruction {
  const eventKey = p.messageSentEventData instanceof Keypair ? p.messageSentEventData.publicKey : p.messageSentEventData;
  return new TransactionInstruction({
    programId: TOKEN_MESSENGER_MINTER_V2,
    keys: cctpBurnAccounts({
      owner: p.owner,
      eventRentPayer: p.payer,
      burnTokenAccount: p.burnTokenAccount,
      mint: p.mint,
      destinationDomain: p.destinationDomain,
      messageSentEventData: eventKey,
    }),
    data: encodeDepositForBurnWithHookParams(p),
  });
}

const FORWARD_MAGIC = (() => {
  const b = Buffer.alloc(24);
  b.write("cctp-forward", "ascii");
  return b;
})();

/** CctpForwarder hook data for Solana to HyperCore: magic, version 0, length 24, recipient, dex. */
export function hyperCoreHookData(recipient: string, dex: "perp" | "spot"): Buffer {
  const head = Buffer.alloc(8);
  head.writeUInt32BE(0, 0);
  head.writeUInt32BE(24, 4);
  const dexId = Buffer.alloc(4);
  dexId.writeUInt32BE(dex === "spot" ? SPOT_DEX : 0);
  return Buffer.concat([FORWARD_MAGIC, head, Buffer.from(getAddress(recipient).slice(2), "hex"), dexId]);
}

/** createATA hook data for HyperCore to Solana: magic, 0x01, ATA owner. */
export function createAtaHookData(ataOwner: PublicKey): Buffer {
  return Buffer.concat([FORWARD_MAGIC, Buffer.from([1]), ataOwner.toBuffer()]);
}

/** Fast-transfer max_fee for Solana to HyperCore: protocol fee plus 20 percent, plus the high forward fee. */
export async function fetchMaxFee(network: Network, amount: bigint): Promise<{ maxFee: bigint; bps: number; forwardFeeHigh: bigint }> {
  const url = `${NETWORKS[network].iris}/v2/burn/USDC/fees/${DOMAIN_SOLANA}/${DOMAIN_HYPEREVM}?forward=true&hyperCoreDeposit=true`;
  const fees = (await (await fetch(url)).json()) as { finalityThreshold: number; minimumFee: number; forwardFee: { high: number } }[];
  const fast = fees.find((f) => f.finalityThreshold === FINALITY_FAST);
  if (!fast) throw new Error(`no fast fee entry from ${url}`);
  const protocol = (amount * BigInt(Math.round(fast.minimumFee * 100)) + 999_999n) / 1_000_000n;
  const forwardFeeHigh = BigInt(fast.forwardFee.high);
  return { maxFee: (protocol * 120n + 99n) / 100n + forwardFeeHigh, bps: fast.minimumFee, forwardFeeHigh };
}

export type IrisMessage = {
  message: string;
  attestation: string;
  eventNonce: string;
  status: string;
  decodedMessage?: unknown;
  [k: string]: unknown;
};

/** Poll Iris until the message for a source transaction is attested. Returns the first message. */
export async function fetchAttestation(
  sourceDomain: number,
  txHash: string,
  opts: { network?: Network; timeoutMs?: number; intervalMs?: number } = {},
): Promise<IrisMessage> {
  const base = NETWORKS[opts.network ?? "testnet"].iris;
  const url = `${base}/v2/messages/${sourceDomain}?transactionHash=${txHash}`;
  const deadline = Date.now() + (opts.timeoutMs ?? 20 * 60_000);
  let wait = opts.intervalMs ?? 2_000;
  for (;;) {
    const res = await fetch(url);
    if (res.status === 429) wait = Math.min(wait * 2, 30_000);
    else if (res.ok) {
      const body = (await res.json()) as { messages?: IrisMessage[] };
      const m = body.messages?.[0];
      if (m && m.status === "complete" && m.attestation && m.attestation !== "PENDING") return m;
    } else if (res.status !== 404) {
      throw new Error(`iris ${res.status}: ${await res.text()}`);
    }
    if (Date.now() > deadline) throw new Error(`no attestation for ${txHash} on domain ${sourceDomain} before timeout`);
    await new Promise((r) => setTimeout(r, wait));
  }
}

/**
 * receive_message on Solana for a burn whose mint recipient is a Solana token account (which must exist).
 * Only needed when nobody else relays; the forwarding service normally does.
 */
export function receiveMessageIx(p: {
  payer: PublicKey;
  caller: PublicKey;
  message: Buffer;
  attestation: Buffer;
  mint: PublicKey;
  feeRecipient: PublicKey;
}): TransactionInstruction {
  const sourceDomain = p.message.readUInt32BE(4);
  const nonce = p.message.subarray(12, 44);
  const body = p.message.subarray(148);
  const burnToken = body.subarray(4, 36);
  const recipientTokenAccount = new PublicKey(body.subarray(36, 68));
  const x = cctpPdas(p.mint, sourceDomain);
  const tmm = TOKEN_MESSENGER_MINTER_V2;
  const keys = [
    meta(p.payer, true, true),
    meta(p.caller, true, false),
    meta(x.mtAuthorityForTmm, false, false),
    meta(x.messageTransmitter, false, false),
    meta(pda(["used_nonce", nonce], MESSAGE_TRANSMITTER_V2), false, true),
    meta(tmm, false, false),
    meta(SystemProgram.programId, false, false),
    meta(x.mtEventAuthority, false, false),
    meta(MESSAGE_TRANSMITTER_V2, false, false),
    meta(x.tokenMessenger, false, false),
    meta(x.remoteTokenMessenger, false, false),
    meta(x.tokenMinter, false, true),
    meta(x.localToken, false, true),
    meta(pda(["token_pair", String(sourceDomain), burnToken], tmm), false, false),
    meta(usdcAta(p.feeRecipient, p.mint), false, true),
    meta(recipientTokenAccount, false, true),
    meta(x.custody, false, true),
    meta(TOKEN_PROGRAM_ID, false, false),
    meta(x.tmmEventAuthority, false, false),
    meta(tmm, false, false),
  ];
  const data = Buffer.concat([
    RECEIVE_MESSAGE_DISCRIMINATOR,
    u32le(p.message.length),
    p.message,
    u32le(p.attestation.length),
    p.attestation,
  ]);
  return new TransactionInstruction({ programId: MESSAGE_TRANSMITTER_V2, keys, data });
}

// Hyperliquid user-signed action. The EIP-712 digest is built by hand because the type name has a colon.
const abi = AbiCoder.defaultAbiCoder();
const h = (s: string) => keccak256(toUtf8Bytes(s));
const SEND_TO_EVM_WITH_DATA_TYPE = h(
  "HyperliquidTransaction:SendToEvmWithData(string hyperliquidChain,string token,string amount,string sourceDex,string destinationRecipient,string addressEncoding,uint32 destinationChainId,uint64 gasLimit,bytes data,uint64 nonce)",
);
const hyperliquidDomain = (chainId: number) =>
  keccak256(
    abi.encode(
      ["bytes32", "bytes32", "bytes32", "uint256", "address"],
      [
        h("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
        h("HyperliquidSignTransaction"),
        h("1"),
        chainId,
        "0x0000000000000000000000000000000000000000",
      ],
    ),
  );

/**
 * Build and sign sendToEvmWithData moving USDC from HyperCore to a Solana USDC ATA.
 * Returns the /exchange request body. Must be signed by the account key, never an agent key.
 */
export function sendToEvmWithDataAction(p: {
  wallet: Wallet;
  amount: string;
  ataOwner: PublicKey;
  network?: Network;
  mint?: PublicKey;
  sourceDex?: "" | "spot";
  gasLimit?: number;
  nonce?: number;
}) {
  const net = NETWORKS[p.network ?? "testnet"];
  if (!/^\d+(\.\d{1,6})?$/.test(p.amount)) throw new Error(`bad amount ${p.amount}`);
  const nonce = p.nonce ?? Date.now();
  const action = {
    type: "sendToEvmWithData",
    hyperliquidChain: net.hyperliquidChain as string,
    signatureChainId: net.signatureChainId as string,
    token: "USDC",
    amount: p.amount,
    sourceDex: p.sourceDex ?? "",
    destinationRecipient: usdcAta(p.ataOwner, p.mint ?? net.solanaUsdcMint).toBase58(),
    addressEncoding: "base58",
    destinationChainId: DOMAIN_SOLANA,
    gasLimit: p.gasLimit ?? 200_000,
    data: "0x" + createAtaHookData(p.ataOwner).toString("hex"),
    nonce,
  };
  const struct = keccak256(
    abi.encode(
      ["bytes32", "bytes32", "bytes32", "bytes32", "bytes32", "bytes32", "bytes32", "uint32", "uint64", "bytes32", "uint64"],
      [
        SEND_TO_EVM_WITH_DATA_TYPE,
        h(action.hyperliquidChain),
        h(action.token),
        h(action.amount),
        h(action.sourceDex),
        h(action.destinationRecipient),
        h(action.addressEncoding),
        action.destinationChainId,
        action.gasLimit,
        keccak256(action.data),
        nonce,
      ],
    ),
  );
  const digest = keccak256(concat(["0x1901", hyperliquidDomain(Number(BigInt(action.signatureChainId))), struct]));
  const sig = Signature.from(p.wallet.signingKey.sign(digest));
  return { action, nonce, signature: { r: sig.r, s: sig.s, v: sig.v } };
}
