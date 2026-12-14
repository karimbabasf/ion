// Ion Shield: a USDC pool whose balance sheet is encrypted in Arcium. Design and threat model:
// docs/shield.md. Credits (deposits, returns) go into an append-only inbox that names the slot
// it pays only in encrypted form; slots read the inbox through MPC. Fundings leave in set sizes
// and in time-window batches.
use anchor_lang::prelude::*;
use anchor_spl::token::{self, Mint, Token, TokenAccount};
use arcium_anchor::prelude::*;
use arcium_client::idl::arcium::types::{CallbackAccount, CircuitSource, OffChainCircuitSource};
use arcium_macros::circuit_hash;

mod cctp;

#[cfg(not(feature = "mainnet"))]
declare_id!("CGARbtNupMSdeCGT1qvULvRcaxmRqZPikhY9H6y6MHDY");
#[cfg(feature = "mainnet")]
declare_id!("8e3gX4foSEe8nz3N3TCPU5h6dU2RqDZUyr9yhoPWpooc");

/// The only mint a mainnet pool may hold: Circle's USDC on Solana.
#[cfg(feature = "mainnet")]
pub const USDC_MINT: Pubkey = pubkey!("EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v");

const COMP_DEF_OFFSET_DEPOSIT_CREDIT: u32 = comp_def_offset("deposit_credit");
const COMP_DEF_OFFSET_CLOSE_CREDIT: u32 = comp_def_offset("close_credit");
const COMP_DEF_OFFSET_ABSORB: u32 = comp_def_offset("absorb");
const COMP_DEF_OFFSET_FUND_REQUEST: u32 = comp_def_offset("fund_request");
const COMP_DEF_OFFSET_WITHDRAW: u32 = comp_def_offset("withdraw");

/// Inbox entries one computation reads. Must match `W` in encrypted-ixs.
pub const WINDOW: usize = 8;
pub const INBOX_CAPACITY: usize = 512;
pub const BATCH_CAPACITY: usize = 16;
/// About 10 minutes of Solana slots. A computation still pending after this can be cancelled
/// by anyone, which unlocks its slot and refunds what it held.
pub const STALE_SLOTS: u64 = 1_500;
/// Smallest credit (1 USDC at 6 decimals); keeps dust out of the inbox.
pub const MIN_CREDIT: u64 = 1_000_000;

pub const ROUTE_STANDIN: u8 = 0;
pub const ROUTE_CCTP: u8 = 1;

pub const OP_DEPOSIT: u8 = 0;
pub const OP_CLOSE: u8 = 1;
pub const OP_ABSORB: u8 = 2;
pub const OP_FUND: u8 = 3;
pub const OP_WITHDRAW: u8 = 4;

pub const STATE_PENDING: u8 = 0;
pub const STATE_DONE: u8 = 1;
pub const STATE_FAILED: u8 = 2;
pub const STATE_CANCELLED: u8 = 3;

pub const FUNDING_APPROVED: u8 = 1;
pub const FUNDING_RELEASED: u8 = 2;
/// Paid back to a Solana account by its destination through `reclaim_funding`.
pub const FUNDING_RECLAIMED: u8 = 3;
/// Windows after a batch's own window during which only a release can spend its fundings; after
/// that, the destination of a funding nobody released can reclaim it (300 s windows: 50 minutes).
pub const RECLAIM_WINDOWS: u64 = 10;
/// Windows after a batch's own window during which only the pool's operator may `release_cctp`
/// (it picks the fee from Circle's fee API, inside the pool's bounds); after that anyone may, at
/// exactly the fee cap.
pub const RELEASE_GRACE_WINDOWS: u64 = 1;

/// Circle's forwarding-service fee for a HyperCore deposit (0.20 USDC, Circle docs, 2026-12-14).
/// Circle forwards nothing below it, so no pool may set a lower fee floor.
pub const MIN_FORWARD_FEE: u64 = 200_000;
/// Default forwarding part of the fee floor. Iris mainnet quote for Solana to HyperCore
/// (`/v2/burn/USDC/fees/5/19?forward=true&hyperCoreDeposit=true`, 2026-12-14T01:25Z): forwardFee
/// low 225,608, med 236,808, high 248,007. 250,000 sits 11% over low and just over high.
pub const DEFAULT_FORWARD_FEE_FLOOR: u64 = 250_000;
/// Default Fast Transfer fee (Iris `minimumFee` for finality 1000 on the same date).
pub const DEFAULT_FAST_FEE_BPS: u16 = 1;
/// A release may carry at most this many times its fee floor, and never more than 1% of the size.
pub const FEE_CAP_MULTIPLE: u64 = 4;

/// Native secp256k1 signature-verify program (Ethereum-style addresses).
pub const SECP256K1_PROGRAM_ID: Pubkey = pubkey!("KeccakSecp256k11111111111111111111111111111");
/// Prefix of the message a funded Hyperliquid address signs to attribute its return.
pub const RETURN_DOMAIN: &[u8] = b"ion-shield close_credit v1";
/// Prefix of the message a funded address signs to take back a funding nobody released.
pub const RECLAIM_DOMAIN: &[u8] = b"ion-shield reclaim_funding v1";

#[arcium_program]
pub mod ion_shield {
    use super::*;

    /// Creates the pool for one USDC mint. `route` picks how fundings leave: the CCTP burn
    /// (production) or the testnet stand-in (vault to mirror, the relayer pays on Hyperliquid).
    pub fn init_pool(
        ctx: Context<InitPool>,
        sizes: [u64; 3],
        batch_interval: i64,
        route: u8,
        operator: Pubkey,
    ) -> Result<()> {
        require!(ctx.accounts.mint.decimals == 6, ShieldError::BadMint);
        require!(
            sizes[0] >= MIN_CREDIT && sizes[0] < sizes[1] && sizes[1] < sizes[2],
            ShieldError::BadConfig
        );
        require!(batch_interval > 0, ShieldError::BadConfig);
        require!(route == ROUTE_STANDIN || route == ROUTE_CCTP, ShieldError::BadConfig);
        // Mainnet has no stand-in route and holds only Circle USDC.
        #[cfg(feature = "mainnet")]
        {
            require!(route == ROUTE_CCTP, ShieldError::WrongRoute);
            require_keys_eq!(ctx.accounts.mint.key(), USDC_MINT, ShieldError::BadMint);
        }
        let pool = &mut ctx.accounts.shield_pool;
        pool.authority = ctx.accounts.authority.key();
        pool.mint = ctx.accounts.mint.key();
        pool.vault = ctx.accounts.vault.key();
        #[cfg(not(feature = "mainnet"))]
        {
            pool.mirror = ctx.accounts.mirror.key();
        }
        pool.inbox = ctx.accounts.inbox.key();
        pool.sizes = sizes;
        pool.batch_interval = batch_interval;
        pool.route = route;
        pool.bump = ctx.bumps.shield_pool;
        let roles = &mut ctx.accounts.roles;
        roles.operator = operator;
        roles.forward_fee_floor = DEFAULT_FORWARD_FEE_FLOOR;
        roles.fast_fee_bps = DEFAULT_FAST_FEE_BPS;
        roles.bump = ctx.bumps.roles;
        require!(route != ROUTE_CCTP || fees_fit(roles, sizes[0]), ShieldError::BadConfig);
        let mut inbox = ctx.accounts.inbox.load_init()?;
        inbox.pool = ctx.accounts.shield_pool.key();
        Ok(())
    }

    /// Sets the operator (the online key that may release CCTP fundings during the grace window)
    /// and the CCTP fee bounds. Pool authority only; a rare, offline action. No fund path needs it:
    /// releases open to anyone after the grace window and reclaims need only the funded address.
    pub fn set_roles(
        ctx: Context<SetRoles>,
        operator: Pubkey,
        forward_fee_floor: u64,
        fast_fee_bps: u16,
    ) -> Result<()> {
        require!(forward_fee_floor >= MIN_FORWARD_FEE, ShieldError::BadConfig);
        let roles = &mut ctx.accounts.roles;
        roles.operator = operator;
        roles.forward_fee_floor = forward_fee_floor;
        roles.fast_fee_bps = fast_fee_bps;
        require!(fees_fit(roles, ctx.accounts.shield_pool.sizes[0]), ShieldError::BadConfig);
        emit!(RolesEvent { operator, forward_fee_floor, fast_fee_bps });
        Ok(())
    }

    /// Compliance hook: a denied address cannot deposit. The relayer also screens off chain.
    pub fn deny(_ctx: Context<Deny>, address: Pubkey) -> Result<()> {
        emit!(DenyEvent { address, denied: true });
        Ok(())
    }

    pub fn allow(_ctx: Context<Allow>, address: Pubkey) -> Result<()> {
        emit!(DenyEvent { address, denied: false });
        Ok(())
    }

    /// Opens a balance slot. `zero_ct` must encrypt 0 under `view_key`; it is ignored by every
    /// circuit until the first computation writes the slot (`fresh`), so a forged value is
    /// harmless. `cursor` is the first inbox entry the slot reads.
    pub fn open_slot(
        ctx: Context<OpenSlot>,
        slot_id: u128,
        view_key: [u8; 32],
        nonce: u128,
        zero_ct: [u8; 32],
        cursor: u32,
    ) -> Result<()> {
        let count = ctx.accounts.inbox.load()?.count;
        require!(cursor <= count, ShieldError::BadCursor);
        let slot = &mut ctx.accounts.slot;
        slot.pool = ctx.accounts.shield_pool.key();
        slot.slot_id = slot_id;
        slot.owner = ctx.accounts.owner.key();
        slot.view_key = view_key;
        slot.nonce = nonce;
        slot.balance_ct = zero_ct;
        slot.cursor = cursor;
        slot.fresh = true;
        slot.bump = ctx.bumps.slot;
        Ok(())
    }

    /// Takes the depositor's USDC into the vault and queues `deposit_credit`, which adds an
    /// inbox entry naming the owner's slot only in encrypted form. No slot account appears here.
    pub fn deposit(
        ctx: Context<Deposit>,
        computation_offset: u64,
        amount: u64,
        pubkey: [u8; 32],
        nonce: u128,
        slot_ct: [u8; 32],
    ) -> Result<()> {
        require!(amount >= MIN_CREDIT, ShieldError::TooSmall);
        require!(ctx.accounts.denied.data_is_empty(), ShieldError::Denied);
        reserve_inbox(&ctx.accounts.inbox)?;
        token::transfer(
            CpiContext::new(
                ctx.accounts.token_program.key(),
                token::Transfer {
                    from: ctx.accounts.depositor_token.to_account_info(),
                    to: ctx.accounts.vault.to_account_info(),
                    authority: ctx.accounts.depositor.to_account_info(),
                },
            ),
            amount,
        )?;
        let pool = &mut ctx.accounts.shield_pool;
        pool.backed = pool.backed.checked_add(amount).ok_or(ShieldError::Overflow)?;
        pool.deposits = pool.deposits.checked_add(amount).ok_or(ShieldError::Overflow)?;

        let op = &mut ctx.accounts.op;
        op.kind = OP_DEPOSIT;
        op.pool = pool.key();
        op.payer = ctx.accounts.payer.key();
        op.amount = amount;
        op.refund_to = ctx.accounts.depositor_token.key();
        op.created_at = Clock::get()?.slot;
        op.bump = ctx.bumps.op;

        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let args = ArgBuilder::new()
            .x25519_pubkey(pubkey)
            .plaintext_u128(nonce)
            .encrypted_u128(slot_ct)
            .build();
        let accounts = [
            writable(ctx.accounts.op.key()),
            writable(ctx.accounts.inbox.key()),
            writable(ctx.accounts.shield_pool.key()),
            writable(ctx.accounts.vault.key()),
            writable(ctx.accounts.depositor_token.key()),
            readonly(ctx.accounts.token_program.key()),
        ];
        queue_computation(
            ctx.accounts,
            computation_offset,
            args,
            vec![DepositCreditCallback::callback_ix(
                computation_offset,
                &ctx.accounts.mxe_account,
                &accounts,
            )?],
            1,
            0,
            0,
        )?;
        Ok(())
    }

    #[arcium_callback(encrypted_ix = "deposit_credit")]
    pub fn deposit_credit_callback(
        mut ctx: Context<DepositCreditCallback>,
        output: SignedComputationOutputs<DepositCreditOutput>,
    ) -> Result<()> {
        if ctx.accounts.op.state != STATE_PENDING {
            return Ok(());
        }
        let result = verified(output, &ctx.accounts.cluster_account, &ctx.accounts.computation_account)?
            .map(|DepositCreditOutput { field_0 }| (field_0.nonce, field_0.ciphertexts[0]));
        let a = &mut ctx.accounts;
        finish_credit(
            result,
            &mut a.op,
            &a.inbox,
            &mut a.shield_pool,
            &a.vault,
            &a.refund_to,
            &a.token_program,
        )
    }

    /// Credits USDC that came back from funded address `destination` (D) to an encrypted owner.
    /// The USDC must already sit in D's return account, a token account owned by D's `Funded` PDA:
    /// CCTP mints returns there (production), `attest_return` moves them there (stand-in). D signs
    /// the exact credit (pool, amount, encrypted owner) with its Hyperliquid key in a secp256k1
    /// instruction right before this one, and exactly `amount` moves from D's return account into
    /// the vault. Anyone may submit it: no party can credit USDC that did not reach D's account,
    /// credit another address's return, or pick the owner D signed. The receipt PDA (seeded by the
    /// ciphertext nonce) stops a signed credit from being used twice.
    pub fn close_credit(
        ctx: Context<CloseCredit>,
        computation_offset: u64,
        amount: u64,
        pubkey: [u8; 32],
        nonce: u128,
        slot_ct: [u8; 32],
        destination: [u8; 20],
    ) -> Result<()> {
        require!(amount >= MIN_CREDIT, ShieldError::TooSmall);
        let message = return_message(&ctx.accounts.shield_pool.key(), amount, &pubkey, nonce, &slot_ct);
        check_eth_signature(&ctx.accounts.instructions_sysvar, &destination, &message)?;
        require!(ctx.accounts.return_token.amount >= amount, ShieldError::NothingToCredit);
        reserve_inbox(&ctx.accounts.inbox)?;
        let pool_key = ctx.accounts.shield_pool.key();
        let bump = [ctx.accounts.funded.bump];
        let seeds: &[&[u8]] = &[b"funded", pool_key.as_ref(), destination.as_ref(), &bump];
        token::transfer(
            CpiContext::new_with_signer(
                ctx.accounts.token_program.key(),
                token::Transfer {
                    from: ctx.accounts.return_token.to_account_info(),
                    to: ctx.accounts.vault.to_account_info(),
                    authority: ctx.accounts.funded.to_account_info(),
                },
                &[seeds],
            ),
            amount,
        )?;
        let pool = &mut ctx.accounts.shield_pool;
        pool.backed = pool.backed.checked_add(amount).ok_or(ShieldError::Overflow)?;
        pool.returns = pool.returns.checked_add(amount).ok_or(ShieldError::Overflow)?;

        let op = &mut ctx.accounts.op;
        op.kind = OP_CLOSE;
        op.pool = pool.key();
        op.payer = ctx.accounts.payer.key();
        op.amount = amount;
        // A failed or cancelled credit goes back to D's return account, where D can credit it again.
        op.refund_to = ctx.accounts.return_token.key();
        op.destination = destination;
        op.created_at = Clock::get()?.slot;
        op.bump = ctx.bumps.op;

        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let args = ArgBuilder::new()
            .x25519_pubkey(pubkey)
            .plaintext_u128(nonce)
            .encrypted_u128(slot_ct)
            .build();
        let accounts = [
            writable(ctx.accounts.op.key()),
            writable(ctx.accounts.inbox.key()),
            writable(ctx.accounts.shield_pool.key()),
            writable(ctx.accounts.vault.key()),
            writable(ctx.accounts.return_token.key()),
            readonly(ctx.accounts.token_program.key()),
        ];
        queue_computation(
            ctx.accounts,
            computation_offset,
            args,
            vec![CloseCreditCallback::callback_ix(
                computation_offset,
                &ctx.accounts.mxe_account,
                &accounts,
            )?],
            1,
            0,
            0,
        )?;
        Ok(())
    }

    /// TESTNET STAND-IN, compiled out of the mainnet build: the pool authority vouches that funded address
    /// `destination` sent `amount` back to the pool treasury on Hyperliquid, and moves that much
    /// from the mirror into the address's return account, where `close_credit` (signed by the
    /// address) can credit it. The authority still decides stand-in amounts (custodial, like the
    /// treasury key); on the CCTP route returns are minted into the return account and this
    /// instruction is refused.
    #[cfg(not(feature = "mainnet"))]
    pub fn attest_return(ctx: Context<AttestReturn>, destination: [u8; 20], amount: u64) -> Result<()> {
        require!(ctx.accounts.shield_pool.route == ROUTE_STANDIN, ShieldError::WrongRoute);
        require!(amount >= MIN_CREDIT, ShieldError::TooSmall);
        let a = &ctx.accounts;
        pool_transfer(&a.token_program, &a.mirror, &a.return_token, &a.shield_pool, amount)?;
        emit!(ReturnEvent { destination, amount });
        Ok(())
    }

    #[arcium_callback(encrypted_ix = "close_credit")]
    pub fn close_credit_callback(
        mut ctx: Context<CloseCreditCallback>,
        output: SignedComputationOutputs<CloseCreditOutput>,
    ) -> Result<()> {
        if ctx.accounts.op.state != STATE_PENDING {
            return Ok(());
        }
        let result = verified(output, &ctx.accounts.cluster_account, &ctx.accounts.computation_account)?
            .map(|CloseCreditOutput { field_0 }| (field_0.nonce, field_0.ciphertexts[0]));
        let a = &mut ctx.accounts;
        finish_credit(
            result,
            &mut a.op,
            &a.inbox,
            &mut a.shield_pool,
            &a.vault,
            &a.refund_to,
            &a.token_program,
        )
    }

    /// Reads the next inbox window into the slot's encrypted balance.
    pub fn absorb(ctx: Context<Absorb>, computation_offset: u64) -> Result<()> {
        let (window, valid) = read_window(&ctx.accounts.inbox, &ctx.accounts.slot)?;
        require!(valid > 0, ShieldError::NothingToAbsorb);
        let slot = &mut ctx.accounts.slot;
        let args = slot_args(slot, &window, valid).build();
        lock_slot(slot)?;
        let op = &mut ctx.accounts.op;
        op.kind = OP_ABSORB;
        op.pool = ctx.accounts.shield_pool.key();
        op.payer = ctx.accounts.payer.key();
        op.slot = slot.key();
        op.version = slot.version;
        op.valid = valid;
        op.created_at = slot.busy_since;
        op.bump = ctx.bumps.op;

        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let accounts = [writable(ctx.accounts.op.key()), writable(ctx.accounts.slot.key())];
        queue_computation(
            ctx.accounts,
            computation_offset,
            args,
            vec![AbsorbCallback::callback_ix(
                computation_offset,
                &ctx.accounts.mxe_account,
                &accounts,
            )?],
            1,
            0,
            0,
        )?;
        Ok(())
    }

    #[arcium_callback(encrypted_ix = "absorb")]
    pub fn absorb_callback(
        mut ctx: Context<AbsorbCallback>,
        output: SignedComputationOutputs<AbsorbOutput>,
    ) -> Result<()> {
        if !callback_applies(&ctx.accounts.op, &ctx.accounts.slot) {
            return Ok(());
        }
        let result = verified(output, &ctx.accounts.cluster_account, &ctx.accounts.computation_account)?
            .map(|AbsorbOutput { field_0 }| (field_0.nonce, field_0.ciphertexts[0]));
        let a = &mut ctx.accounts;
        finish_slot(result, &mut a.op, &mut a.slot);
        emit!(SlotEvent { slot: a.slot.key(), kind: OP_ABSORB, ok: result.is_some(), approved: false });
        Ok(())
    }

    /// Asks the pool to fund `destination` (a Hyperliquid address) with one set size. The
    /// circuit reads one inbox window, checks the balance covers the size and debits it; only
    /// "approved" comes out. Approved requests wait in the batch for their window to close.
    pub fn fund_request(
        ctx: Context<FundRequest>,
        computation_offset: u64,
        size: u64,
        destination: [u8; 20],
        batch_id: u64,
    ) -> Result<()> {
        let pool = &ctx.accounts.shield_pool;
        require!(pool.sizes.contains(&size), ShieldError::NotASetSize);
        require!(destination != [0u8; 20], ShieldError::BadDestination);
        let now = current_batch(pool)?;
        require!(batch_id == now || batch_id == now + 1, ShieldError::WrongBatch);

        let batch = &mut ctx.accounts.batch;
        if batch.pool == Pubkey::default() {
            batch.pool = pool.key();
            batch.payer = ctx.accounts.payer.key();
            batch.batch_id = batch_id;
            batch.bump = ctx.bumps.batch;
        }
        require!(
            (batch.pending as usize) + (batch.count as usize) < BATCH_CAPACITY,
            ShieldError::BatchFull
        );
        batch.pending += 1;

        let (window, valid) = read_window(&ctx.accounts.inbox, &ctx.accounts.slot)?;
        let slot = &mut ctx.accounts.slot;
        let args = slot_args(slot, &window, valid).plaintext_u64(size).build();
        lock_slot(slot)?;
        let op = &mut ctx.accounts.op;
        op.kind = OP_FUND;
        op.pool = pool.key();
        op.payer = ctx.accounts.payer.key();
        op.slot = slot.key();
        op.version = slot.version;
        op.valid = valid;
        op.amount = size;
        op.batch = ctx.accounts.batch.key();
        op.batch_id = batch_id;
        op.destination = destination;
        op.created_at = slot.busy_since;
        op.bump = ctx.bumps.op;

        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let accounts = [
            writable(ctx.accounts.op.key()),
            writable(ctx.accounts.slot.key()),
            writable(ctx.accounts.batch.key()),
        ];
        queue_computation(
            ctx.accounts,
            computation_offset,
            args,
            vec![FundRequestCallback::callback_ix(
                computation_offset,
                &ctx.accounts.mxe_account,
                &accounts,
            )?],
            1,
            0,
            0,
        )?;
        Ok(())
    }

    #[arcium_callback(encrypted_ix = "fund_request")]
    pub fn fund_request_callback(
        mut ctx: Context<FundRequestCallback>,
        output: SignedComputationOutputs<FundRequestOutput>,
    ) -> Result<()> {
        if !callback_applies(&ctx.accounts.op, &ctx.accounts.slot) {
            return Ok(());
        }
        let (result, approved) =
            match verified(output, &ctx.accounts.cluster_account, &ctx.accounts.computation_account)? {
                Some(FundRequestOutput { field_0 }) => (
                    Some((field_0.field_0.nonce, field_0.field_0.ciphertexts[0])),
                    field_0.field_1,
                ),
                None => (None, false),
            };
        let a = &mut ctx.accounts;
        finish_slot(result, &mut a.op, &mut a.slot);
        let batch = &mut a.batch;
        batch.pending -= 1;
        let mut index = u16::MAX;
        if approved {
            index = batch.count;
            batch.entries[index as usize] = Funding {
                size: a.op.amount,
                destination: a.op.destination,
                state: FUNDING_APPROVED,
            };
            batch.count += 1;
        }
        emit!(FundEvent {
            op: a.op.key(),
            batch_id: batch.batch_id,
            index,
            size: a.op.amount,
            destination: a.op.destination,
            approved,
        });
        Ok(())
    }

    /// Withdraws any amount to a Solana token account (any new address). The circuit reads one
    /// inbox window and debits; the callback pays out only if approved.
    pub fn withdraw(ctx: Context<Withdraw>, computation_offset: u64, amount: u64) -> Result<()> {
        require!(amount > 0, ShieldError::TooSmall);
        let (window, valid) = read_window(&ctx.accounts.inbox, &ctx.accounts.slot)?;
        let slot = &mut ctx.accounts.slot;
        let args = slot_args(slot, &window, valid).plaintext_u64(amount).build();
        lock_slot(slot)?;
        let op = &mut ctx.accounts.op;
        op.kind = OP_WITHDRAW;
        op.pool = ctx.accounts.shield_pool.key();
        op.payer = ctx.accounts.payer.key();
        op.slot = slot.key();
        op.version = slot.version;
        op.valid = valid;
        op.amount = amount;
        op.refund_to = ctx.accounts.recipient.key();
        op.created_at = slot.busy_since;
        op.bump = ctx.bumps.op;

        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let accounts = [
            writable(ctx.accounts.op.key()),
            writable(ctx.accounts.slot.key()),
            writable(ctx.accounts.shield_pool.key()),
            writable(ctx.accounts.vault.key()),
            writable(ctx.accounts.recipient.key()),
            readonly(ctx.accounts.token_program.key()),
        ];
        queue_computation(
            ctx.accounts,
            computation_offset,
            args,
            vec![WithdrawCallback::callback_ix(
                computation_offset,
                &ctx.accounts.mxe_account,
                &accounts,
            )?],
            1,
            0,
            0,
        )?;
        Ok(())
    }

    #[arcium_callback(encrypted_ix = "withdraw")]
    pub fn withdraw_callback(
        mut ctx: Context<WithdrawCallback>,
        output: SignedComputationOutputs<WithdrawOutput>,
    ) -> Result<()> {
        if !callback_applies(&ctx.accounts.op, &ctx.accounts.slot) {
            return Ok(());
        }
        let (result, approved) =
            match verified(output, &ctx.accounts.cluster_account, &ctx.accounts.computation_account)? {
                Some(WithdrawOutput { field_0 }) => (
                    Some((field_0.field_0.nonce, field_0.field_0.ciphertexts[0])),
                    field_0.field_1,
                ),
                None => (None, false),
            };
        let a = &mut ctx.accounts;
        finish_slot(result, &mut a.op, &mut a.slot);
        if approved {
            let amount = a.op.amount;
            pool_transfer(&a.token_program, &a.vault, &a.recipient, &a.shield_pool, amount)?;
            let pool = &mut a.shield_pool;
            pool.backed = pool.backed.checked_sub(amount).ok_or(ShieldError::Overflow)?;
            pool.withdrawn = pool.withdrawn.checked_add(amount).ok_or(ShieldError::Overflow)?;
        }
        emit!(SlotEvent { slot: a.slot.key(), kind: OP_WITHDRAW, ok: result.is_some(), approved });
        Ok(())
    }

    /// TESTNET STAND-IN, compiled out of the mainnet build: releases one approved funding by moving its size from
    /// the vault to the mirror account. The relayer then pays the destination on Hyperliquid
    /// from the pool treasury key it holds (a custody shortcut: nothing on chain forces that
    /// payment). Production uses `release_cctp`.
    #[cfg(not(feature = "mainnet"))]
    pub fn release_standin(mut ctx: Context<ReleaseStandin>, index: u16, destination: [u8; 20]) -> Result<()> {
        require!(ctx.accounts.shield_pool.route == ROUTE_STANDIN, ShieldError::WrongRoute);
        let size = take_funding(&ctx.accounts.shield_pool, &mut ctx.accounts.batch, index, &destination)?;
        mark_funded(&mut ctx.accounts.funded, ctx.bumps.funded, size)?;
        let a = &mut ctx.accounts;
        pool_transfer(&a.token_program, &a.vault, &a.mirror, &a.shield_pool, size)?;
        book_release(&mut a.shield_pool, size)?;
        emit!(ReleaseEvent {
            batch_id: a.batch.batch_id,
            index,
            size,
            destination: a.batch.entries[index as usize].destination,
            route: ROUTE_STANDIN,
        });
        Ok(())
    }

    /// Production route: burns one approved funding from the vault through CCTP V2
    /// `deposit_for_burn_with_hook` to the HyperCore forwarder. The pool's operator (an online
    /// key) may submit it once the batch window has closed, with a fee it read from Circle's fee
    /// API inside [floor, cap]; anyone may submit it RELEASE_GRACE_WINDOWS later at exactly the
    /// cap, so a stalled operator cannot freeze a funding and nobody can pick a fee too low to
    /// forward. The destination must equal the batch entry, and the CPI target, forwarder and hook
    /// are fixed, so the submitter cannot redirect the funds.
    pub fn release_cctp<'info>(
        ctx: Context<'info, ReleaseCctp<'info>>,
        index: u16,
        max_fee: u64,
        destination: [u8; 20],
    ) -> Result<()> {
        require!(ctx.accounts.shield_pool.route == ROUTE_CCTP, ShieldError::WrongRoute);
        let by_operator = ctx.accounts.payer.key() == ctx.accounts.roles.operator;
        let now_batch = current_batch(&ctx.accounts.shield_pool)?;
        require!(
            by_operator || public_release_open(ctx.accounts.batch.batch_id, now_batch),
            ShieldError::ReleaseTooEarly
        );
        let size = take_funding(&ctx.accounts.shield_pool, &mut ctx.accounts.batch, index, &destination)?;
        // Circle charges the whole max_fee (CCTP.md section 2), so the cap bounds what a release
        // can waste; the floor keeps every burn above what Circle's forwarder needs.
        let floor = fee_floor(ctx.accounts.roles.forward_fee_floor, ctx.accounts.roles.fast_fee_bps, size);
        require!(release_fee_ok(by_operator, max_fee, floor, size), ShieldError::FeeOutOfBounds);
        mark_funded(&mut ctx.accounts.funded, ctx.bumps.funded, size)?;
        cctp::burn_to_hypercore(&ctx, size, max_fee, destination)?;
        book_release(&mut ctx.accounts.shield_pool, size)?;
        emit!(ReleaseEvent {
            batch_id: ctx.accounts.batch.batch_id,
            index,
            size,
            destination,
            route: ROUTE_CCTP,
        });
        Ok(())
    }

    /// Rescue for an approved funding nobody released (a relayer that stalls, a burn Circle
    /// refuses). RECLAIM_WINDOWS windows after its batch window ended, the funded address D may
    /// send the funding's size to any token account of the pool's mint by signing (secp256k1, in
    /// the instruction right before this one) the pool, batch, index and recipient. Anyone may
    /// submit it. The payout is public like a withdrawal; D and its slot are already public from
    /// the request.
    pub fn reclaim_funding(mut ctx: Context<ReclaimFunding>, index: u16) -> Result<()> {
        let pool = &ctx.accounts.shield_pool;
        let batch = &mut ctx.accounts.batch;
        require!(reclaim_open(batch.batch_id, current_batch(pool)?), ShieldError::ReclaimTooEarly);
        require!(index < batch.count, ShieldError::BadIndex);
        let f = batch.entries[index as usize];
        require!(f.state == FUNDING_APPROVED, ShieldError::AlreadyReleased);
        let message = reclaim_message(&pool.key(), batch.batch_id, index, &ctx.accounts.recipient.key());
        check_eth_signature(&ctx.accounts.instructions_sysvar, &f.destination, &message)?;
        batch.entries[index as usize].state = FUNDING_RECLAIMED;
        let a = &mut ctx.accounts;
        pool_transfer(&a.token_program, &a.vault, &a.recipient, &a.shield_pool, f.size)?;
        let pool = &mut a.shield_pool;
        pool.backed = pool.backed.checked_sub(f.size).ok_or(ShieldError::Overflow)?;
        pool.withdrawn = pool.withdrawn.checked_add(f.size).ok_or(ShieldError::Overflow)?;
        emit!(ReclaimEvent {
            batch_id: a.batch.batch_id,
            index,
            size: f.size,
            destination: f.destination,
            recipient: a.recipient.key(),
        });
        Ok(())
    }

    /// Anyone may cancel a computation that has been pending for STALE_SLOTS: it unlocks the
    /// slot, frees the batch seat and refunds what the op holds. A late callback for a cancelled
    /// op is ignored.
    pub fn cancel_op(mut ctx: Context<CancelOp>) -> Result<()> {
        let a = &mut ctx.accounts;
        require!(a.op.state == STATE_PENDING, ShieldError::NotPending);
        require!(
            Clock::get()?.slot >= a.op.created_at + STALE_SLOTS,
            ShieldError::NotStale
        );
        match a.op.kind {
            OP_DEPOSIT | OP_CLOSE => {
                let mut inbox = a.inbox.load_mut()?;
                inbox.pending -= 1;
                drop(inbox);
                refund_credit(&a.op, &mut a.shield_pool, &a.vault, a.refund_to.as_deref(), &a.token_program)?;
            }
            _ => {
                let slot = a.slot.as_deref_mut().ok_or(ShieldError::MissingAccount)?;
                require_keys_eq!(slot.key(), a.op.slot, ShieldError::MissingAccount);
                if slot.version == a.op.version {
                    slot.busy = false;
                }
                if a.op.kind == OP_FUND {
                    let batch = a.batch.as_deref_mut().ok_or(ShieldError::MissingAccount)?;
                    require_keys_eq!(batch.key(), a.op.batch, ShieldError::MissingAccount);
                    batch.pending -= 1;
                }
            }
        }
        a.op.state = STATE_CANCELLED;
        Ok(())
    }

    /// Returns a batch's rent to the payer of its first request once the batch is spent: its
    /// window has ended (so no request can join it again), nothing is pending and every approved
    /// funding has been released or reclaimed. Anyone may call it.
    pub fn close_batch(ctx: Context<CloseBatch>) -> Result<()> {
        let b = &ctx.accounts.batch;
        require!(current_batch(&ctx.accounts.shield_pool)? > b.batch_id, ShieldError::BatchOpen);
        require!(b.pending == 0, ShieldError::BatchOpen);
        require!(
            b.entries[..b.count as usize].iter().all(|f| funding_spent(f.state)),
            ShieldError::BatchUnreleased
        );
        Ok(())
    }

    /// Returns a finished op's rent to whoever paid it.
    pub fn close_op(ctx: Context<CloseOp>) -> Result<()> {
        require!(ctx.accounts.op.state != STATE_PENDING, ShieldError::NotPending);
        Ok(())
    }

    pub fn init_deposit_credit_comp_def(ctx: Context<InitDepositCreditCompDef>, url: String) -> Result<()> {
        init_computation_def(ctx.accounts, Some(off_chain(url, circuit_hash!("deposit_credit"))))?;
        Ok(())
    }

    pub fn init_close_credit_comp_def(ctx: Context<InitCloseCreditCompDef>, url: String) -> Result<()> {
        init_computation_def(ctx.accounts, Some(off_chain(url, circuit_hash!("close_credit"))))?;
        Ok(())
    }

    pub fn init_absorb_comp_def(ctx: Context<InitAbsorbCompDef>, url: String) -> Result<()> {
        init_computation_def(ctx.accounts, Some(off_chain(url, circuit_hash!("absorb"))))?;
        Ok(())
    }

    pub fn init_fund_request_comp_def(ctx: Context<InitFundRequestCompDef>, url: String) -> Result<()> {
        init_computation_def(ctx.accounts, Some(off_chain(url, circuit_hash!("fund_request"))))?;
        Ok(())
    }

    pub fn init_withdraw_comp_def(ctx: Context<InitWithdrawCompDef>, url: String) -> Result<()> {
        init_computation_def(ctx.accounts, Some(off_chain(url, circuit_hash!("withdraw"))))?;
        Ok(())
    }
}

// ---------------------------------------------------------------------------------------------
// Helpers

fn off_chain(source: String, hash: [u8; 32]) -> CircuitSource {
    CircuitSource::OffChain(OffChainCircuitSource { source, hash })
}

fn writable(pubkey: Pubkey) -> CallbackAccount {
    CallbackAccount { pubkey, is_writable: true }
}

fn readonly(pubkey: Pubkey) -> CallbackAccount {
    CallbackAccount { pubkey, is_writable: false }
}

fn current_batch(pool: &Pool) -> Result<u64> {
    let now = Clock::get()?.unix_timestamp;
    require!(now >= 0, ShieldError::BadConfig);
    Ok((now / pool.batch_interval) as u64)
}

/// The bytes a funded address signs to attribute a return: domain, pool, amount and the exact
/// encrypted owner (one-time pubkey, nonce, ciphertext).
pub fn return_message(pool: &Pubkey, amount: u64, pubkey: &[u8; 32], nonce: u128, slot_ct: &[u8; 32]) -> Vec<u8> {
    let mut m = Vec::with_capacity(RETURN_DOMAIN.len() + 120);
    m.extend_from_slice(RETURN_DOMAIN);
    m.extend_from_slice(pool.as_ref());
    m.extend_from_slice(&amount.to_le_bytes());
    m.extend_from_slice(pubkey);
    m.extend_from_slice(&nonce.to_le_bytes());
    m.extend_from_slice(slot_ct);
    m
}

/// The bytes a funded address signs to take back an unreleased funding: domain, pool, batch id,
/// entry index and the token account that receives it.
pub fn reclaim_message(pool: &Pubkey, batch_id: u64, index: u16, recipient: &Pubkey) -> Vec<u8> {
    let mut m = Vec::with_capacity(RECLAIM_DOMAIN.len() + 74);
    m.extend_from_slice(RECLAIM_DOMAIN);
    m.extend_from_slice(pool.as_ref());
    m.extend_from_slice(&batch_id.to_le_bytes());
    m.extend_from_slice(&index.to_le_bytes());
    m.extend_from_slice(recipient.as_ref());
    m
}

/// A funding left in batch `batch_id` may be reclaimed once RECLAIM_WINDOWS full windows have
/// passed after the batch's own window.
pub fn reclaim_open(batch_id: u64, now_batch: u64) -> bool {
    now_batch > batch_id.saturating_add(RECLAIM_WINDOWS)
}

/// Anyone, not only the pool authority, may release a CCTP funding from batch `batch_id` once
/// RELEASE_GRACE_WINDOWS full windows have passed after the batch's own window.
pub fn public_release_open(batch_id: u64, now_batch: u64) -> bool {
    now_batch > batch_id.saturating_add(RELEASE_GRACE_WINDOWS)
}

/// Lowest `max_fee` for a release of `size`: the forwarding floor plus the Fast fee, rounded up.
pub fn fee_floor(forward_fee_floor: u64, fast_fee_bps: u16, size: u64) -> u64 {
    let fast = (size as u128 * fast_fee_bps as u128).div_ceil(10_000);
    forward_fee_floor.saturating_add(fast.min(u64::MAX as u128) as u64)
}

/// Highest `max_fee`: FEE_CAP_MULTIPLE times the floor, never over 1% of the size.
pub fn fee_cap(floor: u64, size: u64) -> u64 {
    (size / 100).min(floor.saturating_mul(FEE_CAP_MULTIPLE))
}

/// The operator picks a fee in [floor, cap]; anyone else pays exactly the cap, so a stranger can
/// neither starve the forwarder nor choose how much of the funding goes to fees.
pub fn release_fee_ok(by_operator: bool, max_fee: u64, floor: u64, size: u64) -> bool {
    let cap = fee_cap(floor, size);
    if by_operator { floor <= max_fee && max_fee <= cap } else { max_fee == cap }
}

/// Every set size can be released: the floor of the smallest one is at most 1% of it (the floor
/// falls relative to the size as the size grows, and the cap is never under the floor then).
pub fn fees_fit(roles: &Roles, smallest_size: u64) -> bool {
    fee_floor(roles.forward_fee_floor, roles.fast_fee_bps, smallest_size) <= smallest_size / 100
}

/// `Some(output)` for a verified success, `None` for an aborted computation. A bad output
/// signature is an error (L3): the callback fails and changes nothing, so a forged callback
/// cannot decide the op and the honest one can still land.
fn verified<O: HasSize + AnchorDeserialize + AnchorSerialize>(
    output: SignedComputationOutputs<O>,
    cluster: &Cluster,
    computation: &UncheckedAccount,
) -> Result<Option<O>> {
    match output {
        SignedComputationOutputs::Failure(_) => {
            msg!("computation aborted");
            Ok(None)
        }
        other => other.verify_output(cluster, computation).map(Some),
    }
}

/// A batch entry that can no longer leave the pool again.
pub fn funding_spent(state: u8) -> bool {
    state == FUNDING_RELEASED || state == FUNDING_RECLAIMED
}

/// Requires the instruction right before this one to be a secp256k1 verify of exactly one
/// signature by `signer` (an Ethereum address) over `message`, with the signature, address and
/// message all inside that instruction. The runtime has already verified the signature if this
/// transaction runs.
fn check_eth_signature(ixs: &AccountInfo, signer: &[u8; 20], message: &[u8]) -> Result<()> {
    use ::arcium_anchor::solana_instructions_sysvar::{load_current_index_checked, load_instruction_at_checked};
    let current = load_current_index_checked(ixs)? as usize;
    require!(current > 0, ShieldError::BadReturnSignature);
    let index = current - 1;
    let ix = load_instruction_at_checked(index, ixs)?;
    require_keys_eq!(ix.program_id, SECP256K1_PROGRAM_ID, ShieldError::BadReturnSignature);
    let d = &ix.data;
    // [count u8] then per signature: sig offset u16, sig ix u8, address offset u16, address ix u8,
    // message offset u16, message size u16, message ix u8.
    require!(d.len() >= 12 && d[0] == 1, ShieldError::BadReturnSignature);
    let at = |o: usize| u16::from_le_bytes([d[o], d[o + 1]]) as usize;
    let (eth_off, msg_off, msg_len) = (at(4), at(7), at(9));
    require!(
        [d[3], d[6], d[11]].iter().all(|&i| i as usize == index),
        ShieldError::BadReturnSignature
    );
    require!(d.get(eth_off..eth_off + 20) == Some(&signer[..]), ShieldError::BadReturnSignature);
    require!(d.get(msg_off..msg_off + msg_len) == Some(message), ShieldError::BadReturnSignature);
    Ok(())
}

fn reserve_inbox(inbox: &AccountLoader<Inbox>) -> Result<()> {
    let mut inbox = inbox.load_mut()?;
    require!(
        (inbox.count as usize) + (inbox.pending as usize) < INBOX_CAPACITY,
        ShieldError::InboxFull
    );
    inbox.pending += 1;
    Ok(())
}

/// The window [cursor, cursor + valid) of written entries, padded to WINDOW with entry 0 so
/// every circuit input is a real ciphertext. Padding never counts: the circuit masks i >= valid.
fn read_window(inbox: &AccountLoader<Inbox>, slot: &Slot) -> Result<([InboxEntry; WINDOW], u8)> {
    let inbox = inbox.load()?;
    require!(inbox.count > 0, ShieldError::NothingToAbsorb);
    let start = slot.cursor as usize;
    let valid = (inbox.count as usize).saturating_sub(start).min(WINDOW);
    let mut window = [inbox.entries[0]; WINDOW];
    for (i, w) in window.iter_mut().enumerate().take(valid) {
        *w = inbox.entries[start + i];
    }
    Ok((window, valid as u8))
}

fn slot_args(slot: &Slot, window: &[InboxEntry; WINDOW], valid: u8) -> ArgBuilder {
    let mut args = ArgBuilder::new()
        .plaintext_u128(slot.slot_id)
        .plaintext_bool(slot.fresh)
        .x25519_pubkey(slot.view_key)
        .plaintext_u128(slot.nonce)
        .encrypted_u64(slot.balance_ct);
    for e in window.iter() {
        args = args.plaintext_u128(u128::from_le_bytes(e.nonce)).encrypted_u128(e.ct);
    }
    for e in window.iter() {
        args = args.plaintext_u64(e.amount);
    }
    args.plaintext_u8(valid)
}

fn lock_slot(slot: &mut Slot) -> Result<()> {
    require!(!slot.busy, ShieldError::SlotBusy);
    slot.busy = true;
    slot.busy_since = Clock::get()?.slot;
    slot.version += 1;
    Ok(())
}

fn callback_applies(op: &Op, slot: &Account<Slot>) -> bool {
    op.state == STATE_PENDING && slot.version == op.version && slot.key() == op.slot
}

fn finish_slot(result: Option<(u128, [u8; 32])>, op: &mut Op, slot: &mut Slot) {
    slot.busy = false;
    match result {
        Some((nonce, ct)) => {
            slot.nonce = nonce;
            slot.balance_ct = ct;
            slot.cursor += op.valid as u32;
            slot.fresh = false;
            op.state = STATE_DONE;
        }
        None => op.state = STATE_FAILED,
    }
}

fn finish_credit<'info>(
    result: Option<(u128, [u8; 32])>,
    op: &mut Account<'info, Op>,
    inbox: &AccountLoader<'info, Inbox>,
    pool: &mut Account<'info, Pool>,
    vault: &Account<'info, TokenAccount>,
    refund_to: &Account<'info, TokenAccount>,
    token_program: &Program<'info, Token>,
) -> Result<()> {
    let mut ib = inbox.load_mut()?;
    ib.pending -= 1;
    let index = ib.count;
    match result {
        Some((nonce, ct)) => {
            ib.entries[index as usize] = InboxEntry { nonce: nonce.to_le_bytes(), ct, amount: op.amount };
            ib.count += 1;
            drop(ib);
            op.state = STATE_DONE;
            emit!(CreditEvent { op: op.key(), kind: op.kind, index, amount: op.amount, ok: true });
        }
        None => {
            drop(ib);
            refund_credit(op, pool, vault, Some(refund_to), token_program)?;
            op.state = STATE_FAILED;
            emit!(CreditEvent { op: op.key(), kind: op.kind, index: u32::MAX, amount: op.amount, ok: false });
        }
    }
    Ok(())
}

/// Undoes a credit whose computation failed or was cancelled: the USDC goes back to where the
/// op took it from (the depositor's account, or the return account of the funded address; an op
/// queued before returns had their own accounts names the mirror).
fn refund_credit<'info>(
    op: &Account<'info, Op>,
    pool: &mut Account<'info, Pool>,
    vault: &Account<'info, TokenAccount>,
    refund_to: Option<&Account<'info, TokenAccount>>,
    token_program: &Program<'info, Token>,
) -> Result<()> {
    let to = refund_to.ok_or(ShieldError::MissingAccount)?;
    require_keys_eq!(to.key(), op.refund_to, ShieldError::MissingAccount);
    pool_transfer(token_program, vault, to, pool, op.amount)?;
    pool.backed = pool.backed.checked_sub(op.amount).ok_or(ShieldError::Overflow)?;
    if op.kind == OP_DEPOSIT {
        pool.deposits = pool.deposits.checked_sub(op.amount).ok_or(ShieldError::Overflow)?;
    } else {
        pool.returns = pool.returns.checked_sub(op.amount).ok_or(ShieldError::Overflow)?;
    }
    Ok(())
}

fn pool_transfer<'info>(
    token_program: &Program<'info, Token>,
    from: &Account<'info, TokenAccount>,
    to: &Account<'info, TokenAccount>,
    pool: &Account<'info, Pool>,
    amount: u64,
) -> Result<()> {
    let bump = [pool.bump];
    let seeds: &[&[u8]] = &[b"pool", pool.mint.as_ref(), &bump];
    token::transfer(
        CpiContext::new_with_signer(
            token_program.key(),
            token::Transfer {
                from: from.to_account_info(),
                to: to.to_account_info(),
                authority: pool.to_account_info(),
            },
            &[seeds],
        ),
        amount,
    )
}

/// Checks that a funding may leave (its batch window has closed and no computation is still
/// adding to it) to `destination`, and marks it released. Returns its size.
fn take_funding(pool: &Account<Pool>, batch: &mut Batch, index: u16, destination: &[u8; 20]) -> Result<u64> {
    require!(batch.pool == pool.key(), ShieldError::MissingAccount);
    require!(current_batch(pool)? > batch.batch_id, ShieldError::BatchOpen);
    require!(batch.pending == 0, ShieldError::BatchOpen);
    require!(index < batch.count, ShieldError::BadIndex);
    let f = &mut batch.entries[index as usize];
    require!(f.state == FUNDING_APPROVED, ShieldError::AlreadyReleased);
    require!(f.destination == *destination, ShieldError::BadDestination);
    f.state = FUNDING_RELEASED;
    Ok(f.size)
}

/// Records a release to the funded address's marker (created by the release if new).
fn mark_funded(funded: &mut Funded, bump: u8, size: u64) -> Result<()> {
    funded.bump = bump;
    funded.released = funded.released.checked_add(size).ok_or(ShieldError::Overflow)?;
    Ok(())
}

fn book_release(pool: &mut Pool, size: u64) -> Result<()> {
    pool.backed = pool.backed.checked_sub(size).ok_or(ShieldError::Overflow)?;
    pool.funded = pool.funded.checked_add(size).ok_or(ShieldError::Overflow)?;
    Ok(())
}

// ---------------------------------------------------------------------------------------------
// State

#[account]
#[derive(InitSpace)]
pub struct Pool {
    pub authority: Pubkey,
    pub mint: Pubkey,
    pub vault: Pubkey,
    pub mirror: Pubkey,
    pub inbox: Pubkey,
    /// Funding sizes in USDC base units (6 decimals).
    pub sizes: [u64; 3],
    pub batch_interval: i64,
    pub route: u8,
    pub bump: u8,
    /// Vault USDC owed to users: deposits + returns - fundings - withdrawals.
    pub backed: u64,
    pub deposits: u64,
    pub returns: u64,
    pub funded: u64,
    pub withdrawn: u64,
}

#[account(zero_copy)]
#[repr(C)]
pub struct Inbox {
    pub pool: Pubkey,
    pub count: u32,
    /// Credits queued but not yet written by their callback.
    pub pending: u32,
    pub entries: [InboxEntry; INBOX_CAPACITY],
}

#[zero_copy]
#[repr(C)]
pub struct InboxEntry {
    /// Nonce of the MXE ciphertext, little endian.
    pub nonce: [u8; 16],
    /// The credited slot id, encrypted to the MXE.
    pub ct: [u8; 32],
    pub amount: u64,
}

#[account]
#[derive(InitSpace)]
pub struct Slot {
    pub pool: Pubkey,
    pub slot_id: u128,
    /// Ed25519 key that must sign fund requests and withdrawals. Random per slot.
    pub owner: Pubkey,
    /// X25519 key the balance is encrypted to; its secret decrypts the balance.
    pub view_key: [u8; 32],
    pub nonce: u128,
    pub balance_ct: [u8; 32],
    /// Next inbox entry this slot has not read.
    pub cursor: u32,
    pub fresh: bool,
    pub busy: bool,
    pub busy_since: u64,
    pub version: u64,
    pub bump: u8,
}

#[account]
#[derive(InitSpace)]
pub struct Op {
    pub kind: u8,
    pub state: u8,
    pub pool: Pubkey,
    pub payer: Pubkey,
    pub slot: Pubkey,
    pub version: u64,
    pub valid: u8,
    pub amount: u64,
    /// Token account a failed credit refunds to, or a withdrawal pays.
    pub refund_to: Pubkey,
    pub batch: Pubkey,
    pub batch_id: u64,
    pub destination: [u8; 20],
    pub created_at: u64,
    pub bump: u8,
}

#[account]
#[derive(InitSpace)]
pub struct Batch {
    pub pool: Pubkey,
    /// Paid the batch rent (first request of the window); `close_batch` returns it here.
    pub payer: Pubkey,
    pub batch_id: u64,
    pub pending: u16,
    pub count: u16,
    pub entries: [Funding; BATCH_CAPACITY],
    pub bump: u8,
}

#[derive(AnchorSerialize, AnchorDeserialize, Clone, Copy, Default, InitSpace)]
pub struct Funding {
    pub size: u64,
    pub destination: [u8; 20],
    pub state: u8,
}

#[account]
#[derive(InitSpace)]
pub struct Denied {}

/// Exists once a signed return credit has been used.
#[account]
#[derive(InitSpace)]
pub struct Receipt {}

/// PDA `["funded", pool, destination]`: exists once the pool released a funding to that address.
/// Token accounts it owns are the address's return accounts: returns land there (CCTP mint, or
/// the stand-in's `attest_return`) and only `close_credit`, signed by the address, moves them.
#[account]
#[derive(InitSpace)]
pub struct Funded {
    /// Sum of the fundings released to the address.
    pub released: u64,
    pub bump: u8,
}

/// PDA `["roles", pool]`: the online operator and the CCTP fee bounds. A separate account so the
/// devnet pool's layout, which the same relayer reads, stays as it is.
#[account]
#[derive(InitSpace)]
pub struct Roles {
    /// Online key (the Shield relayer's fee payer) that may release CCTP fundings during the
    /// grace window. It cannot deny, allow or change roles.
    pub operator: Pubkey,
    /// Forwarding part of the lowest `max_fee` a release may carry, USDC base units.
    pub forward_fee_floor: u64,
    /// Fast Transfer part of the floor, basis points of the size.
    pub fast_fee_bps: u16,
    pub bump: u8,
}

// ---------------------------------------------------------------------------------------------
// Instruction accounts

#[cfg(not(feature = "mainnet"))]
#[derive(Accounts)]
pub struct InitPool<'info> {
    /// Must be the program's upgrade authority (L1); it becomes the pool authority.
    #[account(mut)]
    pub authority: Signer<'info>,
    #[account(constraint = program.programdata_address()? == Some(program_data.key()) @ ShieldError::NotUpgradeAuthority)]
    pub program: Program<'info, crate::program::IonShield>,
    #[account(constraint = program_data.upgrade_authority_address == Some(authority.key()) @ ShieldError::NotUpgradeAuthority)]
    pub program_data: Box<Account<'info, ProgramData>>,
    pub mint: Box<Account<'info, Mint>>,
    #[account(init, payer = authority, space = 8 + Pool::INIT_SPACE, seeds = [b"pool", mint.key().as_ref()], bump)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(init, payer = authority, seeds = [b"vault", shield_pool.key().as_ref()], bump, token::mint = mint, token::authority = shield_pool)]
    pub vault: Box<Account<'info, TokenAccount>>,
    #[account(init, payer = authority, seeds = [b"mirror", shield_pool.key().as_ref()], bump, token::mint = mint, token::authority = shield_pool)]
    pub mirror: Box<Account<'info, TokenAccount>>,
    #[account(init, payer = authority, space = 8 + Roles::INIT_SPACE, seeds = [b"roles", shield_pool.key().as_ref()], bump)]
    pub roles: Box<Account<'info, Roles>>,
    #[account(zero)]
    pub inbox: AccountLoader<'info, Inbox>,
    pub token_program: Program<'info, Token>,
    pub system_program: Program<'info, System>,
}

/// Mainnet: no mirror account (the stand-in route does not exist there).
#[cfg(feature = "mainnet")]
#[derive(Accounts)]
pub struct InitPool<'info> {
    /// Must be the program's upgrade authority (L1); it becomes the pool authority.
    #[account(mut)]
    pub authority: Signer<'info>,
    #[account(constraint = program.programdata_address()? == Some(program_data.key()) @ ShieldError::NotUpgradeAuthority)]
    pub program: Program<'info, crate::program::IonShield>,
    #[account(constraint = program_data.upgrade_authority_address == Some(authority.key()) @ ShieldError::NotUpgradeAuthority)]
    pub program_data: Box<Account<'info, ProgramData>>,
    pub mint: Box<Account<'info, Mint>>,
    #[account(init, payer = authority, space = 8 + Pool::INIT_SPACE, seeds = [b"pool", mint.key().as_ref()], bump)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(init, payer = authority, seeds = [b"vault", shield_pool.key().as_ref()], bump, token::mint = mint, token::authority = shield_pool)]
    pub vault: Box<Account<'info, TokenAccount>>,
    #[account(init, payer = authority, space = 8 + Roles::INIT_SPACE, seeds = [b"roles", shield_pool.key().as_ref()], bump)]
    pub roles: Box<Account<'info, Roles>>,
    #[account(zero)]
    pub inbox: AccountLoader<'info, Inbox>,
    pub token_program: Program<'info, Token>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
#[instruction(address: Pubkey)]
pub struct Deny<'info> {
    #[account(mut)]
    pub authority: Signer<'info>,
    #[account(has_one = authority)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(init, payer = authority, space = 8, seeds = [b"deny", shield_pool.key().as_ref(), address.as_ref()], bump)]
    pub denied: Account<'info, Denied>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
#[instruction(address: Pubkey)]
pub struct Allow<'info> {
    #[account(mut)]
    pub authority: Signer<'info>,
    #[account(has_one = authority)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, close = authority, seeds = [b"deny", shield_pool.key().as_ref(), address.as_ref()], bump)]
    pub denied: Account<'info, Denied>,
}

#[derive(Accounts)]
pub struct SetRoles<'info> {
    pub authority: Signer<'info>,
    #[account(has_one = authority)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, seeds = [b"roles", shield_pool.key().as_ref()], bump = roles.bump)]
    pub roles: Box<Account<'info, Roles>>,
}

#[derive(Accounts)]
#[instruction(slot_id: u128)]
pub struct OpenSlot<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    pub owner: Signer<'info>,
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(address = shield_pool.inbox)]
    pub inbox: AccountLoader<'info, Inbox>,
    #[account(init, payer = payer, space = 8 + Slot::INIT_SPACE, seeds = [b"slot", shield_pool.key().as_ref(), &slot_id.to_le_bytes()], bump)]
    pub slot: Box<Account<'info, Slot>>,
    pub system_program: Program<'info, System>,
}

#[queue_computation_accounts("deposit_credit", payer)]
#[derive(Accounts)]
#[instruction(computation_offset: u64)]
pub struct Deposit<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    pub depositor: Signer<'info>,
    #[account(mut, token::mint = shield_pool.mint, token::authority = depositor)]
    pub depositor_token: Box<Account<'info, TokenAccount>>,
    #[account(mut)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, address = shield_pool.vault)]
    pub vault: Box<Account<'info, TokenAccount>>,
    #[account(mut, address = shield_pool.inbox)]
    pub inbox: AccountLoader<'info, Inbox>,
    /// CHECK: must be empty; a Denied account at this address blocks the depositor.
    #[account(seeds = [b"deny", shield_pool.key().as_ref(), depositor.key().as_ref()], bump)]
    pub denied: UncheckedAccount<'info>,
    #[account(init, payer = payer, space = 8 + Op::INIT_SPACE, seeds = [b"op", shield_pool.key().as_ref(), &computation_offset.to_le_bytes()], bump)]
    pub op: Box<Account<'info, Op>>,
    pub token_program: Program<'info, Token>,
    #[account(init_if_needed, space = 9, payer = payer, seeds = [&SIGN_PDA_SEED], bump, address = derive_sign_pda!())]
    pub sign_pda_account: Box<Account<'info, ArciumSignerAccount>>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_DEPOSIT_CREDIT))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Box<Account<'info, FeePool>>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Box<Account<'info, ClockAccount>>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

#[callback_accounts("deposit_credit")]
#[derive(Accounts)]
pub struct DepositCreditCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_DEPOSIT_CREDIT))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    /// CHECK: validated by the arcium program; verify_output reads it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: checked by the address constraint.
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(mut, has_one = refund_to @ ShieldError::MissingAccount)]
    pub op: Box<Account<'info, Op>>,
    #[account(mut, address = shield_pool.inbox)]
    pub inbox: AccountLoader<'info, Inbox>,
    #[account(mut, address = op.pool)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, address = shield_pool.vault)]
    pub vault: Box<Account<'info, TokenAccount>>,
    #[account(mut)]
    pub refund_to: Box<Account<'info, TokenAccount>>,
    pub token_program: Program<'info, Token>,
}

#[queue_computation_accounts("close_credit", payer)]
#[derive(Accounts)]
#[instruction(computation_offset: u64, amount: u64, pubkey: [u8; 32], nonce: u128, slot_ct: [u8; 32], destination: [u8; 20])]
pub struct CloseCredit<'info> {
    /// Any fee payer: the funded address's signature and its return account decide the credit.
    #[account(mut)]
    pub payer: Signer<'info>,
    #[account(mut)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, address = shield_pool.vault)]
    pub vault: Box<Account<'info, TokenAccount>>,
    /// Must exist: only an address the pool funded has returns to credit.
    #[account(seeds = [b"funded", shield_pool.key().as_ref(), destination.as_ref()], bump = funded.bump)]
    pub funded: Box<Account<'info, Funded>>,
    #[account(mut, token::mint = shield_pool.mint, token::authority = funded)]
    pub return_token: Box<Account<'info, TokenAccount>>,
    #[account(mut, address = shield_pool.inbox)]
    pub inbox: AccountLoader<'info, Inbox>,
    #[account(init, payer = payer, space = 8 + Op::INIT_SPACE, seeds = [b"op", shield_pool.key().as_ref(), &computation_offset.to_le_bytes()], bump)]
    pub op: Box<Account<'info, Op>>,
    #[account(init, payer = payer, space = 8 + Receipt::INIT_SPACE, seeds = [b"ret", shield_pool.key().as_ref(), &nonce.to_le_bytes()], bump)]
    pub receipt: Box<Account<'info, Receipt>>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: the instructions sysvar, read for the destination's signature.
    pub instructions_sysvar: UncheckedAccount<'info>,
    pub token_program: Program<'info, Token>,
    #[account(init_if_needed, space = 9, payer = payer, seeds = [&SIGN_PDA_SEED], bump, address = derive_sign_pda!())]
    pub sign_pda_account: Box<Account<'info, ArciumSignerAccount>>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_CLOSE_CREDIT))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Box<Account<'info, FeePool>>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Box<Account<'info, ClockAccount>>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

#[callback_accounts("close_credit")]
#[derive(Accounts)]
pub struct CloseCreditCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_CLOSE_CREDIT))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    /// CHECK: validated by the arcium program; verify_output reads it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: checked by the address constraint.
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(mut, has_one = refund_to @ ShieldError::MissingAccount)]
    pub op: Box<Account<'info, Op>>,
    #[account(mut, address = shield_pool.inbox)]
    pub inbox: AccountLoader<'info, Inbox>,
    #[account(mut, address = op.pool)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, address = shield_pool.vault)]
    pub vault: Box<Account<'info, TokenAccount>>,
    /// The funded address's return account (has_one on op).
    #[account(mut)]
    pub refund_to: Box<Account<'info, TokenAccount>>,
    pub token_program: Program<'info, Token>,
}

#[cfg(not(feature = "mainnet"))]
#[derive(Accounts)]
#[instruction(destination: [u8; 20])]
pub struct AttestReturn<'info> {
    pub authority: Signer<'info>,
    #[account(has_one = authority)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, address = shield_pool.mirror)]
    pub mirror: Box<Account<'info, TokenAccount>>,
    /// Must exist: the pool funded this address.
    #[account(seeds = [b"funded", shield_pool.key().as_ref(), destination.as_ref()], bump = funded.bump)]
    pub funded: Box<Account<'info, Funded>>,
    #[account(mut, token::mint = shield_pool.mint, token::authority = funded)]
    pub return_token: Box<Account<'info, TokenAccount>>,
    pub token_program: Program<'info, Token>,
}

#[queue_computation_accounts("absorb", payer)]
#[derive(Accounts)]
#[instruction(computation_offset: u64)]
pub struct Absorb<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    pub owner: Signer<'info>,
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(address = shield_pool.inbox)]
    pub inbox: AccountLoader<'info, Inbox>,
    #[account(mut, has_one = owner @ ShieldError::NotOwner, constraint = slot.pool == shield_pool.key() @ ShieldError::MissingAccount)]
    pub slot: Box<Account<'info, Slot>>,
    #[account(init, payer = payer, space = 8 + Op::INIT_SPACE, seeds = [b"op", shield_pool.key().as_ref(), &computation_offset.to_le_bytes()], bump)]
    pub op: Box<Account<'info, Op>>,
    #[account(init_if_needed, space = 9, payer = payer, seeds = [&SIGN_PDA_SEED], bump, address = derive_sign_pda!())]
    pub sign_pda_account: Box<Account<'info, ArciumSignerAccount>>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_ABSORB))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Box<Account<'info, FeePool>>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Box<Account<'info, ClockAccount>>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

#[callback_accounts("absorb")]
#[derive(Accounts)]
pub struct AbsorbCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_ABSORB))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    /// CHECK: validated by the arcium program; verify_output reads it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: checked by the address constraint.
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(mut)]
    pub op: Box<Account<'info, Op>>,
    #[account(mut)]
    pub slot: Box<Account<'info, Slot>>,
}

#[queue_computation_accounts("fund_request", payer)]
#[derive(Accounts)]
#[instruction(computation_offset: u64, size: u64, destination: [u8; 20], batch_id: u64)]
pub struct FundRequest<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    pub owner: Signer<'info>,
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(address = shield_pool.inbox)]
    pub inbox: AccountLoader<'info, Inbox>,
    #[account(mut, has_one = owner @ ShieldError::NotOwner, constraint = slot.pool == shield_pool.key() @ ShieldError::MissingAccount)]
    pub slot: Box<Account<'info, Slot>>,
    #[account(init_if_needed, payer = payer, space = 8 + Batch::INIT_SPACE, seeds = [b"batch", shield_pool.key().as_ref(), &batch_id.to_le_bytes()], bump)]
    pub batch: Box<Account<'info, Batch>>,
    #[account(init, payer = payer, space = 8 + Op::INIT_SPACE, seeds = [b"op", shield_pool.key().as_ref(), &computation_offset.to_le_bytes()], bump)]
    pub op: Box<Account<'info, Op>>,
    #[account(init_if_needed, space = 9, payer = payer, seeds = [&SIGN_PDA_SEED], bump, address = derive_sign_pda!())]
    pub sign_pda_account: Box<Account<'info, ArciumSignerAccount>>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_FUND_REQUEST))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Box<Account<'info, FeePool>>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Box<Account<'info, ClockAccount>>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

#[callback_accounts("fund_request")]
#[derive(Accounts)]
pub struct FundRequestCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_FUND_REQUEST))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    /// CHECK: validated by the arcium program; verify_output reads it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: checked by the address constraint.
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(mut, has_one = batch @ ShieldError::MissingAccount)]
    pub op: Box<Account<'info, Op>>,
    #[account(mut)]
    pub slot: Box<Account<'info, Slot>>,
    #[account(mut)]
    pub batch: Box<Account<'info, Batch>>,
}

#[queue_computation_accounts("withdraw", payer)]
#[derive(Accounts)]
#[instruction(computation_offset: u64)]
pub struct Withdraw<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    pub owner: Signer<'info>,
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(address = shield_pool.inbox)]
    pub inbox: AccountLoader<'info, Inbox>,
    #[account(mut, has_one = owner @ ShieldError::NotOwner, constraint = slot.pool == shield_pool.key() @ ShieldError::MissingAccount)]
    pub slot: Box<Account<'info, Slot>>,
    #[account(token::mint = shield_pool.mint)]
    pub recipient: Box<Account<'info, TokenAccount>>,
    #[account(address = shield_pool.vault)]
    pub vault: Box<Account<'info, TokenAccount>>,
    pub token_program: Program<'info, Token>,
    #[account(init, payer = payer, space = 8 + Op::INIT_SPACE, seeds = [b"op", shield_pool.key().as_ref(), &computation_offset.to_le_bytes()], bump)]
    pub op: Box<Account<'info, Op>>,
    #[account(init_if_needed, space = 9, payer = payer, seeds = [&SIGN_PDA_SEED], bump, address = derive_sign_pda!())]
    pub sign_pda_account: Box<Account<'info, ArciumSignerAccount>>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_WITHDRAW))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Box<Account<'info, FeePool>>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Box<Account<'info, ClockAccount>>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

#[callback_accounts("withdraw")]
#[derive(Accounts)]
pub struct WithdrawCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_WITHDRAW))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    /// CHECK: validated by the arcium program; verify_output reads it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: checked by the address constraint.
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(mut)]
    pub op: Box<Account<'info, Op>>,
    #[account(mut)]
    pub slot: Box<Account<'info, Slot>>,
    #[account(mut, address = op.pool)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, address = shield_pool.vault)]
    pub vault: Box<Account<'info, TokenAccount>>,
    #[account(mut, address = op.refund_to @ ShieldError::MissingAccount)]
    pub recipient: Box<Account<'info, TokenAccount>>,
    pub token_program: Program<'info, Token>,
}

#[cfg(not(feature = "mainnet"))]
#[derive(Accounts)]
#[instruction(index: u16, destination: [u8; 20])]
pub struct ReleaseStandin<'info> {
    #[account(mut)]
    pub authority: Signer<'info>,
    #[account(mut, has_one = authority)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, constraint = batch.pool == shield_pool.key() @ ShieldError::MissingAccount)]
    pub batch: Box<Account<'info, Batch>>,
    #[account(mut, address = shield_pool.vault)]
    pub vault: Box<Account<'info, TokenAccount>>,
    #[account(mut, address = shield_pool.mirror)]
    pub mirror: Box<Account<'info, TokenAccount>>,
    #[account(init_if_needed, payer = authority, space = 8 + Funded::INIT_SPACE, seeds = [b"funded", shield_pool.key().as_ref(), destination.as_ref()], bump)]
    pub funded: Box<Account<'info, Funded>>,
    pub token_program: Program<'info, Token>,
    pub system_program: Program<'info, System>,
}

/// Accounts for the CCTP V2 burn are listed in `cctp.rs`; they follow the pool's own accounts
/// as remaining accounts in TokenMessengerMinterV2 order.
#[derive(Accounts)]
#[instruction(index: u16, max_fee: u64, destination: [u8; 20])]
pub struct ReleaseCctp<'info> {
    /// The operator during the grace window, anyone after it. It pays the MessageSent rent and the
    /// funded marker and names `max_fee` inside the pool's bounds; it cannot change the
    /// destination or the size.
    #[account(mut)]
    pub payer: Signer<'info>,
    #[account(mut)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(seeds = [b"roles", shield_pool.key().as_ref()], bump = roles.bump)]
    pub roles: Box<Account<'info, Roles>>,
    #[account(mut, constraint = batch.pool == shield_pool.key() @ ShieldError::MissingAccount)]
    pub batch: Box<Account<'info, Batch>>,
    #[account(mut, address = shield_pool.vault)]
    pub vault: Box<Account<'info, TokenAccount>>,
    #[account(mut, address = shield_pool.mint)]
    pub mint: Box<Account<'info, Mint>>,
    /// Fresh keypair that CCTP writes the MessageSent event into.
    #[account(mut)]
    pub message_sent_event_data: Signer<'info>,
    #[account(init_if_needed, payer = payer, space = 8 + Funded::INIT_SPACE, seeds = [b"funded", shield_pool.key().as_ref(), destination.as_ref()], bump)]
    pub funded: Box<Account<'info, Funded>>,
    pub token_program: Program<'info, Token>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct ReclaimFunding<'info> {
    #[account(mut)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, constraint = batch.pool == shield_pool.key() @ ShieldError::MissingAccount)]
    pub batch: Box<Account<'info, Batch>>,
    #[account(mut, address = shield_pool.vault)]
    pub vault: Box<Account<'info, TokenAccount>>,
    /// Named in the destination's signature.
    #[account(mut, token::mint = shield_pool.mint)]
    pub recipient: Box<Account<'info, TokenAccount>>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: the instructions sysvar, read for the destination's signature.
    pub instructions_sysvar: UncheckedAccount<'info>,
    pub token_program: Program<'info, Token>,
}

#[derive(Accounts)]
pub struct CancelOp<'info> {
    #[account(mut)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, constraint = op.pool == shield_pool.key() @ ShieldError::MissingAccount)]
    pub op: Box<Account<'info, Op>>,
    #[account(mut, address = shield_pool.inbox)]
    pub inbox: AccountLoader<'info, Inbox>,
    #[account(mut, address = shield_pool.vault)]
    pub vault: Box<Account<'info, TokenAccount>>,
    #[account(mut)]
    pub slot: Option<Box<Account<'info, Slot>>>,
    #[account(mut)]
    pub batch: Option<Box<Account<'info, Batch>>>,
    #[account(mut)]
    pub refund_to: Option<Box<Account<'info, TokenAccount>>>,
    pub token_program: Program<'info, Token>,
}

#[derive(Accounts)]
pub struct CloseBatch<'info> {
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, close = payer, has_one = payer @ ShieldError::MissingAccount, constraint = batch.pool == shield_pool.key() @ ShieldError::MissingAccount)]
    pub batch: Box<Account<'info, Batch>>,
    /// CHECK: receives the rent; must be the batch's payer (has_one).
    #[account(mut)]
    pub payer: UncheckedAccount<'info>,
}

#[derive(Accounts)]
pub struct CloseOp<'info> {
    #[account(mut, close = payer, has_one = payer)]
    pub op: Box<Account<'info, Op>>,
    /// CHECK: receives the rent; must be the op's payer (has_one).
    #[account(mut)]
    pub payer: UncheckedAccount<'info>,
}

#[init_computation_definition_accounts("deposit_credit", payer)]
#[derive(Accounts)]
pub struct InitDepositCreditCompDef<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    /// The pool authority initializes the circuits (L1): `init_pool` already required the upgrade authority.
    #[account(constraint = shield_pool.authority == payer.key() @ ShieldError::NotAuthority)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

#[init_computation_definition_accounts("close_credit", payer)]
#[derive(Accounts)]
pub struct InitCloseCreditCompDef<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    /// The pool authority initializes the circuits (L1): `init_pool` already required the upgrade authority.
    #[account(constraint = shield_pool.authority == payer.key() @ ShieldError::NotAuthority)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

#[init_computation_definition_accounts("absorb", payer)]
#[derive(Accounts)]
pub struct InitAbsorbCompDef<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    /// The pool authority initializes the circuits (L1): `init_pool` already required the upgrade authority.
    #[account(constraint = shield_pool.authority == payer.key() @ ShieldError::NotAuthority)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

#[init_computation_definition_accounts("fund_request", payer)]
#[derive(Accounts)]
pub struct InitFundRequestCompDef<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    /// The pool authority initializes the circuits (L1): `init_pool` already required the upgrade authority.
    #[account(constraint = shield_pool.authority == payer.key() @ ShieldError::NotAuthority)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

#[init_computation_definition_accounts("withdraw", payer)]
#[derive(Accounts)]
pub struct InitWithdrawCompDef<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    /// The pool authority initializes the circuits (L1): `init_pool` already required the upgrade authority.
    #[account(constraint = shield_pool.authority == payer.key() @ ShieldError::NotAuthority)]
    pub shield_pool: Box<Account<'info, Pool>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

// ---------------------------------------------------------------------------------------------
// Events and errors

#[event]
pub struct CreditEvent {
    pub op: Pubkey,
    pub kind: u8,
    pub index: u32,
    pub amount: u64,
    pub ok: bool,
}

#[event]
pub struct SlotEvent {
    pub slot: Pubkey,
    pub kind: u8,
    pub ok: bool,
    pub approved: bool,
}

#[event]
pub struct FundEvent {
    pub op: Pubkey,
    pub batch_id: u64,
    pub index: u16,
    pub size: u64,
    pub destination: [u8; 20],
    pub approved: bool,
}

#[event]
pub struct ReleaseEvent {
    pub batch_id: u64,
    pub index: u16,
    pub size: u64,
    pub destination: [u8; 20],
    pub route: u8,
}

#[cfg(not(feature = "mainnet"))]
#[event]
pub struct ReturnEvent {
    pub destination: [u8; 20],
    pub amount: u64,
}

#[event]
pub struct ReclaimEvent {
    pub batch_id: u64,
    pub index: u16,
    pub size: u64,
    pub destination: [u8; 20],
    pub recipient: Pubkey,
}

#[event]
pub struct RolesEvent {
    pub operator: Pubkey,
    pub forward_fee_floor: u64,
    pub fast_fee_bps: u16,
}

#[event]
pub struct DenyEvent {
    pub address: Pubkey,
    pub denied: bool,
}

#[error_code]
pub enum ShieldError {
    #[msg("The pool mint must have 6 decimals")]
    BadMint,
    #[msg("Bad pool configuration")]
    BadConfig,
    #[msg("Below the minimum amount")]
    TooSmall,
    #[msg("This address may not deposit")]
    Denied,
    #[msg("The inbox is full")]
    InboxFull,
    #[msg("Cursor is past the end of the inbox")]
    BadCursor,
    #[msg("No unread inbox entries")]
    NothingToAbsorb,
    #[msg("The slot has a computation in flight")]
    SlotBusy,
    #[msg("Signer is not the slot owner")]
    NotOwner,
    #[msg("Not one of the pool's funding sizes")]
    NotASetSize,
    #[msg("Destination must be a non-zero address")]
    BadDestination,
    #[msg("Batch id is not the current or next window")]
    WrongBatch,
    #[msg("The batch is full")]
    BatchFull,
    #[msg("The batch window is still open or has pending computations")]
    BatchOpen,
    #[msg("No funding at this index")]
    BadIndex,
    #[msg("Funding already released")]
    AlreadyReleased,
    #[msg("This pool uses the other funding route")]
    WrongRoute,
    #[msg("The vault holds no unattributed USDC for this credit")]
    NothingToCredit,
    #[msg("The op is not pending")]
    NotPending,
    #[msg("The op is not stale yet")]
    NotStale,
    #[msg("A required account is missing or wrong")]
    MissingAccount,
    #[msg("Arithmetic overflow")]
    Overflow,
    #[msg("Some funding in this batch is not released yet")]
    BatchUnreleased,
    #[msg("The return is not signed by the funded address")]
    BadReturnSignature,
    #[msg("This funding can be reclaimed only after its batch has waited RECLAIM_WINDOWS windows")]
    ReclaimTooEarly,
    #[msg("Only the pool's operator may release this funding until RELEASE_GRACE_WINDOWS windows have passed")]
    ReleaseTooEarly,
    #[msg("max_fee is outside the pool's CCTP fee bounds")]
    FeeOutOfBounds,
    #[msg("Signer is not the program's upgrade authority")]
    NotUpgradeAuthority,
    #[msg("Signer is not the pool authority")]
    NotAuthority,
}

#[cfg(test)]
mod tests {
    use super::*;
    use ::arcium_anchor::solana_instructions_sysvar::{construct_instructions_data, store_current_index_checked};
    use anchor_lang::solana_program::instruction::{BorrowedAccountMeta, BorrowedInstruction};

    const SIGNER: [u8; 20] = [0xd1; 20];

    /// Instruction data of a secp256k1 verify of one signature with every part inside it, laid
    /// out as `Secp256k1Program.createInstructionWithEthAddress` does: offsets, address, signature
    /// plus recovery id, message. `own_index` is the instruction index each offset points at.
    fn secp_data(signer: &[u8; 20], message: &[u8], own_index: u8) -> Vec<u8> {
        let (eth_off, sig_off, msg_off) = (12u16, 32u16, 97u16);
        let mut d = vec![1u8];
        d.extend_from_slice(&sig_off.to_le_bytes());
        d.push(own_index);
        d.extend_from_slice(&eth_off.to_le_bytes());
        d.push(own_index);
        d.extend_from_slice(&msg_off.to_le_bytes());
        d.extend_from_slice(&(message.len() as u16).to_le_bytes());
        d.push(own_index);
        d.extend_from_slice(signer);
        d.extend_from_slice(&[0x5a; 65]);
        d.extend_from_slice(message);
        d
    }

    /// Runs `check_eth_signature` as the instruction at index 1, after `first`.
    fn check(first_program: &Pubkey, first_data: &[u8], signer: &[u8; 20], message: &[u8]) -> Result<()> {
        let this = crate::ID;
        let ixs = [
            BorrowedInstruction { program_id: first_program, accounts: vec![], data: first_data },
            BorrowedInstruction {
                program_id: &this,
                accounts: vec![BorrowedAccountMeta { pubkey: &this, is_signer: false, is_writable: false }],
                data: &[],
            },
        ];
        let mut data = construct_instructions_data(&ixs);
        store_current_index_checked(&mut data, 1).unwrap();
        let key = ::arcium_anchor::solana_instructions_sysvar::ID;
        let owner = Pubkey::default();
        let mut lamports = 0u64;
        let info = AccountInfo::new(&key, false, false, &mut lamports, &mut data, &owner, false);
        check_eth_signature(&info, signer, message)
    }

    #[test]
    fn eth_signature_must_be_the_named_signer_over_the_exact_message() {
        let m = b"credit".to_vec();
        assert!(check(&SECP256K1_PROGRAM_ID, &secp_data(&SIGNER, &m, 0), &SIGNER, &m).is_ok());
        // Another address, another message, an offset into another instruction, another program.
        assert!(check(&SECP256K1_PROGRAM_ID, &secp_data(&[0xd2; 20], &m, 0), &SIGNER, &m).is_err());
        assert!(check(&SECP256K1_PROGRAM_ID, &secp_data(&SIGNER, b"credix", 0), &SIGNER, &m).is_err());
        assert!(check(&SECP256K1_PROGRAM_ID, &secp_data(&SIGNER, &m, 1), &SIGNER, &m).is_err());
        assert!(check(&crate::ID, &secp_data(&SIGNER, &m, 0), &SIGNER, &m).is_err());
    }

    /// Shared vector with shield/relayer/test/shield.test.ts (`reclaimMessage`).
    #[test]
    fn reclaim_message_layout() {
        let m = reclaim_message(&Pubkey::new_from_array([7; 32]), 0x0102_0304_0506_0708, 0x0a0b, &Pubkey::new_from_array([9; 32]));
        let mut want = RECLAIM_DOMAIN.to_vec();
        want.extend_from_slice(&[7; 32]);
        want.extend_from_slice(&[8, 7, 6, 5, 4, 3, 2, 1]);
        want.extend_from_slice(&[0x0b, 0x0a]);
        want.extend_from_slice(&[9; 32]);
        assert_eq!(m, want);
        assert_eq!(m.len(), RECLAIM_DOMAIN.len() + 74);
    }

    #[test]
    fn strangers_release_only_after_the_grace() {
        assert!(!public_release_open(100, 101));
        assert!(public_release_open(100, 101 + RELEASE_GRACE_WINDOWS));
        assert!(!public_release_open(u64::MAX, u64::MAX));
        assert!(RELEASE_GRACE_WINDOWS < RECLAIM_WINDOWS);
    }

    /// The mainnet sizes with the default bounds (Iris quote of 2026-12-14). The operator's usual
    /// fee is Circle's formula, ceil(1.2 x bps part) + forwardFee.high.
    #[test]
    fn fee_bounds_with_mainnet_numbers() {
        let usdc = |n: u64| n * 1_000_000;
        let floor = |size| fee_floor(DEFAULT_FORWARD_FEE_FLOOR, DEFAULT_FAST_FEE_BPS, size);
        assert_eq!(floor(usdc(100)), 260_000);
        assert_eq!(floor(usdc(1_000)), 350_000);
        assert_eq!(floor(usdc(10_000)), 1_250_000);
        assert_eq!(fee_cap(floor(usdc(100)), usdc(100)), 1_000_000); // 1% binds
        assert_eq!(fee_cap(floor(usdc(1_000)), usdc(1_000)), 1_400_000); // 4x floor binds
        assert_eq!(fee_cap(floor(usdc(10_000)), usdc(10_000)), 5_000_000);
        for (size, quote) in [(usdc(100), 12_000 + 248_007), (usdc(1_000), 120_000 + 248_007), (usdc(10_000), 1_200_000 + 248_007)] {
            assert!(release_fee_ok(true, quote, floor(size), size), "operator quote {quote} for {size}");
        }
        let size = usdc(100);
        let (f, cap) = (floor(size), fee_cap(floor(size), size));
        assert!(!release_fee_ok(true, f - 1, f, size)); // under the floor
        assert!(!release_fee_ok(true, cap + 1, f, size)); // over the cap
        assert!(!release_fee_ok(true, 1, f, size));
        assert!(release_fee_ok(false, cap, f, size)); // a stranger pays exactly the cap
        assert!(!release_fee_ok(false, f, f, size) && !release_fee_ok(false, cap - 1, f, size));
        // Rounding up: 1 bps of 100.000001 USDC is 10,000.0001 base units.
        assert_eq!(fee_floor(0, 1, 100_000_001), 10_001);
        assert_eq!(fee_floor(u64::MAX, u16::MAX, u64::MAX), u64::MAX);
    }

    #[test]
    fn fee_bounds_must_fit_the_smallest_size() {
        let roles = |floor, bps| Roles { operator: Pubkey::default(), forward_fee_floor: floor, fast_fee_bps: bps, bump: 0 };
        assert!(fees_fit(&roles(DEFAULT_FORWARD_FEE_FLOOR, DEFAULT_FAST_FEE_BPS), 100_000_000));
        // 260,000 > 1% of 25 USDC: a 25 USDC size could never be released.
        assert!(!fees_fit(&roles(DEFAULT_FORWARD_FEE_FLOOR, DEFAULT_FAST_FEE_BPS), 25_000_000));
        assert!(!fees_fit(&roles(1_000_000, 1), 100_000_000));
        assert!(MIN_FORWARD_FEE <= DEFAULT_FORWARD_FEE_FLOOR);
    }

    /// The forwarder bytes are the network's CctpForwarder address (shield/CCTP.md section 1).
    #[test]
    fn forwarder_is_the_networks_cctp_forwarder() {
        let hex: String = cctp::FORWARDER[12..].iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(cctp::FORWARDER[..12], [0u8; 12]);
        #[cfg(feature = "mainnet")]
        {
            assert_eq!(hex, "b21d281dedb17ae5b501f6aa8256fe38c4e45757");
            assert_eq!(Pubkey::new_from_array(cctp::FORWARDER).to_string(), "1111111111113UvWyKptkHdpktZLvNRGvmiUS41t");
            assert_eq!(crate::ID.to_string(), "8e3gX4foSEe8nz3N3TCPU5h6dU2RqDZUyr9yhoPWpooc");
        }
        #[cfg(not(feature = "mainnet"))]
        {
            assert_eq!(hex, "02e39ecb8368b41bf68ff99ff351ac9864e5e2a2");
            assert_eq!(Pubkey::new_from_array(cctp::FORWARDER).to_string(), "1111111111113LQNmHLyj16TmRqzebDcxaEAWGH");
        }
    }

    #[test]
    fn reclaim_opens_only_after_the_waiting_windows() {
        assert!(!reclaim_open(100, 100));
        assert!(!reclaim_open(100, 100 + RECLAIM_WINDOWS));
        assert!(reclaim_open(100, 101 + RECLAIM_WINDOWS));
        assert!(!reclaim_open(u64::MAX, u64::MAX));
    }

    #[test]
    fn released_and_reclaimed_fundings_are_spent() {
        assert!(!funding_spent(0));
        assert!(!funding_spent(FUNDING_APPROVED));
        assert!(funding_spent(FUNDING_RELEASED));
        assert!(funding_spent(FUNDING_RECLAIMED));
    }
}
