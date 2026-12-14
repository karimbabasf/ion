//! Ion G2: hidden stops on an Arcium MXE. The contract (accounts, offsets, circuits, nonce rule,
//! events) is docs/g2-design.md; the why and the dead ends are program/NOTES.md.
use anchor_lang::prelude::*;
use arcium_anchor::prelude::*;
use arcium_client::idl::arcium::types::{CallbackAccount, CircuitSource, OffChainCircuitSource};
use arcium_macros::circuit_hash;

// One program id per deployment (config/networks.json): `--features mainnet` or `--features
// staging`, devnet otherwise.
#[cfg(all(feature = "mainnet", feature = "staging"))]
compile_error!("pick one network feature: mainnet or staging");
#[cfg(feature = "mainnet")]
declare_id!("ASBMKAvf1TUFLTGYreLryBrcr2irVg582y2hqNy2xGtn");
#[cfg(feature = "staging")]
declare_id!("BQFxp88SSkbkTQUAL1yvRrga7Eg9FhcCsjjibiWUC27N");
#[cfg(not(any(feature = "mainnet", feature = "staging")))]
declare_id!("BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU");

const COMP_DEF_OFFSET_ADD_STOP: u32 = comp_def_offset("add_stop");
const COMP_DEF_OFFSET_SEAL_TO_WATCHER: u32 = comp_def_offset("seal_to_watcher");
const COMP_DEF_OFFSET_RESEAL_ALL: u32 = comp_def_offset("reseal_all");
const COMP_DEF_OFFSET_CHECK: u32 = comp_def_offset("check");
const COMP_DEF_OFFSET_CANCEL_STOP: u32 = comp_def_offset("cancel_stop");
const COMP_DEF_OFFSET_STORE_SECRET: u32 = comp_def_offset("store_secret");
const COMP_DEF_OFFSET_SEAL_SECRET: u32 = comp_def_offset("seal_secret");

pub const MAX_COINS: usize = 4;
pub const RESEAL_BATCH: usize = 5;
pub const CHECK_BATCH: usize = 8;
/// Program nonces live at 2^64 and up; anything a client encrypts itself under a key that also
/// receives program outputs (the watcher's key) must use a nonce below 2^64.
pub const NONCE_START: u128 = 1u128 << 64;

pub const STOP_PENDING: u8 = 0;
pub const STOP_LIVE: u8 = 1;
pub const STOP_FIRED: u8 = 2;
pub const SECRET_EMPTY: u8 = 0;
pub const SECRET_PENDING: u8 = 1;
pub const SECRET_STORED: u8 = 2;

/// Pyth Core receiver (devnet and mainnet) and the Anchor discriminator of `PriceUpdateV2`.
pub const PYTH_RECEIVER_ID: Pubkey = pubkey!("rec5EKMGg6MxZYaMdyBfgwp4d5rB9T1VQH5pJv5LtFJ");
const PRICE_UPDATE_V2_DISCRIMINATOR: [u8; 8] = [34, 241, 35, 99, 157, 126, 244, 205];
/// A window price may be at most this old against the chain clock. The backstop window spans at
/// most one check period (60 s) plus a failed try or two; sponsored push accounts on mainnet sit
/// hours stale (BTC and ETH frozen 3.6 h on 2026-12-13), and this refuses them too.
pub const MAX_PRICE_AGE_S: i64 = 300;

// Byte offsets inside a Stop account (8-byte discriminator included). The watcher and the
// relayer read these; `stop_layout_matches_design` pins them to the Borsh layout.
pub const STOP_ID: usize = 8;
pub const STOP_STATUS: usize = 24;
pub const STOP_MASTER_NONCE: usize = 26;
pub const STOP_MASTER: usize = 42;
pub const STOP_SEALED_EPOCH: usize = 298;
pub const STOP_SEALED_NONCE: usize = 302;
pub const STOP_SEALED_INDEX: usize = 318;
pub const STOP_SEALED: usize = 319;
pub const STOP_CREATED_AT: usize = 383;
/// `Enc<Mxe, StopData>` as the Arx nodes read it: 16-byte nonce plus 8 ciphertexts.
pub const STOP_PACKED_LEN: u32 = 16 + 8 * 32;
/// `Enc<Mxe, [u128; 2]>` inside Secret: nonce at 9, two ciphertexts after it.
pub const SECRET_MASTER_NONCE: u32 = 9;
pub const SECRET_PACKED_LEN: u32 = 16 + 2 * 32;

#[arcium_program]
pub mod ion {
    use super::*;

    // ---------------------------------------------------------------- setup and roles

    /// Creates Config, Secret and Window. Only the program's upgrade authority may call it, so
    /// nobody can front-run the deploy and take the admin role.
    pub fn initialize(
        ctx: Context<Initialize>,
        admin: Pubkey,
        operator: Pubkey,
        coins: Vec<CoinInit>,
    ) -> Result<()> {
        require!(!coins.is_empty() && coins.len() <= MAX_COINS, IonError::BadCoins);
        for (i, a) in coins.iter().enumerate() {
            for b in coins.iter().skip(i + 1) {
                require!(a.pyth_feed != b.pyth_feed, IonError::BadCoins);
            }
        }
        let config = &mut ctx.accounts.config;
        config.admin = admin;
        config.operator = operator;
        config.bump = ctx.bumps.config;
        config.nonce_counter = NONCE_START;
        config.n_coins = coins.len() as u8;
        for (slot, c) in config.coins.iter_mut().zip(coins.iter()) {
            *slot = Coin {
                name: c.name,
                hl_asset: c.hl_asset,
                pyth_feed: c.pyth_feed,
                last_publish_time: 0,
            };
        }
        ctx.accounts.secret.status = SECRET_EMPTY;
        let window = &mut ctx.accounts.window;
        window.round = 0;
        window.coins = [WindowCoin::SENTINEL; MAX_COINS];
        Ok(())
    }

    /// Hands both roles to new keys (the relayer key on the watcher host, later a multisig).
    pub fn set_roles(ctx: Context<AdminOnly>, admin: Pubkey, operator: Pubkey) -> Result<()> {
        let config = &mut ctx.accounts.config;
        config.admin = admin;
        config.operator = operator;
        Ok(())
    }

    /// Registers an attested watcher key. Every stop and the secret must be sealed again for the
    /// new epoch before that watcher can use them.
    pub fn set_watcher(
        ctx: Context<AdminOnly>,
        x25519: [u8; 32],
        attestation_sha256: [u8; 32],
        pcr0: [u8; 48],
    ) -> Result<()> {
        require!(x25519 != [0u8; 32], IonError::BadWatcherKey);
        let config = &mut ctx.accounts.config;
        config.watcher_epoch = config
            .watcher_epoch
            .checked_add(1)
            .ok_or(IonError::Overflow)?;
        config.watcher_x25519 = x25519;
        config.watcher_attestation_sha256 = attestation_sha256;
        config.watcher_pcr0 = pcr0;
        config.watcher_set_at = Clock::get()?.unix_timestamp;
        emit!(WatcherSet {
            epoch: config.watcher_epoch,
            x25519,
        });
        Ok(())
    }

    /// Puts the secret back to empty (key rotation, or recovery from an aborted store_secret).
    pub fn reset_secret(ctx: Context<ResetSecret>) -> Result<()> {
        let secret = &mut ctx.accounts.secret;
        secret.status = SECRET_EMPTY;
        secret.master_nonce = 0;
        secret.master = [[0u8; 32]; 2];
        secret.sealed_epoch = 0;
        secret.sealed_nonce = 0;
        secret.sealed = [[0u8; 32]; 2];
        Ok(())
    }

    // ---------------------------------------------------------------- comp defs

    pub fn init_add_stop_comp_def(ctx: Context<InitAddStopCompDef>, url: String) -> Result<()> {
        init_computation_def(ctx.accounts, Some(off_chain(url, circuit_hash!("add_stop"))))
    }

    pub fn init_seal_to_watcher_comp_def(
        ctx: Context<InitSealToWatcherCompDef>,
        url: String,
    ) -> Result<()> {
        init_computation_def(
            ctx.accounts,
            Some(off_chain(url, circuit_hash!("seal_to_watcher"))),
        )
    }

    pub fn init_reseal_all_comp_def(ctx: Context<InitResealAllCompDef>, url: String) -> Result<()> {
        init_computation_def(ctx.accounts, Some(off_chain(url, circuit_hash!("reseal_all"))))
    }

    pub fn init_check_comp_def(ctx: Context<InitCheckCompDef>, url: String) -> Result<()> {
        init_computation_def(ctx.accounts, Some(off_chain(url, circuit_hash!("check"))))
    }

    pub fn init_cancel_stop_comp_def(
        ctx: Context<InitCancelStopCompDef>,
        url: String,
    ) -> Result<()> {
        init_computation_def(ctx.accounts, Some(off_chain(url, circuit_hash!("cancel_stop"))))
    }

    pub fn init_store_secret_comp_def(
        ctx: Context<InitStoreSecretCompDef>,
        url: String,
    ) -> Result<()> {
        init_computation_def(ctx.accounts, Some(off_chain(url, circuit_hash!("store_secret"))))
    }

    pub fn init_seal_secret_comp_def(
        ctx: Context<InitSealSecretCompDef>,
        url: String,
    ) -> Result<()> {
        init_computation_def(ctx.accounts, Some(off_chain(url, circuit_hash!("seal_secret"))))
    }

    // ---------------------------------------------------------------- add_stop

    /// Creates the Stop (pending) and queues `add_stop` on the phone's ciphertext. The program
    /// supplies the MXE nonce; the callback only accepts the output for that nonce.
    pub fn add_stop(
        ctx: Context<AddStop>,
        computation_offset: u64,
        id: [u8; 16],
        pubkey: [u8; 32],
        nonce: u128,
        cts: [[u8; 32]; 8],
    ) -> Result<()> {
        require!(nonce < NONCE_START, IonError::ClientNonce);
        let n = ctx.accounts.config.take_nonce()?;
        let stop = &mut ctx.accounts.stop;
        stop.id = id;
        stop.status = STOP_PENDING;
        stop.bump = ctx.bumps.stop;
        stop.master_nonce = n + 1;
        // A seal computation queued for an earlier stop at this address has a lower nonce.
        stop.sealed_nonce = n + 1;
        stop.created_at = Clock::get()?.unix_timestamp;
        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let args = ArgBuilder::new()
            .x25519_pubkey(pubkey)
            .plaintext_u128(nonce)
            .encrypted_u64(cts[0])
            .encrypted_u8(cts[1])
            .encrypted_bool(cts[2])
            .encrypted_bool(cts[3])
            .encrypted_bool(cts[4])
            .encrypted_u64(cts[5])
            .encrypted_u64(cts[6])
            .encrypted_u128(cts[7])
            .plaintext_u128(n)
            .build();
        let callback = AddStopCallback::callback_ix(
            computation_offset,
            &ctx.accounts.mxe_account,
            &[
                writable(ctx.accounts.config.key()),
                writable(ctx.accounts.stop.key()),
            ],
        )?;
        queue_computation(ctx.accounts, computation_offset, args, vec![callback], 1, 0, 0)
    }

    #[arcium_callback(encrypted_ix = "add_stop")]
    pub fn add_stop_callback(
        ctx: Context<AddStopCallback>,
        output: SignedComputationOutputs<AddStopOutput>,
    ) -> Result<()> {
        let Some(AddStopOutput { field_0: o }) = verified(
            output,
            &ctx.accounts.cluster_account,
            &ctx.accounts.computation_account,
        )?
        else {
            return Ok(());
        };
        let ai = ctx.remaining_accounts.first().ok_or(IonError::MissingAccount)?;
        if !is_stop(ai) {
            msg!("add_stop: stop account is gone");
            return Ok(());
        }
        let id = {
            let mut d = ai.try_borrow_mut_data()?;
            if d[STOP_STATUS] != STOP_PENDING || read_u128(&d, STOP_MASTER_NONCE) != o.nonce {
                msg!("add_stop: output does not belong to this pending stop");
                return Ok(());
            }
            for (k, ct) in o.ciphertexts.iter().enumerate() {
                d[STOP_MASTER + 32 * k..STOP_MASTER + 32 * (k + 1)].copy_from_slice(ct);
            }
            d[STOP_STATUS] = STOP_LIVE;
            read_id(&d)
        };
        let config = &mut ctx.accounts.config;
        config.live_stops = config.live_stops.saturating_add(1);
        emit!(StopStored { id });
        Ok(())
    }

    // ---------------------------------------------------------------- seal_stop

    /// Seals one live stop to the registered watcher key (index 0 of its own output).
    pub fn seal_stop(ctx: Context<SealStop>, computation_offset: u64) -> Result<()> {
        require!(ctx.accounts.stop.status == STOP_LIVE, IonError::StopNotLive);
        let config = &mut ctx.accounts.config;
        require!(config.watcher_epoch > 0, IonError::NoWatcher);
        let n = config.take_nonce()?;
        let watcher = config.watcher_x25519;
        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let args = ArgBuilder::new()
            .packed_account(
                ctx.accounts.stop.key(),
                STOP_MASTER_NONCE as u32,
                STOP_PACKED_LEN,
            )
            .x25519_pubkey(watcher)
            .plaintext_u128(n)
            .build();
        let callback = SealToWatcherCallback::callback_ix(
            computation_offset,
            &ctx.accounts.mxe_account,
            &[
                readonly(ctx.accounts.config.key()),
                writable(ctx.accounts.stop.key()),
            ],
        )?;
        queue_computation(ctx.accounts, computation_offset, args, vec![callback], 1, 0, 0)
    }

    #[arcium_callback(encrypted_ix = "seal_to_watcher")]
    pub fn seal_to_watcher_callback(
        ctx: Context<SealToWatcherCallback>,
        output: SignedComputationOutputs<SealToWatcherOutput>,
    ) -> Result<()> {
        let Some(SealToWatcherOutput { field_0: o }) = verified(
            output,
            &ctx.accounts.cluster_account,
            &ctx.accounts.computation_account,
        )?
        else {
            return Ok(());
        };
        let config = &ctx.accounts.config;
        if o.encryption_key != config.watcher_x25519 {
            msg!("seal_to_watcher: output key is not the current watcher key");
            return Ok(());
        }
        let ai = ctx.remaining_accounts.first().ok_or(IonError::MissingAccount)?;
        if let Some(id) = write_sealed(ai, config.watcher_epoch, o.nonce, 0, &o.ciphertexts)? {
            emit!(StopSealed {
                id,
                epoch: config.watcher_epoch,
            });
        }
        Ok(())
    }

    // ---------------------------------------------------------------- reseal

    /// Seals 1..5 live stops (remaining accounts) to the watcher in one computation; stop k
    /// gets sealed_index 2k. A short batch repeats the last stop in the circuit inputs.
    pub fn reseal(
        ctx: Context<Reseal>,
        computation_offset: u64,
    ) -> Result<()> {
        let stops = live_stop_keys(ctx.remaining_accounts, RESEAL_BATCH)?;
        let config = &mut ctx.accounts.config;
        require!(config.watcher_epoch > 0, IonError::NoWatcher);
        let n = config.take_nonce()?;
        let watcher = config.watcher_x25519;
        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let mut args = ArgBuilder::new();
        for k in 0..RESEAL_BATCH {
            let key = stops[k.min(stops.len() - 1)];
            args = args.packed_account(key, STOP_MASTER_NONCE as u32, STOP_PACKED_LEN);
        }
        let args = args.x25519_pubkey(watcher).plaintext_u128(n).build();
        let mut extra = vec![readonly(ctx.accounts.config.key())];
        extra.extend(stops.iter().map(|k| writable(*k)));
        let callback =
            ResealAllCallback::callback_ix(computation_offset, &ctx.accounts.mxe_account, &extra)?;
        queue_computation(ctx.accounts, computation_offset, args, vec![callback], 1, 0, 0)
    }

    #[arcium_callback(encrypted_ix = "reseal_all")]
    pub fn reseal_all_callback(
        ctx: Context<ResealAllCallback>,
        output: SignedComputationOutputs<ResealAllOutput>,
    ) -> Result<()> {
        let Some(ResealAllOutput { field_0: o }) = verified(
            output,
            &ctx.accounts.cluster_account,
            &ctx.accounts.computation_account,
        )?
        else {
            return Ok(());
        };
        let config = &ctx.accounts.config;
        if o.encryption_key != config.watcher_x25519 {
            msg!("reseal_all: output key is not the current watcher key");
            return Ok(());
        }
        for (k, ai) in ctx.remaining_accounts.iter().take(RESEAL_BATCH).enumerate() {
            let cts = [o.ciphertexts[2 * k], o.ciphertexts[2 * k + 1]];
            if let Some(id) =
                write_sealed(ai, config.watcher_epoch, o.nonce, (2 * k) as u8, &cts)?
            {
                emit!(StopSealed {
                    id,
                    epoch: config.watcher_epoch,
                });
            }
        }
        Ok(())
    }

    // ---------------------------------------------------------------- price window and check

    /// Writes the Window from Pyth pull updates: remaining accounts are (high, low)
    /// `PriceUpdateV2` pairs, one pair per updated coin. Each update must be owned by the Pyth
    /// receiver, fully verified, for that coin's feed, and newer than the coin's last window.
    /// Coins without a pair get the sentinel (high 0, low u64::MAX) and cannot fire this round.
    pub fn post_window(ctx: Context<PostWindow>) -> Result<()> {
        let pairs = ctx.remaining_accounts;
        require!(
            !pairs.is_empty() && pairs.len() % 2 == 0 && pairs.len() <= 2 * MAX_COINS,
            IonError::NoPrices
        );
        let config = &mut ctx.accounts.config;
        let window = &mut ctx.accounts.window;
        let n_coins = config.n_coins as usize;
        let now = Clock::get()?.unix_timestamp;
        let mut coins = [WindowCoin::SENTINEL; MAX_COINS];
        let mut seen = [false; MAX_COINS];
        for pair in pairs.chunks(2) {
            let hi = read_price_update(&pair[0])?;
            let lo = read_price_update(&pair[1])?;
            require!(hi.feed == lo.feed, IonError::FeedMismatch);
            require!(
                price_fresh(hi.publish_time, now) && price_fresh(lo.publish_time, now),
                IonError::PriceTooOld
            );
            let idx = config.coins[..n_coins]
                .iter()
                .position(|c| c.pyth_feed == hi.feed)
                .ok_or(IonError::UnknownFeed)?;
            require!(!seen[idx], IonError::DuplicateCoin);
            seen[idx] = true;
            let last = config.coins[idx].last_publish_time;
            require!(
                hi.publish_time > last && lo.publish_time > last,
                IonError::StalePrice
            );
            require!(hi.price >= lo.price, IonError::HighBelowLow);
            coins[idx] = WindowCoin {
                high: hi.price,
                low: lo.price,
                high_time: hi.publish_time,
                low_time: lo.publish_time,
            };
            config.coins[idx].last_publish_time = hi.publish_time.max(lo.publish_time);
        }
        window.coins = coins;
        window.round = window.round.checked_add(1).ok_or(IonError::Overflow)?;
        Ok(())
    }

    /// Checks 1..8 live stops (remaining accounts) against the current Window. A short batch
    /// repeats the last stop in the circuit inputs; the callback only reads bits 0..n.
    pub fn check(
        ctx: Context<Check>,
        computation_offset: u64,
    ) -> Result<()> {
        let stops = live_stop_keys(ctx.remaining_accounts, CHECK_BATCH)?;
        // A window may only judge stops that existed before its prices: the stop's coin is
        // secret, so every updated coin's high and low must be no older than every stop.
        let window = &ctx.accounts.window;
        let newest_stop = ctx
            .remaining_accounts
            .iter()
            .map(|ai| -> Result<i64> {
                let d = ai.try_borrow_data()?;
                Ok(i64::from_le_bytes(d[STOP_CREATED_AT..STOP_CREATED_AT + 8].try_into().unwrap()))
            })
            .collect::<Result<Vec<i64>>>()?
            .into_iter()
            .max()
            .unwrap_or(i64::MIN);
        for c in window.coins.iter().filter(|c| c.high_time != 0) {
            require!(
                c.high_time >= newest_stop && c.low_time >= newest_stop,
                IonError::WindowBeforeStop
            );
        }
        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let window = &ctx.accounts.window;
        let mut args = ArgBuilder::new();
        for k in 0..CHECK_BATCH {
            let key = stops[k.min(stops.len() - 1)];
            args = args.packed_account(key, STOP_MASTER_NONCE as u32, STOP_PACKED_LEN);
        }
        for c in window.coins.iter() {
            args = args.plaintext_u64(c.high);
        }
        for c in window.coins.iter() {
            args = args.plaintext_u64(c.low);
        }
        let args = args.build();
        let mut extra = vec![
            writable(ctx.accounts.config.key()),
            readonly(ctx.accounts.window.key()),
        ];
        extra.extend(stops.iter().map(|k| writable(*k)));
        let callback =
            CheckCallback::callback_ix(computation_offset, &ctx.accounts.mxe_account, &extra)?;
        queue_computation(ctx.accounts, computation_offset, args, vec![callback], 1, 0, 0)
    }

    #[arcium_callback(encrypted_ix = "check")]
    pub fn check_callback(
        ctx: Context<CheckCallback>,
        output: SignedComputationOutputs<CheckOutput>,
    ) -> Result<()> {
        let Some(CheckOutput { field_0: mask }) = verified(
            output,
            &ctx.accounts.cluster_account,
            &ctx.accounts.computation_account,
        )?
        else {
            return Ok(());
        };
        let mut ids = Vec::new();
        for (k, ai) in ctx.remaining_accounts.iter().take(CHECK_BATCH).enumerate() {
            if mask & (1u8 << k) == 0 || !is_stop(ai) {
                continue;
            }
            let mut d = ai.try_borrow_mut_data()?;
            if d[STOP_STATUS] == STOP_LIVE {
                d[STOP_STATUS] = STOP_FIRED;
                ids.push(read_id(&d));
            }
        }
        let config = &mut ctx.accounts.config;
        config.live_stops = config.live_stops.saturating_sub(ids.len() as u32);
        emit!(StopsFired {
            ids,
            round: ctx.accounts.window.round,
        });
        Ok(())
    }

    // ---------------------------------------------------------------- cancel and retire

    /// Queues the cancel-key comparison for one live stop.
    pub fn cancel_stop(
        ctx: Context<CancelStop>,
        computation_offset: u64,
        pubkey: [u8; 32],
        nonce: u128,
        ct: [u8; 32],
    ) -> Result<()> {
        require!(ctx.accounts.stop.status == STOP_LIVE, IonError::StopNotLive);
        require!(nonce < NONCE_START, IonError::ClientNonce);
        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let args = ArgBuilder::new()
            .packed_account(
                ctx.accounts.stop.key(),
                STOP_MASTER_NONCE as u32,
                STOP_PACKED_LEN,
            )
            .x25519_pubkey(pubkey)
            .plaintext_u128(nonce)
            .encrypted_u128(ct)
            .build();
        let callback = CancelStopCallback::callback_ix(
            computation_offset,
            &ctx.accounts.mxe_account,
            &[
                writable(ctx.accounts.config.key()),
                writable(ctx.accounts.stop.key()),
                writable(ctx.accounts.operator.key()),
            ],
        )?;
        queue_computation(ctx.accounts, computation_offset, args, vec![callback], 1, 0, 0)
    }

    #[arcium_callback(encrypted_ix = "cancel_stop")]
    pub fn cancel_stop_callback(
        ctx: Context<CancelStopCallback>,
        output: SignedComputationOutputs<CancelStopOutput>,
    ) -> Result<()> {
        let Some(CancelStopOutput { field_0: ok }) = verified(
            output,
            &ctx.accounts.cluster_account,
            &ctx.accounts.computation_account,
        )?
        else {
            return Ok(());
        };
        let (stop, rent_to) = match ctx.remaining_accounts {
            [stop, rent_to, ..] => (stop, rent_to),
            _ => return err!(IonError::MissingAccount),
        };
        if !is_stop(stop) {
            msg!("cancel_stop: stop account is gone");
            return Ok(());
        }
        let (id, status) = {
            let d = stop.try_borrow_data()?;
            (read_id(&d), d[STOP_STATUS])
        };
        if !ok {
            emit!(CancelRejected { id });
            return Ok(());
        }
        if status == STOP_LIVE {
            let config = &mut ctx.accounts.config;
            config.live_stops = config.live_stops.saturating_sub(1);
        }
        close_account(stop, rent_to)?;
        emit!(StopCancelled { id });
        Ok(())
    }

    /// Closes a stop that fired (watcher or backstop) or that was left pending by an aborted
    /// add_stop. Rent goes to the operator.
    pub fn retire_stop(ctx: Context<RetireStop>) -> Result<()> {
        let id = ctx.accounts.stop.id;
        if ctx.accounts.stop.status == STOP_LIVE {
            let config = &mut ctx.accounts.config;
            config.live_stops = config.live_stops.saturating_sub(1);
        }
        emit!(StopRetired { id });
        Ok(())
    }

    // ---------------------------------------------------------------- watcher secret

    /// Stores the watcher's trade-key seed under the MXE key. Write once: Secret must be empty.
    pub fn store_secret(
        ctx: Context<StoreSecret>,
        computation_offset: u64,
        pubkey: [u8; 32],
        nonce: u128,
        cts: [[u8; 32]; 2],
    ) -> Result<()> {
        require!(
            ctx.accounts.secret.status == SECRET_EMPTY,
            IonError::SecretNotEmpty
        );
        require!(nonce < NONCE_START, IonError::ClientNonce);
        let n = ctx.accounts.config.take_nonce()?;
        let secret = &mut ctx.accounts.secret;
        secret.status = SECRET_PENDING;
        secret.master_nonce = n + 1;
        // A seal_secret queued before a reset has a lower nonce and cannot land on this seed.
        secret.sealed_nonce = n + 1;
        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let args = ArgBuilder::new()
            .x25519_pubkey(pubkey)
            .plaintext_u128(nonce)
            .encrypted_u128(cts[0])
            .encrypted_u128(cts[1])
            .plaintext_u128(n)
            .build();
        let callback = StoreSecretCallback::callback_ix(
            computation_offset,
            &ctx.accounts.mxe_account,
            &[writable(ctx.accounts.secret.key())],
        )?;
        queue_computation(ctx.accounts, computation_offset, args, vec![callback], 1, 0, 0)
    }

    #[arcium_callback(encrypted_ix = "store_secret")]
    pub fn store_secret_callback(
        ctx: Context<StoreSecretCallback>,
        output: SignedComputationOutputs<StoreSecretOutput>,
    ) -> Result<()> {
        let Some(StoreSecretOutput { field_0: o }) = verified(
            output,
            &ctx.accounts.cluster_account,
            &ctx.accounts.computation_account,
        )?
        else {
            return Ok(());
        };
        let secret = &mut ctx.accounts.secret;
        if secret.status != SECRET_PENDING || secret.master_nonce != o.nonce {
            msg!("store_secret: output does not belong to the pending secret");
            return Ok(());
        }
        secret.master = o.ciphertexts;
        secret.status = SECRET_STORED;
        emit!(SecretStored {});
        Ok(())
    }

    /// Seals the stored seed to the registered watcher key.
    pub fn seal_secret(ctx: Context<SealSecret>, computation_offset: u64) -> Result<()> {
        require!(
            ctx.accounts.secret.status == SECRET_STORED,
            IonError::SecretNotStored
        );
        let config = &mut ctx.accounts.config;
        require!(config.watcher_epoch > 0, IonError::NoWatcher);
        let n = config.take_nonce()?;
        let watcher = config.watcher_x25519;
        ctx.accounts.sign_pda_account.bump = ctx.bumps.sign_pda_account;
        let args = ArgBuilder::new()
            .packed_account(
                ctx.accounts.secret.key(),
                SECRET_MASTER_NONCE,
                SECRET_PACKED_LEN,
            )
            .x25519_pubkey(watcher)
            .plaintext_u128(n)
            .build();
        let callback = SealSecretCallback::callback_ix(
            computation_offset,
            &ctx.accounts.mxe_account,
            &[
                readonly(ctx.accounts.config.key()),
                writable(ctx.accounts.secret.key()),
            ],
        )?;
        queue_computation(ctx.accounts, computation_offset, args, vec![callback], 1, 0, 0)
    }

    #[arcium_callback(encrypted_ix = "seal_secret")]
    pub fn seal_secret_callback(
        ctx: Context<SealSecretCallback>,
        output: SignedComputationOutputs<SealSecretOutput>,
    ) -> Result<()> {
        let Some(SealSecretOutput { field_0: o }) = verified(
            output,
            &ctx.accounts.cluster_account,
            &ctx.accounts.computation_account,
        )?
        else {
            return Ok(());
        };
        let epoch = ctx.accounts.config.watcher_epoch;
        if o.encryption_key != ctx.accounts.config.watcher_x25519 {
            msg!("seal_secret: output key is not the current watcher key");
            return Ok(());
        }
        let secret = &mut ctx.accounts.secret;
        if secret.status != SECRET_STORED || o.nonce <= secret.sealed_nonce {
            msg!("seal_secret: secret not stored or a newer seal already landed");
            return Ok(());
        }
        secret.sealed_epoch = epoch;
        secret.sealed_nonce = o.nonce;
        secret.sealed = o.ciphertexts;
        emit!(SecretSealed { epoch });
        Ok(())
    }
}

// -------------------------------------------------------------------- helpers

fn off_chain(url: String, hash: [u8; 32]) -> CircuitSource {
    CircuitSource::OffChain(OffChainCircuitSource { source: url, hash })
}

fn writable(pubkey: Pubkey) -> CallbackAccount {
    CallbackAccount {
        pubkey,
        is_writable: true,
    }
}

fn readonly(pubkey: Pubkey) -> CallbackAccount {
    CallbackAccount {
        pubkey,
        is_writable: false,
    }
}

/// `Some(output)` for a verified success, `None` for an aborted computation (nothing changes
/// and the callback lands, so the computation's rent stays claimable). A bad BLS signature is
/// an error.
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

fn is_stop(ai: &AccountInfo) -> bool {
    ai.owner == &crate::ID
        && ai.data_len() == Stop::SIZE
        && ai
            .try_borrow_data()
            .map(|d| &d[..8] == Stop::DISCRIMINATOR)
            .unwrap_or(false)
}

fn read_id(d: &[u8]) -> [u8; 16] {
    d[STOP_ID..STOP_ID + 16].try_into().unwrap()
}

fn read_u128(d: &[u8], at: usize) -> u128 {
    u128::from_le_bytes(d[at..at + 16].try_into().unwrap())
}

/// Validates 1..=max remaining accounts as distinct live Stops and returns their keys.
fn live_stop_keys(accounts: &[AccountInfo], max: usize) -> Result<Vec<Pubkey>> {
    require!(
        !accounts.is_empty() && accounts.len() <= max,
        IonError::BatchSize
    );
    let mut keys: Vec<Pubkey> = Vec::with_capacity(accounts.len());
    for ai in accounts {
        require!(is_stop(ai), IonError::BadStopAccount);
        require!(
            ai.try_borrow_data()?[STOP_STATUS] == STOP_LIVE,
            IonError::StopNotLive
        );
        require!(!keys.contains(ai.key), IonError::DuplicateStop);
        keys.push(*ai.key);
    }
    Ok(keys)
}

/// Writes a sealed copy into a stop that still exists and is not pending, unless a newer seal
/// (higher program nonce) is already there. Returns the stop id when it wrote.
fn write_sealed(
    ai: &AccountInfo,
    epoch: u32,
    nonce: u128,
    index: u8,
    cts: &[[u8; 32]; 2],
) -> Result<Option<[u8; 16]>> {
    if !is_stop(ai) {
        msg!("seal: stop account is gone");
        return Ok(None);
    }
    let mut d = ai.try_borrow_mut_data()?;
    if d[STOP_STATUS] == STOP_PENDING || nonce <= read_u128(&d, STOP_SEALED_NONCE) {
        msg!("seal: stop pending or a newer seal already landed");
        return Ok(None);
    }
    d[STOP_SEALED_EPOCH..STOP_SEALED_EPOCH + 4].copy_from_slice(&epoch.to_le_bytes());
    d[STOP_SEALED_NONCE..STOP_SEALED_NONCE + 16].copy_from_slice(&nonce.to_le_bytes());
    d[STOP_SEALED_INDEX] = index;
    d[STOP_SEALED..STOP_SEALED + 32].copy_from_slice(&cts[0]);
    d[STOP_SEALED + 32..STOP_SEALED + 64].copy_from_slice(&cts[1]);
    Ok(Some(read_id(&d)))
}

/// Same steps as Anchor's `close`, for an account reached through remaining accounts.
fn close_account<'info>(ai: &AccountInfo<'info>, to: &AccountInfo<'info>) -> Result<()> {
    let lamports = ai.lamports();
    **to.try_borrow_mut_lamports()? = to
        .lamports()
        .checked_add(lamports)
        .ok_or(IonError::Overflow)?;
    **ai.try_borrow_mut_lamports()? = 0;
    ai.assign(&System::id());
    ai.resize(0).map_err(Into::into)
}

struct PythPrice {
    feed: [u8; 32],
    /// price * 1e8
    price: u64,
    publish_time: i64,
}

/// Reads a Pyth `PriceUpdateV2` (Borsh): discriminator 8, write_authority 32, verification
/// level (Full = one byte, 1), then feed_id 32, price i64, conf u64, exponent i32,
/// publish_time i64, ... Partial verification is rejected.
fn read_price_update(ai: &AccountInfo) -> Result<PythPrice> {
    require_keys_eq!(*ai.owner, PYTH_RECEIVER_ID, IonError::NotPythAccount);
    let d = ai.try_borrow_data()?;
    require!(
        d.len() >= 133 && d[..8] == PRICE_UPDATE_V2_DISCRIMINATOR,
        IonError::NotPythAccount
    );
    require!(d[40] == 1, IonError::PartialVerification);
    let feed: [u8; 32] = d[41..73].try_into().unwrap();
    let price = i64::from_le_bytes(d[73..81].try_into().unwrap());
    let exponent = i32::from_le_bytes(d[89..93].try_into().unwrap());
    let publish_time = i64::from_le_bytes(d[93..101].try_into().unwrap());
    require!(price > 0, IonError::BadPrice);
    Ok(PythPrice {
        feed,
        price: to_e8(price as u64, exponent)?,
        publish_time,
    })
}

/// A price published at most MAX_PRICE_AGE_S before the chain clock. A publish time ahead of the
/// clock passes: the chain clock runs a second or two behind wall time.
pub fn price_fresh(publish_time: i64, now: i64) -> bool {
    now.saturating_sub(publish_time) <= MAX_PRICE_AGE_S
}

/// price * 10^exponent expressed as an integer number of 1e-8 units.
fn to_e8(price: u64, exponent: i32) -> Result<u64> {
    let shift = exponent.checked_add(8).ok_or(IonError::BadPrice)?;
    let scaled = if shift >= 0 {
        10u64
            .checked_pow(shift as u32)
            .and_then(|f| price.checked_mul(f))
    } else {
        10u64.checked_pow(shift.unsigned_abs()).map(|f| price / f)
    };
    let scaled = scaled.ok_or(IonError::BadPrice)?;
    require!(scaled > 0, IonError::BadPrice);
    Ok(scaled)
}

// -------------------------------------------------------------------- state

#[derive(AnchorSerialize, AnchorDeserialize, Clone, Copy, Default)]
pub struct Coin {
    pub name: [u8; 8],
    pub hl_asset: u32,
    pub pyth_feed: [u8; 32],
    pub last_publish_time: i64,
}

#[derive(AnchorSerialize, AnchorDeserialize, Clone)]
pub struct CoinInit {
    pub name: [u8; 8],
    pub hl_asset: u32,
    pub pyth_feed: [u8; 32],
}

#[account]
pub struct Config {
    pub admin: Pubkey,
    pub operator: Pubkey,
    pub bump: u8,
    pub watcher_x25519: [u8; 32],
    pub watcher_epoch: u32,
    pub watcher_attestation_sha256: [u8; 32],
    pub watcher_pcr0: [u8; 48],
    pub watcher_set_at: i64,
    pub nonce_counter: u128,
    pub coins: [Coin; MAX_COINS],
    pub n_coins: u8,
    pub live_stops: u32,
}

impl Config {
    pub const SIZE: usize = 8 + 32 + 32 + 1 + 32 + 4 + 32 + 48 + 8 + 16 + MAX_COINS * 52 + 1 + 4;

    /// The MXE or watcher nonce for one computation; its output uses this plus one.
    fn take_nonce(&mut self) -> Result<u128> {
        let n = self.nonce_counter;
        self.nonce_counter = n.checked_add(2).ok_or(IonError::Overflow)?;
        Ok(n)
    }
}

#[account]
pub struct Stop {
    pub id: [u8; 16],
    pub status: u8,
    pub bump: u8,
    pub master_nonce: u128,
    pub master: [[u8; 32]; 8],
    pub sealed_epoch: u32,
    pub sealed_nonce: u128,
    pub sealed_index: u8,
    pub sealed: [[u8; 32]; 2],
    pub created_at: i64,
}

impl Stop {
    pub const SIZE: usize = 391;
}

#[account]
pub struct Secret {
    pub status: u8,
    pub master_nonce: u128,
    pub master: [[u8; 32]; 2],
    pub sealed_epoch: u32,
    pub sealed_nonce: u128,
    pub sealed: [[u8; 32]; 2],
}

impl Secret {
    pub const SIZE: usize = 8 + 1 + 16 + 64 + 4 + 16 + 64;
}

#[derive(AnchorSerialize, AnchorDeserialize, Clone, Copy)]
pub struct WindowCoin {
    pub high: u64,
    pub low: u64,
    pub high_time: i64,
    pub low_time: i64,
}

impl WindowCoin {
    pub const SENTINEL: WindowCoin = WindowCoin {
        high: 0,
        low: u64::MAX,
        high_time: 0,
        low_time: 0,
    };
}

#[account]
pub struct Window {
    pub round: u64,
    pub coins: [WindowCoin; MAX_COINS],
}

impl Window {
    pub const SIZE: usize = 8 + 8 + MAX_COINS * 32;
}

// -------------------------------------------------------------------- setup accounts

#[derive(Accounts)]
pub struct Initialize<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    #[account(init, payer = payer, space = Config::SIZE, seeds = [b"config"], bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(init, payer = payer, space = Secret::SIZE, seeds = [b"secret"], bump)]
    pub secret: Box<Account<'info, Secret>>,
    #[account(init, payer = payer, space = Window::SIZE, seeds = [b"window"], bump)]
    pub window: Box<Account<'info, Window>>,
    #[account(
        constraint = program.programdata_address()? == Some(program_data.key())
            @ IonError::NotUpgradeAuthority
    )]
    pub program: Program<'info, crate::program::Ion>,
    #[account(
        constraint = program_data.upgrade_authority_address == Some(payer.key())
            @ IonError::NotUpgradeAuthority
    )]
    pub program_data: Account<'info, ProgramData>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct AdminOnly<'info> {
    pub admin: Signer<'info>,
    #[account(mut, seeds = [b"config"], bump = config.bump, has_one = admin @ IonError::NotAdmin)]
    pub config: Box<Account<'info, Config>>,
}

#[derive(Accounts)]
pub struct ResetSecret<'info> {
    pub admin: Signer<'info>,
    #[account(seeds = [b"config"], bump = config.bump, has_one = admin @ IonError::NotAdmin)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, seeds = [b"secret"], bump)]
    pub secret: Box<Account<'info, Secret>>,
}

#[derive(Accounts)]
pub struct PostWindow<'info> {
    pub operator: Signer<'info>,
    #[account(mut, seeds = [b"config"], bump = config.bump, has_one = operator @ IonError::NotOperator)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, seeds = [b"window"], bump)]
    pub window: Box<Account<'info, Window>>,
}

#[derive(Accounts)]
pub struct RetireStop<'info> {
    #[account(mut)]
    pub operator: Signer<'info>,
    #[account(mut, seeds = [b"config"], bump = config.bump, has_one = operator @ IonError::NotOperator)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, seeds = [b"stop", stop.id.as_ref()], bump = stop.bump, close = operator)]
    pub stop: Box<Account<'info, Stop>>,
}

// -------------------------------------------------------------------- comp def accounts

#[init_computation_definition_accounts("add_stop", admin)]
#[derive(Accounts)]
pub struct InitAddStopCompDef<'info> {
    #[account(mut)]
    pub admin: Signer<'info>,
    #[account(seeds = [b"config"], bump = config.bump, has_one = admin @ IonError::NotAdmin)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: comp_def_account, checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: address_lookup_table, checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: lut_program is the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

#[init_computation_definition_accounts("seal_to_watcher", admin)]
#[derive(Accounts)]
pub struct InitSealToWatcherCompDef<'info> {
    #[account(mut)]
    pub admin: Signer<'info>,
    #[account(seeds = [b"config"], bump = config.bump, has_one = admin @ IonError::NotAdmin)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: comp_def_account, checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: address_lookup_table, checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: lut_program is the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

#[init_computation_definition_accounts("reseal_all", admin)]
#[derive(Accounts)]
pub struct InitResealAllCompDef<'info> {
    #[account(mut)]
    pub admin: Signer<'info>,
    #[account(seeds = [b"config"], bump = config.bump, has_one = admin @ IonError::NotAdmin)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: comp_def_account, checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: address_lookup_table, checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: lut_program is the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

#[init_computation_definition_accounts("check", admin)]
#[derive(Accounts)]
pub struct InitCheckCompDef<'info> {
    #[account(mut)]
    pub admin: Signer<'info>,
    #[account(seeds = [b"config"], bump = config.bump, has_one = admin @ IonError::NotAdmin)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: comp_def_account, checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: address_lookup_table, checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: lut_program is the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

#[init_computation_definition_accounts("cancel_stop", admin)]
#[derive(Accounts)]
pub struct InitCancelStopCompDef<'info> {
    #[account(mut)]
    pub admin: Signer<'info>,
    #[account(seeds = [b"config"], bump = config.bump, has_one = admin @ IonError::NotAdmin)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: comp_def_account, checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: address_lookup_table, checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: lut_program is the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

#[init_computation_definition_accounts("store_secret", admin)]
#[derive(Accounts)]
pub struct InitStoreSecretCompDef<'info> {
    #[account(mut)]
    pub admin: Signer<'info>,
    #[account(seeds = [b"config"], bump = config.bump, has_one = admin @ IonError::NotAdmin)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: comp_def_account, checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: address_lookup_table, checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: lut_program is the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

#[init_computation_definition_accounts("seal_secret", admin)]
#[derive(Accounts)]
pub struct InitSealSecretCompDef<'info> {
    #[account(mut)]
    pub admin: Signer<'info>,
    #[account(seeds = [b"config"], bump = config.bump, has_one = admin @ IonError::NotAdmin)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut)]
    /// CHECK: comp_def_account, checked by the arcium program.
    pub comp_def_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_mxe_lut_pda!(mxe_account.lut_offset_slot))]
    /// CHECK: address_lookup_table, checked by the arcium program.
    pub address_lookup_table: UncheckedAccount<'info>,
    #[account(address = LUT_PROGRAM_ID)]
    /// CHECK: lut_program is the Address Lookup Table program.
    pub lut_program: UncheckedAccount<'info>,
    pub arcium_program: Program<'info, Arcium>,
    pub system_program: Program<'info, System>,
}

// -------------------------------------------------------------------- queue accounts
//
// Each queue struct: the operator (or admin) signs and pays, Config is checked by seeds and
// role, then Arcium's standard queue accounts (same shapes as the G0 spike).

#[queue_computation_accounts("add_stop", operator)]
#[derive(Accounts)]
#[instruction(computation_offset: u64, id: [u8; 16])]
pub struct AddStop<'info> {
    #[account(mut)]
    pub operator: Signer<'info>,
    #[account(mut, seeds = [b"config"], bump = config.bump, has_one = operator @ IonError::NotOperator)]
    pub config: Box<Account<'info, Config>>,
    #[account(init, payer = operator, space = Stop::SIZE, seeds = [b"stop", id.as_ref()], bump)]
    pub stop: Box<Account<'info, Stop>>,
    #[account(
        init_if_needed,
        space = 9,
        payer = operator,
        seeds = [&SIGN_PDA_SEED],
        bump,
        address = derive_sign_pda!(),
    )]
    pub sign_pda_account: Account<'info, ArciumSignerAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: mempool_account, checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: executing_pool, checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: computation_account, checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_ADD_STOP))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Account<'info, FeePool>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Account<'info, ClockAccount>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

#[queue_computation_accounts("seal_to_watcher", operator)]
#[derive(Accounts)]
#[instruction(computation_offset: u64)]
pub struct SealStop<'info> {
    #[account(mut)]
    pub operator: Signer<'info>,
    #[account(mut, seeds = [b"config"], bump = config.bump, has_one = operator @ IonError::NotOperator)]
    pub config: Box<Account<'info, Config>>,
    #[account(seeds = [b"stop", stop.id.as_ref()], bump = stop.bump)]
    pub stop: Box<Account<'info, Stop>>,
    #[account(
        init_if_needed,
        space = 9,
        payer = operator,
        seeds = [&SIGN_PDA_SEED],
        bump,
        address = derive_sign_pda!(),
    )]
    pub sign_pda_account: Account<'info, ArciumSignerAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: mempool_account, checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: executing_pool, checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: computation_account, checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_SEAL_TO_WATCHER))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Account<'info, FeePool>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Account<'info, ClockAccount>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

#[queue_computation_accounts("reseal_all", operator)]
#[derive(Accounts)]
#[instruction(computation_offset: u64)]
pub struct Reseal<'info> {
    #[account(mut)]
    pub operator: Signer<'info>,
    #[account(mut, seeds = [b"config"], bump = config.bump, has_one = operator @ IonError::NotOperator)]
    pub config: Box<Account<'info, Config>>,
    #[account(
        init_if_needed,
        space = 9,
        payer = operator,
        seeds = [&SIGN_PDA_SEED],
        bump,
        address = derive_sign_pda!(),
    )]
    pub sign_pda_account: Account<'info, ArciumSignerAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: mempool_account, checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: executing_pool, checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: computation_account, checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_RESEAL_ALL))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Account<'info, FeePool>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Account<'info, ClockAccount>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

#[queue_computation_accounts("check", operator)]
#[derive(Accounts)]
#[instruction(computation_offset: u64)]
pub struct Check<'info> {
    #[account(mut)]
    pub operator: Signer<'info>,
    #[account(seeds = [b"config"], bump = config.bump, has_one = operator @ IonError::NotOperator)]
    pub config: Box<Account<'info, Config>>,
    #[account(seeds = [b"window"], bump)]
    pub window: Box<Account<'info, Window>>,
    #[account(
        init_if_needed,
        space = 9,
        payer = operator,
        seeds = [&SIGN_PDA_SEED],
        bump,
        address = derive_sign_pda!(),
    )]
    pub sign_pda_account: Account<'info, ArciumSignerAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: mempool_account, checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: executing_pool, checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: computation_account, checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_CHECK))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Account<'info, FeePool>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Account<'info, ClockAccount>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

#[queue_computation_accounts("cancel_stop", operator)]
#[derive(Accounts)]
#[instruction(computation_offset: u64)]
pub struct CancelStop<'info> {
    #[account(mut)]
    pub operator: Signer<'info>,
    #[account(seeds = [b"config"], bump = config.bump, has_one = operator @ IonError::NotOperator)]
    pub config: Box<Account<'info, Config>>,
    #[account(seeds = [b"stop", stop.id.as_ref()], bump = stop.bump)]
    pub stop: Box<Account<'info, Stop>>,
    #[account(
        init_if_needed,
        space = 9,
        payer = operator,
        seeds = [&SIGN_PDA_SEED],
        bump,
        address = derive_sign_pda!(),
    )]
    pub sign_pda_account: Account<'info, ArciumSignerAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: mempool_account, checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: executing_pool, checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: computation_account, checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_CANCEL_STOP))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Account<'info, FeePool>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Account<'info, ClockAccount>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

#[queue_computation_accounts("store_secret", admin)]
#[derive(Accounts)]
#[instruction(computation_offset: u64)]
pub struct StoreSecret<'info> {
    #[account(mut)]
    pub admin: Signer<'info>,
    #[account(mut, seeds = [b"config"], bump = config.bump, has_one = admin @ IonError::NotAdmin)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, seeds = [b"secret"], bump)]
    pub secret: Box<Account<'info, Secret>>,
    #[account(
        init_if_needed,
        space = 9,
        payer = admin,
        seeds = [&SIGN_PDA_SEED],
        bump,
        address = derive_sign_pda!(),
    )]
    pub sign_pda_account: Account<'info, ArciumSignerAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: mempool_account, checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: executing_pool, checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: computation_account, checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_STORE_SECRET))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Account<'info, FeePool>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Account<'info, ClockAccount>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

#[queue_computation_accounts("seal_secret", operator)]
#[derive(Accounts)]
#[instruction(computation_offset: u64)]
pub struct SealSecret<'info> {
    #[account(mut)]
    pub operator: Signer<'info>,
    #[account(mut, seeds = [b"config"], bump = config.bump, has_one = operator @ IonError::NotOperator)]
    pub config: Box<Account<'info, Config>>,
    #[account(seeds = [b"secret"], bump)]
    pub secret: Box<Account<'info, Secret>>,
    #[account(
        init_if_needed,
        space = 9,
        payer = operator,
        seeds = [&SIGN_PDA_SEED],
        bump,
        address = derive_sign_pda!(),
    )]
    pub sign_pda_account: Account<'info, ArciumSignerAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Box<Account<'info, MXEAccount>>,
    #[account(mut, address = derive_mempool_pda!(mxe_account))]
    /// CHECK: mempool_account, checked by the arcium program.
    pub mempool_account: UncheckedAccount<'info>,
    #[account(mut, address = derive_execpool_pda!(mxe_account))]
    /// CHECK: executing_pool, checked by the arcium program.
    pub executing_pool: UncheckedAccount<'info>,
    #[account(mut, address = derive_comp_pda!(computation_offset, mxe_account))]
    /// CHECK: computation_account, checked by the arcium program.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_SEAL_SECRET))]
    pub comp_def_account: Box<Account<'info, ComputationDefinitionAccount>>,
    #[account(mut, address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Box<Account<'info, Cluster>>,
    #[account(mut, address = ARCIUM_FEE_POOL_ACCOUNT_ADDRESS)]
    pub pool_account: Account<'info, FeePool>,
    #[account(mut, address = ARCIUM_CLOCK_ACCOUNT_ADDRESS)]
    pub clock_account: Account<'info, ClockAccount>,
    pub system_program: Program<'info, System>,
    pub arcium_program: Program<'info, Arcium>,
}

// -------------------------------------------------------------------- callback accounts
//
// The first six fields are Arcium's; the rest must match, in order, the extra accounts the
// queue instruction registered. Stops and rent recipients ride in remaining accounts.

#[callback_accounts("add_stop")]
#[derive(Accounts)]
pub struct AddStopCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_ADD_STOP))]
    pub comp_def_account: Account<'info, ComputationDefinitionAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Account<'info, MXEAccount>,
    /// CHECK: address is validated by the Arcium program; verify_output reads slot data from it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Account<'info, Cluster>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: instructions_sysvar, checked by the account constraint
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(mut, seeds = [b"config"], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
}

#[callback_accounts("seal_to_watcher")]
#[derive(Accounts)]
pub struct SealToWatcherCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_SEAL_TO_WATCHER))]
    pub comp_def_account: Account<'info, ComputationDefinitionAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Account<'info, MXEAccount>,
    /// CHECK: address is validated by the Arcium program; verify_output reads slot data from it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Account<'info, Cluster>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: instructions_sysvar, checked by the account constraint
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(seeds = [b"config"], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
}

#[callback_accounts("reseal_all")]
#[derive(Accounts)]
pub struct ResealAllCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_RESEAL_ALL))]
    pub comp_def_account: Account<'info, ComputationDefinitionAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Account<'info, MXEAccount>,
    /// CHECK: address is validated by the Arcium program; verify_output reads slot data from it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Account<'info, Cluster>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: instructions_sysvar, checked by the account constraint
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(seeds = [b"config"], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
}

#[callback_accounts("check")]
#[derive(Accounts)]
pub struct CheckCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_CHECK))]
    pub comp_def_account: Account<'info, ComputationDefinitionAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Account<'info, MXEAccount>,
    /// CHECK: address is validated by the Arcium program; verify_output reads slot data from it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Account<'info, Cluster>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: instructions_sysvar, checked by the account constraint
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(mut, seeds = [b"config"], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(seeds = [b"window"], bump)]
    pub window: Box<Account<'info, Window>>,
}

#[callback_accounts("cancel_stop")]
#[derive(Accounts)]
pub struct CancelStopCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_CANCEL_STOP))]
    pub comp_def_account: Account<'info, ComputationDefinitionAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Account<'info, MXEAccount>,
    /// CHECK: address is validated by the Arcium program; verify_output reads slot data from it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Account<'info, Cluster>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: instructions_sysvar, checked by the account constraint
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(mut, seeds = [b"config"], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
}

#[callback_accounts("store_secret")]
#[derive(Accounts)]
pub struct StoreSecretCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_STORE_SECRET))]
    pub comp_def_account: Account<'info, ComputationDefinitionAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Account<'info, MXEAccount>,
    /// CHECK: address is validated by the Arcium program; verify_output reads slot data from it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Account<'info, Cluster>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: instructions_sysvar, checked by the account constraint
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(mut, seeds = [b"secret"], bump)]
    pub secret: Box<Account<'info, Secret>>,
}

#[callback_accounts("seal_secret")]
#[derive(Accounts)]
pub struct SealSecretCallback<'info> {
    pub arcium_program: Program<'info, Arcium>,
    #[account(address = derive_comp_def_pda!(COMP_DEF_OFFSET_SEAL_SECRET))]
    pub comp_def_account: Account<'info, ComputationDefinitionAccount>,
    #[account(address = derive_mxe_pda!())]
    pub mxe_account: Account<'info, MXEAccount>,
    /// CHECK: address is validated by the Arcium program; verify_output reads slot data from it.
    pub computation_account: UncheckedAccount<'info>,
    #[account(address = derive_cluster_pda!(mxe_account))]
    pub cluster_account: Account<'info, Cluster>,
    #[account(address = ::arcium_anchor::solana_instructions_sysvar::ID)]
    /// CHECK: instructions_sysvar, checked by the account constraint
    pub instructions_sysvar: UncheckedAccount<'info>,
    #[account(seeds = [b"config"], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, seeds = [b"secret"], bump)]
    pub secret: Box<Account<'info, Secret>>,
}

// -------------------------------------------------------------------- events and errors

#[event]
pub struct StopStored {
    pub id: [u8; 16],
}

#[event]
pub struct StopSealed {
    pub id: [u8; 16],
    pub epoch: u32,
}

#[event]
pub struct StopsFired {
    pub ids: Vec<[u8; 16]>,
    pub round: u64,
}

#[event]
pub struct StopCancelled {
    pub id: [u8; 16],
}

#[event]
pub struct CancelRejected {
    pub id: [u8; 16],
}

#[event]
pub struct StopRetired {
    pub id: [u8; 16],
}

#[event]
pub struct WatcherSet {
    pub epoch: u32,
    pub x25519: [u8; 32],
}

#[event]
pub struct SecretStored {}

#[event]
pub struct SecretSealed {
    pub epoch: u32,
}

#[error_code]
pub enum IonError {
    #[msg("Signer is not the operator")]
    NotOperator,
    #[msg("Signer is not the admin")]
    NotAdmin,
    #[msg("Signer is not the program's upgrade authority")]
    NotUpgradeAuthority,
    #[msg("Coins must be 1 to 4 distinct Pyth feeds")]
    BadCoins,
    #[msg("No watcher key is registered")]
    NoWatcher,
    #[msg("Watcher key must not be zero")]
    BadWatcherKey,
    #[msg("Stop is not live")]
    StopNotLive,
    #[msg("Account is not a Stop of this program")]
    BadStopAccount,
    #[msg("The same stop appears twice in one batch")]
    DuplicateStop,
    #[msg("Wrong number of stops for this batch")]
    BatchSize,
    #[msg("Secret is not empty")]
    SecretNotEmpty,
    #[msg("Secret is not stored")]
    SecretNotStored,
    #[msg("Account is not a Pyth PriceUpdateV2")]
    NotPythAccount,
    #[msg("Pyth update is not fully verified")]
    PartialVerification,
    #[msg("Pyth feed is not a configured coin")]
    UnknownFeed,
    #[msg("High and low updates are for different feeds")]
    FeedMismatch,
    #[msg("A coin appears twice in one window")]
    DuplicateCoin,
    #[msg("Pyth update is not newer than the coin's last window")]
    StalePrice,
    #[msg("Pyth price is not positive or does not fit")]
    BadPrice,
    #[msg("High price is below the low price")]
    HighBelowLow,
    #[msg("Window needs 1 to 4 (high, low) update pairs")]
    NoPrices,
    #[msg("Arithmetic overflow")]
    Overflow,
    #[msg("A callback account is missing")]
    MissingAccount,
    #[msg("Client-chosen nonces must be below 2^64")]
    ClientNonce,
    #[msg("Window prices are older than a stop in the batch")]
    WindowBeforeStop,
    #[msg("A window price is older than MAX_PRICE_AGE_S against the chain clock")]
    PriceTooOld,
}

#[cfg(test)]
mod tests {
    #[test]
    fn price_age_rule() {
        use super::{price_fresh, MAX_PRICE_AGE_S};
        let now = 1_797_000_000;
        assert!(price_fresh(now, now));
        assert!(price_fresh(now + 3, now));
        assert!(price_fresh(now - MAX_PRICE_AGE_S, now));
        assert!(!price_fresh(now - MAX_PRICE_AGE_S - 1, now));
        // The mainnet BTC push account on 2026-12-13: 12,928 s old.
        assert!(!price_fresh(now - 12_928, now));
        assert!(!price_fresh(i64::MIN, now));
    }

    use super::*;

    #[test]
    fn stop_layout_matches_design() {
        let stop = Stop {
            id: [1; 16],
            status: 2,
            bump: 3,
            master_nonce: 0x0405_0607_0809_0a0b_0c0d_0e0f_1011_1213,
            master: [[4; 32]; 8],
            sealed_epoch: 0x0506_0708,
            sealed_nonce: 7,
            sealed_index: 8,
            sealed: [[9; 32]; 2],
            created_at: -1,
        };
        let mut data = Vec::new();
        stop.try_serialize(&mut data).unwrap();
        assert_eq!(data.len(), Stop::SIZE);
        assert_eq!(&data[STOP_ID..STOP_ID + 16], &[1; 16]);
        assert_eq!(data[STOP_STATUS], 2);
        assert_eq!(data[25], 3);
        assert_eq!(read_u128(&data, STOP_MASTER_NONCE), stop.master_nonce);
        assert_eq!(&data[STOP_MASTER..STOP_MASTER + 256], &[4; 256][..]);
        assert_eq!(
            &data[STOP_SEALED_EPOCH..STOP_SEALED_EPOCH + 4],
            &0x0506_0708u32.to_le_bytes()
        );
        assert_eq!(read_u128(&data, STOP_SEALED_NONCE), 7);
        assert_eq!(data[STOP_SEALED_INDEX], 8);
        assert_eq!(&data[STOP_SEALED..STOP_SEALED + 64], &[9; 64][..]);
        assert_eq!(&data[STOP_CREATED_AT..391], &(-1i64).to_le_bytes());
    }

    #[test]
    fn account_sizes() {
        let config = Config {
            admin: Pubkey::default(),
            operator: Pubkey::default(),
            bump: 0,
            watcher_x25519: [0; 32],
            watcher_epoch: 0,
            watcher_attestation_sha256: [0; 32],
            watcher_pcr0: [0; 48],
            watcher_set_at: 0,
            nonce_counter: 0,
            coins: [Coin::default(); MAX_COINS],
            n_coins: 0,
            live_stops: 0,
        };
        let mut data = Vec::new();
        config.try_serialize(&mut data).unwrap();
        assert_eq!(data.len(), Config::SIZE);
        let secret = Secret {
            status: 0,
            master_nonce: 0x1122,
            master: [[0; 32]; 2],
            sealed_epoch: 0,
            sealed_nonce: 0,
            sealed: [[0; 32]; 2],
        };
        let mut data = Vec::new();
        secret.try_serialize(&mut data).unwrap();
        assert_eq!(data.len(), Secret::SIZE);
        assert_eq!(read_u128(&data, SECRET_MASTER_NONCE as usize), 0x1122);
        let window = Window {
            round: 0,
            coins: [WindowCoin::SENTINEL; MAX_COINS],
        };
        let mut data = Vec::new();
        window.try_serialize(&mut data).unwrap();
        assert_eq!(data.len(), Window::SIZE);
    }

    #[test]
    fn pyth_scaling() {
        assert_eq!(to_e8(4_792_158_349_786, -8).unwrap(), 4_792_158_349_786);
        assert_eq!(to_e8(123, -5).unwrap(), 123_000);
        assert_eq!(to_e8(123_456_789_012, -10).unwrap(), 1_234_567_890);
        assert!(to_e8(1, -20).is_err());
        assert!(to_e8(u64::MAX, -4).is_err());
    }
}
