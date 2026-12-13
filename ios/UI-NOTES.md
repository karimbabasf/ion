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

(results appended as runs finish)

## Dead ends

## Left
