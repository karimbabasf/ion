# Shield CCTP route: Solana <> HyperCore (Circle CCTP V2)

Status: spec verified against Circle's source and live devnet state (2026-12-13 UTC). Probe results below.
Code: `relayer/src/cctp.ts` (builders, constants), `relayer/scripts/cctp-probe.ts` (the live probes).

Sources:
- Circle Solana programs, tag `master` of https://github.com/circlefin/solana-cctp-contracts (pushed 2026-06-18): `programs/v2/token-messenger-minter-v2/src/token_messenger_v2/instructions/deposit_for_burn.rs`, `deposit_for_burn_with_hook.rs`, `handle_receive_finalized_message.rs`, `programs/v2/message-transmitter-v2/src/instructions/receive_message.rs`, `send_message.rs`, `message.rs`, IDLs `examples/target/idl/{token_messenger_minter_v2,message_transmitter_v2}.json` (Anchor spec 0.1.0, program version 0.2.0), example `examples/v2/solana.ts`.
- Circle docs: https://developers.circle.com/cctp/howtos/transfer-usdc-from-solana-to-hypercore , https://developers.circle.com/cctp/howtos/withdraw-usdc-from-hypercore-to-solana , https://developers.circle.com/cctp/references/hypercore-contract-addresses , https://developers.circle.com/cctp/references/solana-programs , https://developers.circle.com/cctp/references/contract-addresses .
- Live check: every PDA below was derived and fetched on devnet; owners and Anchor account discriminators match the IDL (`check` in the probe script).

## 1. Addresses

| Item | Devnet / testnet | Mainnet (data only) |
|---|---|---|
| MessageTransmitterV2 (Solana) | `CCTPV2Sm4AdWt5296sk4P66VBZ7bEhcARwFaaS9YPbeC` | same |
| TokenMessengerMinterV2 (Solana) | `CCTPV2vPZJS2u2BBsUoscuikbYjnpFmbFsvVuJdgUMQe` | same |
| USDC mint (Solana, SPL Token classic, 6 decimals) | `4zMMC9srt5Ri5X14GAgXhaHii3GnPAEERYPJgZJDncDU` (a CCTP `local_token` exists for it on devnet) | `EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v` |
| CCTP domains | Solana 5, HyperEVM 19 | same |
| CctpForwarder (HyperEVM) | `0x02e39ECb8368b41bF68FF99ff351aC9864e5E2a2` (contract, 2,175 bytes on chain 998) | `0xb21D281DEdb17AE5B501F6AA8256fe38C4e45757` |
| CctpForwarder as Solana `Pubkey` (12 zero bytes + 20) | `1111111111113LQNmHLyj16TmRqzebDcxaEAWGH` | `1111111111113UvWyKptkHdpktZLvNRGvmiUS41t` |
| CoreDepositWallet (HyperEVM) | `0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206` | `0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24` |
| TokenMessengerV2 (HyperEVM) | `0x8FE6B999Dc680CcFDD5Bf7EB0974218be2542DAA` (also what devnet `remote_token_messenger` for domain 19 stores) | `0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d` |
| MessageTransmitterV2 (HyperEVM) | `0xE737e5cEBEEBa77EFE34D4aa090756590b1CE275` | `0x81D40F21F12A8F0E3252Bccb954D722d4c464B64` |
| Iris (attestation API) | `https://iris-api-sandbox.circle.com` | `https://iris-api.circle.com` |
| Hyperliquid API, chain name, signatureChainId | `https://api.hyperliquid-testnet.xyz`, `"Testnet"`, `"0x66eee"` | `https://api.hyperliquid.xyz`, `"Mainnet"`, `"0xa4b1"` |

Forwarder bytes for a Rust constant (testnet), `mint_recipient` and `destination_caller` both:
`[0,0,0,0,0,0,0,0,0,0,0,0,2,227,158,203,131,104,180,27,246,143,249,159,243,81,172,152,100,229,226,162]`

## 2. `deposit_for_burn_with_hook` (TokenMessengerMinterV2)

Anchor discriminator: `6ff53e83cc6cdf9b` = `sha256("global:deposit_for_burn_with_hook")[0..8]` (checked against the IDL).
Bytes: `[0x6f, 0xf5, 0x3e, 0x83, 0xcc, 0x6c, 0xdf, 0x9b]`.

### Accounts, in program order

PDA program is TokenMessengerMinterV2 (`TMM`) unless noted. Devnet value = resolved on devnet for the devnet USDC mint.

| # | Account | Signer | Writable | Seeds / value | Devnet value |
|---|---|---|---|---|---|
| 0 | `owner` | yes | no | owner of `burn_token_account` (`has_one = owner`); for the pool, the vault PDA via `invoke_signed` | |
| 1 | `event_rent_payer` | yes | yes | pays rent of the MessageSent account; must be a system account (the relayer fee payer) | |
| 2 | `sender_authority_pda` | no | no | `["sender_authority"]`, bump = `token_messenger.authority_bump` (254) | `45hzrGLQ2EGo1Ln7QpXjDwb589GDQ9H2aEXXw6ds6BFE` (no data, expected) |
| 3 | `burn_token_account` | no | yes | USDC token account; `.mint == burn_token_mint`, `.owner == owner` | |
| 4 | `denylist_account` | no | no | `["denylist_account", owner]`; must not exist | per owner |
| 5 | `message_transmitter` | no | yes | `["message_transmitter"]` under MessageTransmitterV2 | `W1k5ijkaSTo5iA5zChNpfzcy796fLhkBxfmJuR8W8HU` |
| 6 | `token_messenger` | no | no | `["token_messenger"]` | `AawthJCGRmggpfv9MMWV6Jmo9cue4gL9wUZgRBShg58W` |
| 7 | `remote_token_messenger` | no | no | `["remote_token_messenger", destination_domain as decimal ASCII]`, so `b"19"`, NOT u32 bytes | `3WG7G3vPxz4a6bdBb9Xic2YL4QM84ru1YcVYskcweVHY` |
| 8 | `token_minter` | no | no | `["token_minter"]` | `E1bQJ8eMMn3zmeSewW3HQ8zmJr7KR75JonbwAtWx2bux` |
| 9 | `local_token` | no | yes | `["local_token", usdc_mint]` | `7MwmWTK2R9Na6rnoSAEt5gytFmSZj9WLVdazvxvru9AU` |
| 10 | `burn_token_mint` | no | yes | USDC mint | `4zMMC9srt5Ri5X14GAgXhaHii3GnPAEERYPJgZJDncDU` |
| 11 | `message_sent_event_data` | yes | yes | fresh uninitialized account, created by MessageTransmitterV2 `send_message` (`init`, payer = `event_rent_payer`) | new per burn |
| 12 | `message_transmitter_program` | no | no | `CCTPV2Sm4AdWt5296sk4P66VBZ7bEhcARwFaaS9YPbeC` | |
| 13 | `token_messenger_minter_program` | no | no | `CCTPV2vPZJS2u2BBsUoscuikbYjnpFmbFsvVuJdgUMQe` | |
| 14 | `token_program` | no | no | `TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA` | |
| 15 | `system_program` | no | no | `11111111111111111111111111111111` | |
| 16 | `event_authority` | no | no | `["__event_authority"]` (Anchor `#[event_cpi]`) | `6TCCnJ9R1m1RXFzyoH7GYH2J6NJDtZaUvfipPuLWxHNd` |
| 17 | `program` | no | no | TokenMessengerMinterV2 itself (Anchor `#[event_cpi]`) | `CCTPV2vPZJS2u2BBsUoscuikbYjnpFmbFsvVuJdgUMQe` |

Mint-independent PDAs (2, 5, 6, 7, 8, 16) are the same address on mainnet because the program ids are the same; `local_token` (9) changes with the mint.

### Params, Borsh (all integers little-endian)

`DepositForBurnWithHookParams` (repr(C), field order fixed):

| Offset (after the 8-byte discriminator) | Field | Type | Bytes |
|---|---|---|---|
| 0 | `amount` | u64 | 8 |
| 8 | `destination_domain` | u32 | 4 (19 = `13 00 00 00`) |
| 12 | `mint_recipient` | Pubkey | 32 (forwarder, left-padded) |
| 44 | `destination_caller` | Pubkey | 32 (forwarder, left-padded) |
| 76 | `max_fee` | u64 | 8 |
| 84 | `min_finality_threshold` | u32 | 4 (1000 fast, 2000 standard) |
| 88 | `hook_data` | Vec<u8> | 4-byte u32 length + bytes (56 for HyperCore) |

Instruction data length with HyperCore hook data: 8 + 88 + 4 + 56 = **156 bytes**.

### Checks the program runs, in order (deposit_for_burn_helper)
1. Account constraints: `burn_token_account.mint == burn_token_mint`, `burn_token_account.owner == owner`, PDA seeds, `remote_token_messenger.domain == destination_domain`.
2. `amount > 0`; denylist PDA has no data; `mint_recipient != Pubkey::default()`; `amount > max_fee`; `max_fee >= token_messenger.get_min_fee_amount(amount)` (devnet `min_fee` = 0 today, so any max_fee passes on chain; the off-chain Fast fee still applies).
3. Burn: `token_minter.paused == false`, `amount <= local_token.burn_limit_per_message` (devnet 10,000,000 USDC), SPL `burn` (insufficient funds fails here).
4. CPI `send_message` (creates `message_sent_event_data`), then `emit_cpi!(DepositForBurn)`.

### Rust CPI notes
- `owner` as a pool PDA: pass it as signer with `invoke_signed` and the PDA seeds. Signer status carries through the nested CPIs.
- `message_sent_event_data` must sign. A fresh client keypair works (tested: burn `2BdN5tT...`, section 6). A pool PDA signed via `invoke_signed` should also work, since `send_message` only does a system `create_account` on it, but Circle's comment says "Any non-PDA uninitialized address": untested here.
- Its rent (measured 1,575,900 lamports, about 0.0016 SOL, at devnet's current rent for a 56-byte hook) can be recovered after attestation with MessageTransmitterV2 `reclaim_event_account` (payee = the original `event_rent_payer`, signer). Optional.
- Fee to put in `max_fee`: from `GET {iris}/v2/burn/USDC/fees/5/19?forward=true&hyperCoreDeposit=true`, entry `finalityThreshold: 1000`: `ceil(amount * minimumFee_bps / 10000 * 1.2) + forwardFee.high`. **The whole `max_fee` was charged** on both legs we ran (`feeExecuted == maxFee`), so it is the price, not a ceiling. Whether `forwardFee.med` still forwards is untested; a too-low fee with the forwarder as recipient risks stuck funds, so keep `high` until tested.

## 3. Hook data, Solana to HyperCore (CctpForwarder)

56 bytes:

| Offset | Field | Bytes | Value |
|---|---|---|---|
| 0 | magic | 24 | ASCII `cctp-forward` then 12 zero bytes |
| 24 | version | 4, big-endian u32 | `00000000` |
| 28 | dataLength | 4, big-endian u32 | `00000018` (24) |
| 32 | hyperCoreMintRecipient | 20 | EVM address of the HyperCore account |
| 52 | hyperCoreDestinationDex | 4, big-endian u32 | `00000000` perp, `ffffffff` spot |

Worked example, recipient `0xeD5772485AAf2ea4510B611644834418F3Dad982`, perp:
```
636374702d666f727761726400000000 0000000000000000 00000000 00000018
ed5772485aaf2ea4510b611644834418f3dad982 00000000
```
As one string: `636374702d666f72776172640000000000000000000000000000000000000018ed5772485aaf2ea4510b611644834418f3dad98200000000`

## 4. HyperCore to Solana (Hyperliquid action `sendToEvmWithData`)

User-signed action (EIP-712, domain `HyperliquidSignTransaction`, version `1`, chainId = `signatureChainId`, verifyingContract zero). Primary type `HyperliquidTransaction:SendToEvmWithData(string hyperliquidChain,string token,string amount,string sourceDex,string destinationRecipient,string addressEncoding,uint32 destinationChainId,uint64 gasLimit,bytes data,uint64 nonce)`.

Action: `token "USDC"`, `sourceDex ""` (perp) or `"spot"`, `destinationRecipient` = the USDC ATA in base58 (not the owner), `addressEncoding "base58"`, `destinationChainId 5`, `gasLimit 200000`, `data` = createATA hook, `nonce` = ms timestamp (also the request nonce).

createATA hook data, 57 bytes: magic (24, as above) + `01` + ATA owner pubkey (32). Example for owner `8Cmnirzt69kgkDrcjBVocbuWvHyQLtHGGckuPVRbY2Uu`:
`636374702d666f7277617264000000000000000000000000016b05d6f5805f463d60cf1321248619a3bbf9c8de134519820632e984ba005d6e`

CCTP `destinationCaller` is zero on this leg, so anyone may submit `receive_message` on Solana.

## 5. `receive_message` (MessageTransmitterV2), if we relay ourselves

Discriminator `26907fe11fe1ee19`. Params Borsh: `message: Vec<u8>`, `attestation: Vec<u8>` (u32 LE length + bytes each).

| # | Account | Signer | Writable | Seeds / value |
|---|---|---|---|---|
| 0 | `payer` | yes | yes | pays `used_nonce` rent |
| 1 | `caller` | yes | no | must equal the message `destinationCaller` unless that is zero |
| 2 | `authority_pda` | no | no | `["message_transmitter_authority", TMM program id]` under MessageTransmitterV2 = `DsAdX23SVpTPYhKP2ua1mx8gTPqLyzx7a43cyxYjS2up` |
| 3 | `message_transmitter` | no | no | `["message_transmitter"]` |
| 4 | `used_nonce` | no | yes | `["used_nonce", message[12..44]]` (the 32-byte nonce) under MessageTransmitterV2 |
| 5 | `receiver` | no | no | TokenMessengerMinterV2 |
| 6 | `system_program` | no | no | |
| 7 | `event_authority` | no | no | `["__event_authority"]` under MessageTransmitterV2 = `2PcXTomVAbX5Es1NUZUkxwuCm8tvV4NmRk3fmQWFCWoV` |
| 8 | `program` | no | no | MessageTransmitterV2 |
| remaining 0 | `token_messenger` | no | no | `["token_messenger"]` |
| remaining 1 | `remote_token_messenger` | no | no | `["remote_token_messenger", b"19"]` (source domain, decimal ASCII) |
| remaining 2 | `token_minter` | no | yes | `["token_minter"]` (Circle's example passes it writable) |
| remaining 3 | `local_token` | no | yes | `["local_token", usdc_mint]` |
| remaining 4 | `token_pair` | no | no | `["token_pair", b"19", burnToken bytes32 from message body]` |
| remaining 5 | `fee_recipient_token_account` | no | yes | USDC ATA of `token_messenger.fee_recipient` (devnet `AYG63YgrKLbp9B23ntcRemU8kSD7rZ7cNFGDo8DbEfTd`) |
| remaining 6 | `recipient_token_account` | no | yes | the `mintRecipient` token account; must exist |
| remaining 7 | `custody_token_account` | no | yes | `["custody", usdc_mint]` = `CFUgYpbas5UdJkwwSobYgzhFqFuj6C8MfXwBetE3o4SY` on devnet |
| remaining 8 | `token_program` | no | no | |
| remaining 9 | `event_authority` | no | no | `["__event_authority"]` under TMM |
| remaining 10 | `program` | no | no | TokenMessengerMinterV2 |

Circle's docs table omits `fee_recipient_token_account`; the V2 IDL and `examples/v2/solana.ts` include it.

Message V2 offsets: version 0, sourceDomain 4, destinationDomain 8, nonce 12..44, sender 44, recipient 76, destinationCaller 108, minFinalityThreshold 140, finalityThresholdExecuted 144, body 148. Burn body: version 0, burnToken 4, mintRecipient 36, amount 68, messageSender 100, maxFee 132, feeExecuted 164, expirationBlock 196, hookData 228.

## 6. Probe results (2026-12-13 UTC, devnet and testnet only)

Raw rows: `cctp-probe-results.jsonl` next to wherever the probe runs (this run: the agent scratchpad). Times are wall clock from this Mac.

| Step | Tx / action hash | Amount | Time | Fee | Verdict |
|---|---|---|---|---|---|
| Simulate burn from an empty USDC ATA (create ATA + `deposit_for_burn_with_hook`, 2 USDC, forwarder hook) | simulation only | 0 | n/a | 0 | **OK.** All CCTP constraints and checks pass; fails only in the SPL burn: `Error: insufficient funds`, custom error 0x1 at ix 1, 33,528 CU |
| Create USDC ATA `AdSNZj9U5X1QhzDiy3KY3YLkkmgTLrX5UCshtLXZ4qDN` (owner `8Cmnirzt...`) | `3P3h8HyXtBSmAo71YesAEfBG9aTSd3KBufRar2B5EJNBpSXfDDRdG1SrVkHTjm4RZ8TEpzr4bxunu99dJytXKPXD` | | 2.1 s confirm | 5,000 lamports + 754,475 rent | OK (pool vaults exist in production, so this matches the real case) |
| 2. HyperCore to Solana: `sendToEvmWithData` from HL wallet 2 (`0x125A...2C6D`, perp) | HL `0x98ffeef480e15f3f9a7904305e921e00003b06da1be47e113cc89a473fe5392a` (nonce 1797145069988) | 3 USDC sent | POST 1.8 s, `{"status":"ok"}` | HL send fee 0.002007 USDC | OK |
| 2. HyperEVM burn (system tx from HyperCore to CoreDepositWallet) | `0x9da5c388846f50dac5f5efc4de49a06c07eca1437f57ca413020669134eabecc`, block 72122938, 06:57:52Z (found with `eth_getSystemTxsByBlockNumber`; RPC serves no receipt for system txs) | 3 USDC | ~2 s after the action | | OK (likely: the only system tx to CoreDepositWallet in that window) |
| 2. Solana mint, relayed by Circle's forwarding service (fee payer `2VVzE3rY815vTvcBtCoqGJscZfVGZYRJL1QZARrT9qpX`, also ran CreateIdempotent on the ATA) | `HhjnfLm5Z1FowF27WrSLgG2GLPxdMwmg1tjBA2aD3DEKyBJ2BRw1YSSJogvcVTzqMZUTAyAR1zKv2PhBooxnezt`, slot 532539972, 06:57:59Z; Iris nonce `0x3ef6f641...8d51`, `forwardState: COMPLETE` | **2.5 USDC received** | **11.1 s** action to USDC in the ATA | CCTP `feeExecuted` **0.5 USDC** (`maxFee` 0.5, set by HyperCore/CoreDepositWallet, not by us; the fee API said 0.0746). Relayer paid the Solana fee (81,371 lamports) | **OK.** We relay nothing; `minFinality` 2000, executed 2000 |
| 3. Solana to HyperCore: `deposit_for_burn_with_hook` (Fast, forwarder as recipient and caller, perp hook) to new address `0xeD5772485AAf2ea4510B611644834418F3Dad982` | `2BdN5tTYPeypaWbSYF4dNMwVQXVBSQcE7uyxxX7mtxpuq2e1EjXooHpuRXjxAN6KaRKQm27Nr6BUHQNBfR6xiBCc`, slot 532540626 | 2 USDC burned | 1.9 s confirm | 10,000 lamports (2 signers) + 1,575,900 MessageSent rent (reclaimable); `maxFee` 248,638 | OK on Solana |
| 3. Attestation + forward on HyperEVM | Iris nonce `0xff116ae2620be683758172307cfd31fbcb86aaf9595b6459a38a8eff4e5dbf4e` (finality executed 1000 = Fast); forwarder tx `0x2412091ad3412d13d44e81916ff4a83677a2623226bd2fbc741d071fbb25e511`, block 72123113, 07:00:44Z | 1.751362 USDC minted to the forwarder, then CoreDepositWallet, then its HyperCore spot balance | **~8.4 s** Solana send to HyperEVM forward | `feeExecuted` 0.248638 USDC (all of `maxFee`) | OK |
| 3. HyperCore credit (CoreDepositWallet's CoreWriter `sendAsset` to the recipient, perp) | enqueue `0x0c42505cc62c2c440dbc04305e9bdb0103006842612f4b16b00afbaf8520062e`, execute `0xf9efa3a1b5bfdc32fb6904305e9be2010100bb8750b2fb059db84ef474b3b61d`, 07:00:44.4Z | 1.751362 USDC | would be ~8.8 s | | **FAILED: testnet rule.** Explorer error: `Can only transfer up to 1000 USDC to HyperCore per mainnet user`. The USDC stays in CoreDepositWallet's HyperCore spot balance (testnet money, written off) |
| 4. Bridge 115 USDC from wallet 1 | not run | | | | Skipped: the brief says skip if step 3 fails, and a pool funding to a fresh address would hit the same rule |

State after the run: Solana ATA `AdSNZj9U5X1QhzDiy3KY3YLkkmgTLrX5UCshtLXZ4qDN` holds **0.5 Circle devnet USDC**; keypair 0.29765 SOL; HL wallet 1 489.989182 (untouched by this run), wallet 2 5.997993, probe address 0.

### What this proves
- The Solana side is right end to end: our account list, encoding, forwarder bytes and hook data produced a Fast attestation and a successful forward on HyperEVM to the exact recipient and dex (CoreWriter action: destination `0xeD57...d982`, source spot, destination perp dex 0, token 0, 175,136,200 wei = 1.751362 USDC at 8 decimals).
- HyperCore to Solana works on testnet with no relayer of ours, about 11 s, and it lands real Circle devnet USDC on Solana: the faucet blocker is gone for anything that needs USDC on Solana.
- Real per-move costs on testnet: in 0.2486 USDC (Fast, 2 USDC), out 0.5 USDC + 0.002 HL fee. The 0.5 out is far above the fee API's 0.0746: budget 0.5 per withdrawal to Solana until mainnet is measured.

### Dead ends and hypotheses
- **Fresh HyperCore address cannot receive CCTP deposits on testnet.** Evidence: the explorer error above; same error on another user's 100 USDC deposit at 05:47Z (`0x58bb...7df2`), while `0x1b9c...be91` received 100 USDC at 05:51Z. Hypothesis (ranked): (1) testnet allows HyperCore deposits only to addresses with mainnet history, up to 1,000 USDC each, the same gate as the testnet faucet; (2) a cumulative per-user cap. Either way a fresh per-position key fails on testnet. Mainnet has no such rule in any doc we read; unverified.
- To test the full Solana to HyperCore credit on testnet, the recipient must be an address with mainnet history (for example Karim's faucet account `<personal-wallet>`, whose key Ion does not hold), or an Ion key that first deposits on mainnet (real money, Karim's call). The probe takes `--to 0x...` for that.
- Standard `eth_getLogs` and `eth_getTransactionReceipt` skip HyperEVM system transactions, so a HyperCore-originated burn cannot be found by logs; Iris did not find the message by that system tx hash either. A self-relay fallback for HyperCore to Solana therefore has no known way to get the message today. Not needed: Circle's forwarder relayed. Use `eth_getSystemTxsByBlockNumber` and the explorer (`POST https://rpc.hyperliquid-testnet.xyz/explorer {"type":"userDetails","user":...}`) to trace.
- HyperCore failures after the EVM side succeeds show only in the explorer, never in `clearinghouseState`; the probe now checks the explorer and stops on such an error instead of waiting 20 minutes.
- `receiveMessageIx` in `cctp.ts` is built from the IDL and Circle's example but was never sent (the forwarder relayed).
