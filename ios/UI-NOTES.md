# G4 UI notes (hidden stops and Ion Shield screens)

Decisions, dead ends and results for the G4 views and the end-to-end UI test. Folded into NOTES.md by the gate owner.

## Decisions

| Decision | Why |
|---|---|
| No new tabs. Positions, Trade and Wallet each gain one block; two sheets (add hidden stop, deposit or withdraw) | Karim asked for a simple UI with the fewest screens. |
| A private position reuses `PositionCard`, with a "Private" tag (lock symbol, accent text, no pill) and "Close and return" | Same facts as a vault position; the tag is the only difference that matters to the user. |
| A private position with no live Hyperliquid position (funding, waiting for funds, returning, or open after a stop fired) shows its stage in words and one "Return funds" button | `closePrivate` already skips the close when nothing is open, so one button covers every leftover state. |
| Stop state is a text label with one SF Symbol, colored by meaning: Sealing (spinner, grey), Watched by enclave (accent), Backstop only (amber), Fired (white), failure text (orange error token) | Design law bans pills with colored dots; green and red mean long and short in this app, so no stop state uses them. |
| Fired and failed stops show "Clear", live ones "Cancel"; stops whose position is gone list under "Hidden stops without a position" | Brief: the user must be able to clear fired stops after the position is gone. `StopsModel.cancel` only calls the relayer for live, unsealed or sealing stops. |
| The add-stop sheet closes as soon as the new stop appears in the list (phase Sealing), not when the seal confirms | The seal takes tens of seconds; the row carries Sealing to Watched. Errors before the stop exists (validation, watcher attestation, trade key) stay in the sheet; later errors land on the row as failure text. |
| Prefill: trigger 2% from the mark on the losing side for a stop, the winning side for a take-profit, rounded away from the mark on the venue's price grid; size = the whole position | Brief. Rounding away keeps the prefill on the safe side of 2%. |
| Trade: a "Private" switch inside the order card; on, it shows the funding sizes (above-balance sizes disabled), forces Market (Limit disabled), hides the trading-key notice and shows the Shield progress or error in the receipt line | `openPrivate` places a market order from a fresh address; the vault's trading key and margin settings do not apply. |
| Safety stop distance: a Stepper, 1% to 10% in 1% steps, on a small Wallet card | `StopsModel.disasterDistance` is persisted; whole percents are enough for a disaster stop. |
| Withdraw has no "Max" | Fees on a round trip make the exact balance move; the field shows the available balance instead. |

## End-to-end test

`ios/scripts/e2e.sh <udid> <out>` on a dedicated simulator, "Ion G4 E2E" (FBCE29A1, a clone of the iPhone 17 Pro Max one), derived data under /private/tmp/claude-501/ion-g4-e2e/.

- run1 (2026-12-13 10:25): set up 22 s, test USDC 31 s, deposit 100 at 50 s. Then "The pool did not approve this funding." Root cause in the bridge (below). The pool had in fact approved it and the stand-in paid 100 USDC to the fresh address 18 s later; the test's teardown (`G4Recovery`) tapped Return funds until the close_credit went through (10:27:20). Treasury 105.93 to 104.93 (the 1 USDC new-address fee); the fresh address is back to 0.

- run2 (2026-12-13 10:30, after the bridge fix): passed, 363 s of test. Set up 19 s, deposit at 48 s, private position open 32 s after the Long tap (fund_request, batch, stand-in payment, order), stop-loss 2% away watched by the enclave 19 s after Seal, cancel 9 s. Near stop at 48,245 with the mark at 48,265 (4 bps): **fired**, 65 s after Seal. Return of the funds: balance 98.94 (round trip cost 1.06 USDC), withdraw 10: 88.94. Treasury 104.93 to 103.87. e2e.sh then tripped on a zsh glob with no old shots (fixed with `(N)`); screenshots copied by hand for that run.

- run3 (2026-12-13 10:42, final code): `e2e passed in 566 s` (538 s of test). Position open 31 s after the tap, stop watched 18 s after Seal. Near stop at 48,123 with the mark at 48,143: **did not fire** in 6 minutes (BTC moved up), so the test cancelled it. Round trip cost 1.01 USDC (balance 98.99), withdraw 10: 88.99. Treasury 103.87 to 102.86. ios/screenshots/g4-01 to g4-24 are this run; g4-20b and g4-21b are run2's fired-stop states.

## Bridge and model fixes the run exposed

| File | Change | Why |
|---|---|---|
| ios/bridge/shield-bridge.ts `sendAndWait` | `valid` for fund_request and withdraw is now the circuit's verdict: 1 if the funding is in the batch (fund_request) or the fresh recipient account holds the amount (withdraw), else 0 | `Op.valid` is the number of inbox entries the circuit read (0 after an absorb), not the approval. The phone checks `valid == 1`, so every approved funding read as refused, and the phone dropped a position the pool then paid. Withdrawals had the same bug. |

## Interface review (fresh read-only reviewer, better-interface, 2026-12-13)

4 HIGH, 5 MEDIUM, 2 LOW, 9 dropped below the bar. Taken: Reduce Motion gate on both new numeric transitions; a "Funding for the fresh address" label over the size chips (the $100 chip sat under the $100 order preset); VoiceOver announcement when a stop changes state (the seal lands after the sheet closed); Cancel and Clear widths grow at large Dynamic Type; the accent left the Private tag and the Watched label (Theme.swift reserves it for actions).
Not taken, and why:
- Two-tap confirm on Cancel stop: the app's order Cancel and Close at market are one tap, and a cancelled stop is undone by adding one.
- Disabled buttons look like plain text: that is FillButtonStyle's shared disabled look, and the brief asks for above-balance sizes to be disabled.
- "Backstop only" reworded: the brief names the label.
- Error copy in the models ("The deposit did not go through.", "Not sent"), and the withdrawal line that shows only 6 characters of the address with no screen for withdrawn funds: model text and a missing feature, outside this gate (see Left).

## Dead ends

## Left

- Model error copy that names no next step (ShieldModel deposit, withdraw, fund and close errors; StopsModel "Not sent" and "Backstop fire failed: <raw error>").
- Withdrawn USDC sits on fresh Solana keys the phone keeps (`Secrets.withdrawKeys`), but no screen shows or spends them; `lastWithdrawal` shows the first 6 characters only.
- A private position stuck in `.funding` after an app kill mid-request has no way out in the UI (Return funds is hidden for `.funding` because nothing has been paid yet).
