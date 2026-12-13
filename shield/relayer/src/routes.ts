// How an approved funding reaches the fresh Hyperliquid address. Two implementations of one
// interface: the production CCTP route and the testnet stand-in.
import { Keypair, PublicKey, type AccountMeta } from "@solana/web3.js";
import { Wallet } from "ethers";
import { cctpPdas, DOMAIN_HYPEREVM, fetchMaxFee, MESSAGE_TRANSMITTER_V2, TOKEN_MESSENGER_MINTER_V2 } from "./cctp.js";
import { keychain } from "./config.js";
import { usdSend } from "./hyperliquid.js";
import type { ShieldClient } from "./shield.js";

export type FundingOrder = { pool: PublicKey; batch: PublicKey; batchId: bigint; index: number; size: bigint; destination: string };
export type FundingReceipt = { route: string; solanaSig: string; hyperliquid?: unknown };

export interface FundingRoute {
  readonly name: string;
  /** True when a party other than the program decides where the money goes. */
  readonly custodial: boolean;
  fund(order: FundingOrder): Promise<FundingReceipt>;
}

/**
 * Production route: `release_cctp` burns the size from the vault through CCTP V2 to the HyperCore
 * forwarder, with the destination read from the batch account on chain. Circle's forwarder then
 * credits the destination's perp account on HyperCore.
 */
export class CctpRoute implements FundingRoute {
  readonly name = "cctp";
  readonly custodial = false;
  constructor(private readonly client: ShieldClient) {}

  async fund(o: FundingOrder): Promise<FundingReceipt> {
    const p = await this.client.fetchPool(o.pool);
    const pdas = cctpPdas(p.mint, DOMAIN_HYPEREVM);
    const denylist = PublicKey.findProgramAddressSync([Buffer.from("denylist_account"), o.pool.toBuffer()], TOKEN_MESSENGER_MINTER_V2)[0];
    const remaining: AccountMeta[] = [
      { pubkey: pdas.senderAuthority, isSigner: false, isWritable: false },
      { pubkey: denylist, isSigner: false, isWritable: false },
      { pubkey: pdas.messageTransmitter, isSigner: false, isWritable: true },
      { pubkey: pdas.tokenMessenger, isSigner: false, isWritable: false },
      { pubkey: pdas.remoteTokenMessenger, isSigner: false, isWritable: false },
      { pubkey: pdas.tokenMinter, isSigner: false, isWritable: false },
      { pubkey: pdas.localToken, isSigner: false, isWritable: true },
      { pubkey: MESSAGE_TRANSMITTER_V2, isSigner: false, isWritable: false },
      { pubkey: TOKEN_MESSENGER_MINTER_V2, isSigner: false, isWritable: false },
      { pubkey: pdas.tmmEventAuthority, isSigner: false, isWritable: false },
    ];
    const { maxFee } = await fetchMaxFee("testnet", o.size);
    const event = Keypair.generate();
    const sig = await this.client.program.methods
      .releaseCctp(o.index, new (await import("@anchor-lang/core")).default.BN(maxFee.toString()), Array.from(Buffer.from(o.destination.replace(/^0x/, ""), "hex")))
      .accountsPartial({
        payer: this.client.payer.publicKey,
        shieldPool: o.pool,
        batch: o.batch,
        vault: p.vault,
        mint: p.mint,
        messageSentEventData: event.publicKey,
      })
      .remainingAccounts(remaining)
      .signers([event])
      .rpc({ commitment: "confirmed" });
    return { route: this.name, solanaSig: sig };
  }
}

/**
 * TESTNET STAND-IN. CUSTODY SHORTCUT. MUST NOT SHIP.
 *
 * Used because Circle's devnet USDC faucet needs a human. `release_standin` moves the size from
 * the vault to the pool's mirror account, then this relayer pays the destination with `usdSend`
 * from a Hyperliquid testnet treasury key it holds (Keychain `ion-shield-hl-treasury`). Nothing on
 * chain forces that payment or its destination: whoever holds the treasury key can pay anyone.
 */
export class StandInRoute implements FundingRoute {
  readonly name = "standin-usdsend";
  readonly custodial = true;
  constructor(private readonly client: ShieldClient) {}

  treasury(): Wallet {
    return new Wallet(keychain("ion-shield-hl-treasury"));
  }

  async fund(o: FundingOrder): Promise<FundingReceipt> {
    const solanaSig = await this.client.releaseStandin(o.pool, o.batch, o.index);
    const amount = (Number(o.size) / 1e6).toString();
    const hyperliquid = await usdSend(this.treasury(), o.destination, amount);
    return { route: this.name, solanaSig, hyperliquid };
  }
}
