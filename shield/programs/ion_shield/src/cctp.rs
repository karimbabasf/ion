// Circle CCTP V2 burn from the pool vault to the HyperCore forwarder (Solana domain 5 to
// HyperEVM domain 19). Account order, data layout and hook format: shield/CCTP.md, taken from
// Circle's solana-cctp-contracts v2 IDL and checked on devnet.
use crate::*;
use anchor_lang::solana_program::{
    instruction::{AccountMeta, Instruction},
    program::invoke_signed,
};

/// TokenMessengerMinterV2, same id on devnet and mainnet.
pub const TOKEN_MESSENGER_MINTER: Pubkey = pubkey!("CCTPV2vPZJS2u2BBsUoscuikbYjnpFmbFsvVuJdgUMQe");
pub const MESSAGE_TRANSMITTER: Pubkey = pubkey!("CCTPV2Sm4AdWt5296sk4P66VBZ7bEhcARwFaaS9YPbeC");
pub const HYPEREVM_DOMAIN: u32 = 19;
/// Fast transfer (Circle attests after about 2 Solana blocks).
pub const FINALITY_FAST: u32 = 1000;
/// CctpForwarder on HyperEVM, left-padded to 32 bytes (shield/CCTP.md section 1). Both mint
/// recipient and destination caller must be the forwarder, or the USDC is stranded on HyperEVM.
/// Testnet (chain 998): 0x02e39ECb8368b41bF68FF99ff351aC9864e5E2a2.
#[cfg(not(feature = "mainnet"))]
pub const FORWARDER: [u8; 32] = [
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x02, 0xe3, 0x9e, 0xcb, 0x83, 0x68, 0xb4, 0x1b, 0xf6, 0x8f,
    0xf9, 0x9f, 0xf3, 0x51, 0xac, 0x98, 0x64, 0xe5, 0xe2, 0xa2,
];
/// Mainnet (chain 999): 0xb21D281DEdb17AE5B501F6AA8256fe38C4e45757.
#[cfg(feature = "mainnet")]
pub const FORWARDER: [u8; 32] = [
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xb2, 0x1d, 0x28, 0x1d, 0xed, 0xb1, 0x7a, 0xe5, 0xb5, 0x01,
    0xf6, 0xaa, 0x82, 0x56, 0xfe, 0x38, 0xc4, 0xe4, 0x57, 0x57,
];
const DISCRIMINATOR: [u8; 8] = [0x6f, 0xf5, 0x3e, 0x83, 0xcc, 0x6c, 0xdf, 0x9b];

/// Hook data the forwarder reads: magic, version, length, HyperCore recipient, dex (0 = perps).
pub fn hook_data(recipient: [u8; 20]) -> [u8; 56] {
    let mut h = [0u8; 56];
    h[..12].copy_from_slice(b"cctp-forward");
    h[28..32].copy_from_slice(&24u32.to_be_bytes());
    h[32..52].copy_from_slice(&recipient);
    h
}

/// Remaining accounts, in this order: sender_authority_pda, denylist_account,
/// message_transmitter, token_messenger, remote_token_messenger, token_minter, local_token,
/// message_transmitter_program, token_messenger_minter_program, event_authority.
/// CCTP checks every PDA itself; this function pins the two program ids, so a wrong account
/// makes the burn fail instead of sending funds elsewhere.
pub fn burn_to_hypercore<'info>(
    ctx: &Context<'info, ReleaseCctp<'info>>,
    size: u64,
    max_fee: u64,
    destination: [u8; 20],
) -> Result<()> {
    let ra = ctx.remaining_accounts;
    require!(ra.len() == 10, ShieldError::MissingAccount);
    require_keys_eq!(ra[7].key(), MESSAGE_TRANSMITTER, ShieldError::MissingAccount);
    require_keys_eq!(ra[8].key(), TOKEN_MESSENGER_MINTER, ShieldError::MissingAccount);
    let a = &ctx.accounts;

    let mut data = Vec::with_capacity(156);
    data.extend_from_slice(&DISCRIMINATOR);
    data.extend_from_slice(&size.to_le_bytes());
    data.extend_from_slice(&HYPEREVM_DOMAIN.to_le_bytes());
    data.extend_from_slice(&FORWARDER);
    data.extend_from_slice(&FORWARDER);
    data.extend_from_slice(&max_fee.to_le_bytes());
    data.extend_from_slice(&FINALITY_FAST.to_le_bytes());
    data.extend_from_slice(&56u32.to_le_bytes());
    data.extend_from_slice(&hook_data(destination));

    let accounts = vec![
        AccountMeta::new_readonly(a.shield_pool.key(), true),
        AccountMeta::new(a.payer.key(), true),
        AccountMeta::new_readonly(ra[0].key(), false),
        AccountMeta::new(a.vault.key(), false),
        AccountMeta::new_readonly(ra[1].key(), false),
        AccountMeta::new(ra[2].key(), false),
        AccountMeta::new_readonly(ra[3].key(), false),
        AccountMeta::new_readonly(ra[4].key(), false),
        AccountMeta::new_readonly(ra[5].key(), false),
        AccountMeta::new(ra[6].key(), false),
        AccountMeta::new(a.mint.key(), false),
        AccountMeta::new(a.message_sent_event_data.key(), true),
        AccountMeta::new_readonly(ra[7].key(), false),
        AccountMeta::new_readonly(ra[8].key(), false),
        AccountMeta::new_readonly(a.token_program.key(), false),
        AccountMeta::new_readonly(a.system_program.key(), false),
        AccountMeta::new_readonly(ra[9].key(), false),
        AccountMeta::new_readonly(ra[8].key(), false),
    ];
    let ix = Instruction { program_id: TOKEN_MESSENGER_MINTER, accounts, data };
    let infos = [
        a.shield_pool.to_account_info(),
        a.payer.to_account_info(),
        a.vault.to_account_info(),
        a.mint.to_account_info(),
        a.message_sent_event_data.to_account_info(),
        a.token_program.to_account_info(),
        a.system_program.to_account_info(),
        ra[0].clone(),
        ra[1].clone(),
        ra[2].clone(),
        ra[3].clone(),
        ra[4].clone(),
        ra[5].clone(),
        ra[6].clone(),
        ra[7].clone(),
        ra[8].clone(),
        ra[9].clone(),
    ];
    let bump = [a.shield_pool.bump];
    let seeds: &[&[u8]] = &[b"pool", a.shield_pool.mint.as_ref(), &bump];
    invoke_signed(&ix, &infos, &[seeds])?;
    Ok(())
}
