# Ion security review (gate R)

Date: 2026-12-13. Code: `main` at `f258504`. Read only: no transactions, no host access.

Scope: `program/` (G2 Anchor program and Arcis circuits), `shield/` (pool program, circuits, CCTP CPI, relayer), `watcher/` (Nitro enclave app, verifiers, build and host scripts), `relayer/`, `client/`, `ios/` (app, bridge). Spikes were read only for secrets.

Threat model held: the relayer operator is untrusted for secrecy and funds; Arx nodes are trusted only as a group; the enclave is trusted only when its attestation and PCRs check out; the phone holds the vault key; Hyperliquid and Solana are public. Assets: user funds, the vault key, trade keys, stop levels before they fire, and the link between a depositor and a Shield position.

Method: threat model and trust boundaries first, then every handler and account context of both programs, the circuits, the relayer onboarding and backstop paths, and (by two independent reviewers) the enclave and the iPhone app. Every finding below has an exploit path traced to the lines cited. Tools: gitleaks over the git history (77 hits, all test vectors, public keys, addresses or signatures), osv-scanner over the six lockfiles (see Mainnet blockers). Accepted testnet items are not re-reported unless the path is worse than stated; where it is, the finding says so.

## Summary

2 Critical, 7 Important, 7 Low. About 40 further candidates were checked and dropped (no concrete path, or inside an accepted item as stated).

| ID | Severity | Component | Issue |
|---|---|---|---|
| C1 | Critical | Shield program | `close_credit` lets the pool authority (a relayer key) credit any unattributed return to itself |
| C2 | Critical | iOS, Shield | The phone never checks the `owner` of the slot it opens: the bridge can own the slot and withdraw every deposit |
| I1 | Important | Shield program | Releases are authority-only and an approved funding can never be undone: the relayer can freeze it forever |
| I2 | Important | Watcher, G2 program | The enclave signs `reduce_only` false, so A2 malleation opens positions on user accounts; "reduce-only" holds only on the phone |
| I3 | Important | iOS, G2 program | The phone closes a position when the stop PDA says FIRED; the operator can retire and re-create the id and make it say so |
| I4 | Important | Watcher | Marks carry no server time: a host that delays the Hyperliquid stream learns trigger levels or forces closes on new stops |
| I5 | Important | Watcher, relayer | The `store_secret` offer is not attested and later enclaves adopt any stored seed: the host picks the seed even after the A1 fix |
| I6 | Important | iOS | The mark used by stop checks is frozen for coins not on screen: missed fallback closes and take-profits that fire at once |
| I7 | Important | iOS | Every refresh sends the slot id and the deposit key to the bridge together, linking depositor, slot and every funded address |
| L1 | Low | Shield program | `init_pool` and the comp-def initializers are open to anyone (G2 guards both) |
| L2 | Low | Shield program, circuits | A cancelled or failed slot computation can reuse the balance keystream, leaking which credits a slot read |
| L3 | Low | Shield program | Callbacks treat a bad output signature as an aborted computation |
| L4 | Low | Relayer | The loopback API is reachable from any web page on the Mac while the tunnel is up |
| L5 | Low | Watcher | A stale `programSubscribe` notification re-arms a cancelled stop at a time the host picks |
| L6 | Low | iOS | A relayer `fired ok:true` is believed; the user's Clear then cancels the still-live stop and its disaster stop |
| L7 | Low | iOS | Failed private orders are logged to the backed-up `latency.csv` under the vault's fast key |

## Findings

### C1. Shield `close_credit` lets the pool authority take any unattributed return

- Status: fixed in a2470af (#18).
- Severity: Critical on the production (CCTP) route. Worse than accepted item A9 as stated: the docs say the authority "cannot choose who gets a return" (`docs/shield.md:68`, `:117`, `shield/programs/ion_shield/src/lib.rs:222`). It can.
- Location: `shield/programs/ion_shield/src/lib.rs:224-252` (`close_credit`), `:247-248` (the only amount bound), `:723-743` (`check_return_signature`).
- Exploit path:
  1. Attacker: the pool authority. On devnet that is `ion-shield.json` (`DEbofW...`), the same key the Shield relayer pays fees with.
  2. Precondition: a funded address D has sent R USDC back over CCTP; the mint landed in the vault, so `vault.amount - pool.backed >= R`.
  3. The attacker opens its own slot S' (`open_slot` is open to anyone), makes a fresh secp256k1 key D', encrypts S's id to the Shield MXE under a one-time key, and has D' sign `return_message(pool, R, pubkey, nonce, slot_ct)`.
  4. It sends `[secp256k1 verify by D', close_credit(amount = R, destination = D')]`. `check_return_signature` only checks that the signer equals the `destination` argument. Nothing ties `destination` to a released funding, or R to what D sent.
  5. `absorb`, then `withdraw` R from S' to any token account. D's own `close_credit` now fails with `NothingToCredit`.
- Impact: theft of every return in flight on the production route. On the stand-in route the same steps take up to the mirror balance (that route is already custodial, A5).
- Fix: bind each credit to the inbound transfer it accounts for. The return leg must carry the encrypted owner (the `sendToEvmWithData` data field), and a permissionless instruction must verify the received CCTP message (Circle's used-nonce account for that message) and append the inbox entry for exactly the minted amount, with no authority in the loop. Until then the authority must not be a key the relayer holds. A check that `destination` was funded narrows the hole but does not close it: an attacker can fund its own D' with 100 and then credit the whole unattributed balance to it.
- Verify after the fix: a test where an authority-signed credit for an address the pool never funded fails, and a credit larger than the matching CCTP message fails.

### C2. The phone never checks who owns the Shield slot it opens

- Status: fixed in a2470af (#18).
- Severity: Critical. Worse than PR #16's L3 and L10 (pin the pool, detect an open slot): neither says the bridge can own the slot.
- Location: `ios/Ion/Model/ShieldModel.swift:182-193` (the `open_slot` expectation pins data bytes but no accounts; the submit answer is not checked; `slotOpen` is set anyway), `ios/Ion/Solana/SolanaMessage.swift:85-87` (the phone's key only has to be some non-fee-payer signer of the message), `shield/programs/ion_shield/src/lib.rs:114` (`slot.owner` is whatever key sits at account position 1). No code reads `Slot.owner` from chain.
- Exploit path:
  1. Attacker: the Shield bridge or relayer (untrusted for funds).
  2. The phone asks for `open_slot {slot_id S, view_pub V, nonce, zero_ct, owner O, cursor}`.
  3. The bridge returns an `open_slot` message with its own key B at position 1 (`owner`) and O as an extra signer the program ignores. Discriminator, length and all five data fields match, so the phone signs; the bridge co-signs as B. (Or it front-runs its own `open_slot` for S and V and answers the phone's submit with a fake success.)
  4. The user deposits: the inbox entry carries Enc(S), so the B-owned slot absorbs it. Later absorb, fund and withdraw messages also name B as owner with O as an idle signer, and the phone's checks never look at the owner, so the app keeps working.
  5. When the slot holds enough, B calls `withdraw` to its own token account (`has_one = owner`). It does not need the view key: deposit amounts are public, and each withdraw reveals approved or not.
- Impact: theft of the whole private balance, every deposit and every return credited to S.
- Fix: in the `open_slot` expectation pin position 1 to O, position 2 to the pool and position 4 to PDA(`slot`, pool, S); pin position 1 to O in absorb, fund_request and withdraw too; require a confirmed submit; before the first deposit read the Slot account from public RPC and require owner O and view key V.
- Verify after the fix: `ShieldTxTests` cases where the owner position holds another key and the phone refuses.

### I1. The relayer can freeze any approved Shield funding forever

- Status: fixed in a2470af (#18).
- Severity: Important. The relayer is untrusted for funds; the docs say release is open to anyone on the CCTP route (`docs/shield.md:56`). The code says otherwise.
- Location: `shield/programs/ion_shield/src/lib.rs:1439-1444` (`ReleaseCctp`: `shield_pool.authority == payer`), `:564-566` (`release_standin`, authority), `:881-891` (`take_funding`), `:465-473` (approval recorded after the MPC debit).
- Exploit path:
  1. Attacker: the pool authority (the relayer key).
  2. A user's `fund_request` is approved: the circuit has already debited the slot and the callback writes `FUNDING_APPROVED`.
  3. The authority never calls `release_cctp`. No instruction returns an approved, unreleased funding to its slot: `cancel_op` only handles pending ops, and `withdraw` only reads the slot balance.
- Impact: each approved funding (100, 1,000 or 10,000 USDC) stays in the vault, counted in `backed`, owned by nobody. The user has no self-rescue path.
- Fix: drop the authority constraint from `ReleaseCctp` so any signer can release (the destination comes from the batch, and the CPI target, forwarder and hook are pinned in `cctp.rs`). The stand-in route stays custodial until it is removed (A5).
- Verify after the fix: a test where a non-authority payer releases a closed batch entry to the recorded destination.

### I2. The enclave fires stops with `reduce_only` false, so the reduce-only bound on A2 and A3 holds only on the phone

- Status: fixed in 28b2abe (#20). The enclave refuses to arm a stop that decodes to `reduce_only` false, and its one order builder signs reduce-only orders only.
- Severity: Important now, Critical once the admin key leaves the relayer (A1). Worse than stated: A3's accepted mitigation ("hidden orders are reduce-only, entries off") is not enforced where orders are signed, and A2 then reaches user funds, not only stop secrecy.
- Location: `watcher/src/state.rs:343` (the order takes `reduce_only` from the decrypted stop); `program/programs/ion/src/lib.rs:188-229` (`add_stop` accepts any client ciphertext and any client nonce below 2^64 under any new id); `ios/Ion/Model/StopsModel.swift:250` (the only place `reduce_only` is forced true).
- Exploit path:
  1. Attacker: the operator (the relayer key; stays the operator after an admin split).
  2. Precondition: any hidden stop the victim ever placed. Its `add_stop` transaction is public: `pubkey`, `nonce`, `cts[8]`.
  3. Rescue is additive CTR, so the attacker edits plaintexts blind: `cts[4] - 1` turns `reduce_only` 1 into 0, `cts[6] + d` adds d to the size, `cts[5] + t` moves a below-stop's trigger above the mark so it fires at once. A wrong guess on `is_buy` or `above` decodes to a value the enclave refuses, so both guesses are cheap. `cts[0]` (the victim's secret `key_id`) stays untouched.
  4. `add_stop` under a fresh id with the victim's `pubkey` and `nonce`, then `seal_stop`.
  5. The enclave decrypts a valid stop, derives the victim's trade key from the unchanged `key_id`, and sends an IOC at mark plus or minus 5% with reduce-only off. Hyperliquid books it on the victim's account because the victim approved that agent. Repeat with the side flipped and new ids.
- Impact: positions of chosen size and side on any account that ever placed a hidden stop, at up to 5% slippage plus fees each round, until liquidation. Today A1 already gives the relayer more (the seed and every `key_id`), so nothing new is exposed yet; after the split this is the remaining path from the relayer to user funds.
- Fix: in the enclave, refuse to arm any stop whose `reduce_only` is false while entry orders are off (the arming filter at `watcher/src/state.rs:301`, plus a test), rebuild, and pin the new PCRs. The MAC on phone inputs (A2) does not replace this: it binds a stop to its creator's one-time key, not `key_id` to an owner, so anyone who learns a `key_id` can still build a valid entry stop for it. A3's double fire would also open positions instead of closing them.
- Verify after the fix: a unit test that a sealed stop with `reduce_only` false is never armed and never produces an order.

### I3. The phone closes a position because the stop PDA says FIRED, and the operator controls what that PDA says

- Status: fixed in a2470af (#18).
- Severity: Important. Needs only the operator role, so it survives the A1 split, and the A2 MAC does not stop it (the operator can re-add the same id with its own valid stop, as `docs/g2-design.md` notes).
- Location: `ios/Ion/Model/StopsModel.swift:165-166` (`chainFired` skips the price check), `:131-132` and `:142-146` (`backstop_fired` and reconnect reconcile), `:353-363` (reads only the status byte at the PDA); `program/programs/ion/src/lib.rs:589-597` (`retire_stop` closes a live stop), `:188-200` (`add_stop` takes any id), `:500-501`.
- Exploit path: the user has live stop X on a position, app in the foreground with trading unlocked. The operator sends `retire_stop(X)`, then `add_stop(X)` with a stop it encrypts itself (`above`, trigger 1), `post_window` with fresh Pyth updates, `check([X])`: X is FIRED. It sends SSE `backstop_fired {ids: [X]}`. The phone reads status FIRED, skips `crossed()`, and signs a reduce-only IOC at mid plus or minus 5% with its fast key (or the private position key).
- Impact: the user's position is closed at a moment the relayer picks, with the price nowhere near the trigger. The code's own rule ("the relayer's word alone never closes a position") fails.
- Fix: record the stop account's `master_nonce` (offset 26, from the program's monotonic counter, so a re-created account always differs) when the seal confirms, and treat a FIRED account with another `master_nonce` as replaced: never close on it, tell the user.

### I4. A host that delays the Hyperliquid stream learns trigger levels or forces closes on new stops

- Status: fixed in 2a161ce (#20). Marks are dated by Hyperliquid's clock (an `l2Book` request every 500 ms on the same WebSocket); the enclave refuses marks dated over 3 s ago, older than the last applied mark of the coin, or before the end of the stop's `created_at` second, and holds heartbeats while the stream clock is stale. Residual: normal lag is up to about 1.75 s (p99), so a host can add a delay under about 1.2 s and nothing notices; it can slow a fire by that much. The stop-age rule uses the chain's `created_at`, and the devnet clock runs 1 to 2 s behind wall time, so a mark from up to that long before a stop existed can still fire it (within the 3 s rule); older replays are refused.
- Severity: Important. Needs no key and no admin or operator power: only the parent host's vsock proxy.
- Location: `watcher/src/marks.rs:110-116` (a mark is coin and `markPx`, no time), `:148` (age is local receipt time), `watcher/src/net.rs:178` (a 60 s read deadline is the only liveness check), `watcher/src/state.rs:321-352` (`on_mark` checks no mark time and no stop age; `Stop.created_at` is never parsed).
- Exploit path: TLS stops forging, not delaying. The host reads Hyperliquid's stream at full speed and hands the enclave the records late (a standing lag, or near-freeze) while the enclave's pings keep the session and the 60 s deadline alive. A user adds stop X; it is armed at once. The host then releases the buffered records one at a time, so X is checked against prices from before it existed. (a) Disclosure: the host stalls the `/exchange` connection; the fire shows up as a write right after the record it just released, plus `fired {ok: false}` and X leaving the heartbeat ids. Matched against its own copy of the public mark history, that gives the coin, the direction and the trigger to within one mark step, and nothing reaches Hyperliquid. (b) Forced trade: it lets the order through, and the position closes though the live price never crossed the stop after it was created.
- Impact: stop levels disclosed before they fire, for every new stop whose trigger lies inside the replayed price range, or forced closes. The heartbeat's `mark_age_ms` stays near 1 s, so nothing notices. This is the enclave's twin of the program's `WindowBeforeStop` rule.
- Fix: date marks with server time (`l2Book` or `bbo` frames carry `time`), keep the latest server time per coin, hold fires and heartbeats when it is more than about 3 s older than the NSM-checked clock (the backstop then takes over), and never fire a stop on a mark dated before its `created_at`.

### I5. The seed offer is not attested, and later enclaves adopt any stored seed

- Status: fixed in 6cbe1f3 and ef05150 (#20). While an offer stands, `attest` puts SHA-256("ion-store-secret-v1" || pubkey || nonce || cts) in `user_data`; the relayer checks that binding on the registration attestation before `set_watcher` and stores only the attested bytes. Residual: a later enclave still adopts the stored seed (it must, to survive restarts), so the fix protects only seeds stored after it. The devnet seed in use was stored before this fix and was not reset, because `reset_secret` revokes every approved agent (mainnet blocker 4b).
- Severity: Important. Today it sits inside A1; it is listed because the planned A1 fix (attest the watcher key) leaves it open.
- Location: `watcher/src/control.rs:29-39` (the unauthenticated hello carries `store_secret`), `:96` (`attest` sets no `user_data`), `watcher/src/state.rs:248` (an enclave with no seed accepts any seed sealed to its epoch); `relayer/src/watcher.ts:106-115`, `:170-173` (stores the hello's offer as received).
- Exploit path: at first boot (or after any `reset_secret`) the enclave sends `hello {x25519: K, store_secret: Enc(S)}`. The host forwards it with K intact and the offer replaced by its own Enc(S') to the public MXE key. K's attestation passes, so `set_watcher(K)` and `store_secret(S')` run. The host kills that enclave before it reports `mismatch`; the next attested enclave boots with Secret stored, receives S' through `seal_secret`, and goes `ready`. Every later enclave inherits S'.
- Impact: every trade key is HKDF(S', key_id) with S' known to the host; each user's agent key falls to an offline multi-target search over 64-bit `key_id`s against the public agent addresses, the class of search PR #12 judged must-fix.
- Fix: while an offer exists, `attest` puts SHA-256("ion-store-secret-v1" || pubkey || nonce || cts) in `user_data`, and whoever runs `store_secret` verifies that document for the same key and exact offer bytes first.

### I6. The mark used by stop checks is frozen for every coin not on screen

- Status: fixed in a2470af (#18).
- Severity: Important. No attacker needed.
- Location: `ios/Ion/Hyperliquid/HLClient.swift:127-133` (`activeAssetCtx` is subscribed for the coin on screen only), `ios/Ion/Model/AppModel.swift:118-120` (entries are never cleared), `ios/Ion/Model/StopsModel.swift:166`, `:215-221`, `ios/Ion/Views/HiddenStopViews.swift:140`.
- Exploit path: the user holds ETH and BTC and last viewed ETH at 3,000. (a) ETH falls through the hidden stop at 2,900; the watcher's IOC is refused in the fast move and the relayer reports `fired {ok: false}`; the phone compares the stop with the frozen 3,000, says the price has not reached it, and does not close. The public disaster stop was cancelled at seal, so the position runs unprotected. (b) ETH is at 3,300; the user adds a take-profit, the prefill sits 2% above the frozen mark (3,060), the wrong-side guard passes, and the watcher closes the long at once.
- Impact: a stop-loss that does not close, or a position closed the moment the user meant to protect it.
- Fix: use `app.mids[coin]` (refreshed for every perp on each `allMids` push) in all three places, or stamp `assetContext` entries with a time and refuse old ones.

### I7. Every Shield refresh hands the bridge the slot id and the deposit key together

- Status: fixed in a2470af (#18).
- Severity: Important. Same family as the documented "relayer sees request timing", but it survives the planned fixes (separate connections, Tor) because one function makes both requests back to back.
- Location: `ios/Ion/Model/ShieldModel.swift:204-218` (`refreshNow`: `GET /slot/<slot_id>`, then `GET /wallet/<deposit key>`), called after every deposit, setup, withdraw, private open and close, and on every pull to refresh.
- Exploit path: the bridge (or anyone reading its request log) pairs deposit key Y with slot S; S then names each fresh Hyperliquid address in `fund_request` on chain. Also: the bridge returns the slot's `balance_ct` and nonce (L9), Rescue is additive, and `refreshNow` throws before the wallet request when the decrypted value is 2^64 or more, so a shifted ciphertext leaks one bit of the hidden balance per refresh.
- Impact: depositor to slot to every funded position, the link Shield exists to break, plus the private balance.
- Fix: read the deposit wallet and the Slot account (balance, nonce, cursor) from public RPC, never from the bridge, and never in the same flow as each other.

### L1. Shield `init_pool` and the comp-def initializers are open to anyone

- Severity: Low (deploy time only; the devnet pool and comp defs already exist).
- Location: `shield/programs/ion_shield/src/lib.rs:59-85` with `InitPool` at `:1024`; `:660-683` with `InitDepositCreditCompDef` at `:1499` and its four siblings (`payer` is any signer). The G2 program gates both (`program/programs/ion/src/lib.rs:59-62`, `:983-1004`, comp defs `has_one = admin`).
- Exploit path: on the mainnet deploy, an observer sends `init_pool` for the USDC mint first (the pool PDA is unique per mint) with itself as authority and the stand-in route, or sends `init_*_comp_def` with a dead URL (the circuit hash is pinned, so a URL can only break it, and the comp def cannot be re-created).
- Impact: a hostile pool authority (deny and allow, release control, A9 and C1 powers) if the deployer does not notice the failed init, or a permanently broken deployment that needs a new program id.
- Fix: require the program's upgrade authority in `InitPool` and the pool authority in the comp-def contexts, as G2 does.

### L2. A cancelled or failed Shield slot computation can reuse the balance keystream

- Severity: Low (needs a computation pending for 1,500 slots, or a callback transaction that fails after its output is on chain).
- Location: `shield/programs/ion_shield/src/lib.rs:769-775` (`slot_args` passes `slot.nonce`), `:797-809` (`finish_slot` moves the nonce only when a result is adopted), `:609-638` (`cancel_op` unlocks the slot and leaves the nonce); `shield/encrypted-ixs/src/lib.rs:84`, `:119`, `:153` (`balance.owner.from_arcis` encrypts with the input nonce plus one).
- Exploit path: a slot computation stays pending past `STALE_SLOTS` (devnet callbacks have landed 124 to 125 s late), anyone cancels it, and the slot's next op runs from the same stored state. When the cancelled computation's callback lands, its output is published even though `callback_applies` ignores it (a failing callback transaction is recorded with its data too). Two new balances now sit under the same view key and nonce, so `c1 - c2 = b1 - b2 mod p` for anyone. With different windows (more entries appended in between) the difference is the sum of the credits one read matched and the other did not.
- Impact: shows which public inbox amounts belong to a slot, which links a depositor to the slot's fundings, the link Shield exists to hide.
- Fix: never reuse an output nonce: give each slot circuit a separate output owner (the view key plus a program-supplied nonce from a counter, as G2 does with `Config.nonce_counter`) and store that nonce on success.

### L3. Shield callbacks treat a bad output signature as an aborted computation

- Severity: Low.
- Location: `shield/programs/ion_shield/src/lib.rs:199-204`, `:301-306`, `:362-367`, `:451-459`, `:538-546` (`Err(_) => None` covers both a `Failure` and a failed BLS check). G2 fails the callback on a bad signature instead (`program/programs/ion/src/lib.rs:742-757`).
- Exploit path: a party that can put a callback through Arcium's `callback_computation` (it needs an Arx node signer) sends the Shield callback with garbage output bytes before the honest one. `verify_output` fails, the op is marked `FAILED` (deposit refunded, funding or withdraw denied, a stand-in return sent back to the mirror), and the honest callback is ignored because the op is no longer pending.
- Impact: one node, not the cluster, decides Shield outcomes; with L2, the honest output it pre-empted later pairs with a retry under the same nonce. Whether `callback_computation` already checks the output is inside Arcium and was not verified here.
- Fix: use G2's `verified()` pattern: return an error on a bad signature, `Ok(None)` only for `Failure`.

### L4. The relayer API is reachable from any web page on the Mac while the tunnel is up

- Severity: Low. Accepted item A12 says the API has no auth and is reached through loopback plus SSH only; a browser on the Mac is a third way in.
- Location: `relayer/src/server.ts:18-28` (every body is parsed as JSON whatever its content type; no Host or Origin check), `relayer/src/main.ts:100-112`.
- Exploit path: with `ssh -L 8787:127.0.0.1:8787` open, any page the Mac's browser loads sends `fetch("http://127.0.0.1:8787/stops/<id>/retire", {method: "POST", mode: "no-cors"})` for every live stop id (ids are public on chain), or POSTs `{"enabled": false}` as `text/plain` to `/backstop`. These are simple requests: no preflight, and the side effect happens even though the page cannot read the answer.
- Impact: drops live hidden stops (the disaster stop is already gone once a stop is sealed) and turns the backstop off.
- Fix: require a bearer token on every route (the phone front needs one anyway) and reject any request with an `Origin` header or a `Host` other than `127.0.0.1:8787`.

### L5. A stale `programSubscribe` notification re-arms a cancelled stop at a time the host picks

- Severity: Low. Worse than A13 in timing: there the window starts at the cancel; here the host picks it.
- Location: `watcher/src/chain.rs:92-123` (`context.slot` ignored), `:37-51` (sweeps without `withContext`), `watcher/src/state.rs:290` (only `fired` blocks a re-arm).
- Exploit path: the host lags the enclave's Solana WebSocket as in I4. The user cancels stop X; a sweep drops it. Hours later the host releases the buffered seal notification for X; the enclave arms X again until the next sweep (about 30 s, or up to 65 s if it also stalls the sweep). With I4 unfixed it can replay a crossing inside that window. The same rollback can return a deregistered enclave to its old epoch.
- Impact: a stop the chain and the phone show as cancelled fires a reduce-only IOC.
- Fix: keep a `closed` set of ids that disappeared from a sweep and check it next to `fired`; carry `context.slot` on every update and ignore anything at or below the last slot applied for that account.

### L6. A relayer `fired ok:true` is believed, and the user's Clear then removes every protection

- Severity: Low (needs a user tap).
- Location: `ios/Ion/Model/StopsModel.swift:122-124` (sets `.fired` with no chain read), `:279-306` (`cancel` spends the cancel key on a still-live stop, then cancels the Hyperliquid disaster stop).
- Exploit path: the relayer sends `fired {id, ok: true}` for a stop that did not fire. The row shows "Fired by the enclave" and Clear; backstop events now skip it. The user taps Clear; the phone cancels the still-live hidden stop and its public disaster stop.
- Impact: an open position with no hidden and no public stop, while the app said the stop fired. A12 lets the relayer retire a stop, but not cancel the Hyperliquid disaster order; this path gets the phone to do it.
- Fix: keep the phase until the chain shows the stop FIRED or closed; in `cancel`, when the record says fired but the chain says live, keep the disaster stop and say so.

### L7. Failed private orders are logged under the vault's fast key

- Severity: Low.
- Location: `ios/Ion/Model/AppModel.swift:224`, `:241` (catch paths call `record` with logging on), against the guard at `:284-286` that only `submit` applies; `:374-399` (`latency.csv` in Documents, backed up, rows carry the fast key's address).
- Exploit path: a private open or close fails before sending (no mid yet, under 10 USD, size rounds to zero). The row "time, kind, coin, side, ms, vault fast key, error" lands in the backed-up file; the fresh address trades that coin in that minute in public.
- Impact: whoever reads the iCloud backup links the vault account to a private position.
- Fix: pass `log: account == .main` in both catch paths, or move the guard into `record`.

## Checked and fine

G2 program (`program/programs/ion/src/lib.rs`, circuits in `program/encrypted-ixs/src/lib.rs`):
- Nonces: `Config.nonce_counter` starts at 2^64 and moves by 2 per computation; outputs use n + 1; client nonces below 2^64 are enforced in `add_stop`, `cancel_stop` and `store_secret` (`:196`, `:525`, `:613`, `:915-919`).
- Output binding: `add_stop` and `store_secret` accept only the output nonce recorded at queue time (`:202`, `:251`, `:617`, `:650`); seals need the current watcher key and a nonce above the stored one (`:311`, `:366`, `:705-710`, `:809`).
- Callback authenticity: Arcium's `validate_callback_ixs` (top-level instruction right after `callback_computation`, which needs a node signer) plus the cluster BLS signature over output, slot and slot counter (`arcium-anchor` 0.16.0 `src/lib.rs:296-327`); a bad signature fails the callback (`:742-757`).
- Batches: remaining stops checked by owner, size, discriminator and live status, duplicates refused (`:759-793`); callbacks skip closed accounts; callback account lists match the queue-time lists in every handler.
- Pyth: owner, discriminator, Full verification, configured feed, newer than the coin's last window, high at least low, positive, checked exponent scaling (`:390-428`, `:843-876`); a window older than any stop in the batch is refused (`:437-456`).
- Roles: `initialize` needs the upgrade authority (`:983-1004`); comp defs, `set_watcher`, `store_secret`, `reset_secret`, `set_roles` need the admin; every queue needs the operator.
- Circuits reveal one bit per checked stop and one equality bit per cancel; unknown coins see the never-fire sentinel.
- `overflow-checks = true` in both workspaces.

Shield program (`shield/programs/ion_shield/src/lib.rs`, `cctp.rs`, circuits):
- Every token account is bound: vault, mirror and inbox by the pool's addresses, the depositor's account by mint and owner, the withdraw recipient by mint and then by `op.refund_to` in the callback, refunds by `op.refund_to` (`:847-852`, `:1084-1090`, callback contexts).
- No double credit: slot ids are unique per pool (PDA), the inbox is `zero` at init, the cursor starts at most at `count` and moves by `op.valid` only when a result is adopted; padding entries are masked in the circuit.
- One computation per slot (lock plus version); stale callbacks change nothing; a stale deposit refunds only to the recorded depositor account.
- `withdraw` pays only on approval and only to the recorded recipient.
- CCTP CPI pins both Circle program ids, mint recipient and destination caller (the forwarder), the hook (D from the batch) and `max_fee` at most 1%.
- `close_credit` signature parsing: one signature, all three instruction indexes on the verify instruction, address and message compared byte for byte; the receipt per nonce blocks a replay of one signed credit.
- Releases only after the window ended and nothing is pending.

Relayer and client:
- Attestation hard gate before `set_watcher`, `store_secret`, `seal_secret` or `reseal`: fresh 32-byte nonce, expected key as `public_key`, pinned non-zero PCR0 to PCR2, 5-minute age (`relayer/src/attest.ts:18-31`, `relayer/src/watcher.ts:146-149`).
- Reseal skips ids the watcher fired or that are being retired; the backstop checks only stops older than its window (`relayer/src/chain.ts:199-207`).
- Client encryption: fresh ephemeral X25519 key and 8 random bytes of nonce per encryption (`relayer/src/ion.ts:81-131`, `client/src/stop.ts`).
- No secrets in logs or committed files (gitleaks: all 77 hits are test vectors, public keys, addresses or signatures).

Watcher enclave (`watcher/`; the reviewed source hashes equal the `source` block in `pcrs.json`, so it is the measured image):
- TLS: rustls with default versions, webpki roots, server names from constants, no custom verifier, no plaintext fallback, capped response bodies (`net.rs:53-77`, `:137`). Marks and account data cannot be forged, only delayed (I4, L5).
- Control channel requests: only `attest`, `trade_key` and `refresh`; no stop field ever leaves; 16 KiB line cap; malformed JSON answered, never a panic (`control.rs:77-127`, `:199`). `attest` binds only the enclave's own key and cannot pass as a trade-key answer.
- Trade-key box: low-order points refused, AEAD-checked plaintext, keyed `user_data` (no offline `key_id` test), answers only with a confirmed seed (`keys.rs:136-172`, `state.rs:176-179`, `:267-273`).
- Seed offers: fresh one-time key, nonce below 2^64; constant-time seed compare; zeroize on drop (`keys.rs:17-29`, `:93-101`).
- Sealed-stop decoding matches the circuit's packing and rejects stray bits, coin out of range, zero size or trigger (`state.rs:38-51`, `:301`, `rescue.rs:53-79`); stops arm only for the enclave's own key and epoch; once per id per process.
- Orders: L1 agent signing with source `b` and no vault address, monotonic nonces, prices rounded toward the bound at 5 significant figures, sizes floored (`hl.rs:166-237`, `:330-368`).
- Verifiers (`verify/attestation.ts`, `verify/trade-key.ts`): COSE tag and shape, ES384 only, Sig_structure, pinned AWS root, chain valid at the document time, exact PCR0 to PCR2 (all-zero debug fails), exact nonce, key and `user_data`, age limit.
- Build and host: base image by digest, `--locked`, `FROM scratch`, no runtime args, env or files, `panic = "abort"`, debug mode only with an explicit flag (and refused by the PCR gate); no key, seed or stop field in any log line.

iPhone app (`ios/Ion`):
- Attestation port: COSE alg -35 only, Sig_structure, SHA-256 pin of the AWS root and `cabundle[0]` equal to it, SecTrust with that root as the only anchor at the document time, exact chain path, PCR0 to PCR2 against `watcher/pcrs.json`, debug documents refused, 300 s age; CBOR depth, length, duplicate-key and trailing-byte checks (`NitroAttestation.swift`, `CBOR.swift`).
- Watcher key read from the Config PDA over public RPC, never from the relayer; the seal must land on the attested epoch; MXE keys and program ids pinned and equal to `program/deploy.json`.
- Trade key: only an address that passed the keyed `user_data` check is approved; one `key_id` per account, so agent approvals never link accounts.
- Encryption: fresh ephemeral X25519 key and fresh random nonce below 2^64 per call; low-order results refused; field arithmetic reduced below p.
- Solana checks for deposit, fund_request and withdraw: one Shield instruction plus ComputeBudget, exact discriminator and length, amounts, sizes, destinations and ciphertexts byte for byte, withdraw recipient pinned (the gap is `open_slot` and the owner position, C2).
- Keychain items are `ThisDeviceOnly` and never synchronized; the vault key is wrapped to a Secure Enclave key with `.biometryCurrentSet`; ATS allows local networking only; backstop and disaster orders are reduce-only.

## Mainnet blockers

Everything here must change before real money, accepted testnet items included. Numbers in brackets are the accepted items (A) and the findings above.

Keys and roles:
1. [A1] Take the program admin key off the relayer: verify the Nitro attestation on chain (zk) or make admin a multisig of independent verifiers for `set_watcher`, `store_secret`, `reset_secret` and `set_roles`. Stated impact understates it: with admin the relayer gets the seed and, by resealing every live stop to its own key, every `key_id`, so it can sign orders on every account that approved a watcher trade key (agents trade, they cannot withdraw, but trading alone can empty an account).
2. Program upgrade authorities: G2 (`ion-g2.json`) and Shield (`ion-shield.json`, which is also the pool authority and the Shield relayer's fee payer) must move to a multisig with a timelock, or be frozen. Either can ship code that seals every stop to any key or moves the vault.
3. [A9, C1, I1] The Shield pool authority must not be a relayer key, and no fund path may depend on it: returns credited from the CCTP message itself, releases open to anyone.

Hidden stops:
4. [A2, I2, I3] A MAC or phone signature over the 8 stop fields and the stop id, checked before a stop goes live; the enclave refuses `reduce_only` false while entries are off; the phone binds every stop to its `master_nonce`, so a re-created id never closes a position.
4a. [I4, L5, I5] Server-timed marks and a stop-age rule in the enclave; slot-ordered chain updates and a closed-id set; the `store_secret` offer bound into the attestation and verified before it is stored (without it, the A1 fix does not protect the seed).
4b. [I5] A seed stored through the attested offer path. The devnet seed predates the I5 fix and was kept, because `reset_secret` revokes every approved agent (the iPhone app's included); a mainnet deployment starts from a fresh seed, and any reset must go through the bound offer.
5. [A3] Fire dedup (a write-ahead `firing` record the relayer honors, or a client order id proven to dedupe on Hyperliquid) before entry orders exist.
6. [A4] A backstop that does not need the phone online (orders the watcher pre-signs into the MXE).
7. [A12, L4] Authenticate the control channel (heartbeats and fire reports signed by the enclave key, the `store_secret` offer bound to the attestation through `user_data`), and put the API behind TLS with client auth and ownership checks on seal, cancel and retire.
8. [A13, A14] Bind check and cancel callbacks to a stop instance, add a Pyth maximum age against the chain clock, refuse sentinel triggers on chain, drop cancelled stops at once (account or log subscription), order sweeps by slot, check `hl_asset` against the venue's meta, fail closed on the clock check.
9. [A17] Read the watcher key and seal state from two independent RPCs, on the phone and in the enclave.

Shield:
10. [A5] Remove the stand-in route (`release_standin`, the mirror, the relayer's Hyperliquid treasury key).
11. [A6] Run `release_cctp` live, replace the testnet forwarder constant (`shield/programs/ion_shield/src/cctp.rs:16-22`) with mainnet's, and handle HyperCore deposit limits for fresh addresses and a failed forward.
12. [A8] Page the inbox. Filling it today costs nothing lasting: 512 deposits of 1 USDC, withdrawn afterwards, stop every deposit and every return for good.
13. [A7] Viewing keys and `prove_history`, if compliance needs them at launch. The deny list is per address and a fresh address passes it, so the off-chain screen is the real control.
14. [L1, L2, L3] Guard the initializers, use a fresh output nonce per slot computation, and fail callbacks on a bad signature.

App and operations:
15. [A15, A16] PR #16 lows L1 to L11, key residue in memory, and the passkey backup before the first deposit (`.biometryCurrentSet` destroys the vault key on a Face ID re-enrolment).
15a. [C2, I6, I7, L6, L7] Pin the slot owner and read the Slot account from RPC; use fresh mids for every stop check; read Shield balances from RPC, never from the bridge; believe fires only from chain state; keep private-account rows out of `latency.csv`.
16. [A10] Replace the SSH allowlist with SSM Session Manager. [A11] Replace the test bridge with a real Shield relayer API that the phone's message checks already fit.
17. Dependencies (osv-scanner, 2026-12-13): the enclave uses `crypto-bigint` 0.5.5 (RUSTSEC-2026-0387, timing variability in operations meant to be constant time; fixed in 0.7.6) for field arithmetic on secret keys, and `serde_cbor` 0.11.2 (unmaintained, RUSTSEC-2021-0127). `curve25519-dalek` 4.1.3 (RUSTSEC-2026-0620) affects only the AVX-512 backend, which a Graviton host never runs. Relayers: `ws` 8.21.0 (memory exhaustion through pongs), `toml` 3.0.0, `stream-json` 1.9.1, `zod` 3.25.76, `uuid` 8.3.2, `bigint-buffer` 1.1.5 (DoS and prototype-pollution class).
18. Mainnet constants and toolchain: Hyperliquid `source` and chain, Pyth and Arcium cluster ids, the CCTP forwarder; the patched SBPF v3 toolchain for Arcium 0.16 until Arcium ships a fix. Circuits are fetched from one GitHub repo: the pinned hash keeps them honest, but their availability rests on that repo.
