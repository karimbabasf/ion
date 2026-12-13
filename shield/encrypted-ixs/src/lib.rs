use arcis::*;

// Ion Shield circuits. The pool's balance sheet lives in two places:
//
// - The inbox: an append-only list of credits. Each entry holds a public amount and the id of
//   the slot it credits, encrypted to the MXE. Deposits and returns from closed positions write
//   entries, so no credit transaction names the slot it pays.
// - Slots: one per user balance, keyed by a random 128-bit id. A slot holds its balance
//   encrypted to the owner's X25519 view key and a public cursor into the inbox.
//
// A slot reads the inbox in windows of W entries and adds every entry whose encrypted id equals
// its own. Every slot reads every entry after its start, so a read reveals nothing about which
// entries matched. See docs/shield.md.
#[encrypted]
mod circuits {
    use arcis::*;

    // Entries read per computation. Each extra entry is one decryption and one 128-bit
    // equality test inside the circuit.
    const W: usize = 8;

    // Balance after reading one window. `fresh` (set by the program, never by the user) means
    // the slot has never been written by a computation, so its stored ciphertext is ignored.
    // Entries at index >= `valid` are padding and never count.
    fn settle(
        slot_id: u128,
        fresh: bool,
        stored: u64,
        ids: [u128; W],
        amounts: [u64; W],
        valid: u8,
    ) -> u64 {
        let mut balance = if fresh { 0u64 } else { stored };
        for i in 0..W {
            if (i as u8) < valid && ids[i] == slot_id {
                balance += amounts[i];
            }
        }
        balance
    }

    // The depositor's phone encrypts the slot id under a one-time X25519 key. The circuit
    // re-encrypts it to the MXE so the inbox entry can be read by later computations without a
    // key exchange per entry.
    #[instruction]
    pub fn deposit_credit(slot: Enc<Shared, u128>) -> Enc<Mxe, u128> {
        Mxe::get().from_arcis(slot.to_arcis())
    }

    // Same as deposit_credit, for USDC that came back from a closed position.
    #[instruction]
    pub fn close_credit(slot: Enc<Shared, u128>) -> Enc<Mxe, u128> {
        Mxe::get().from_arcis(slot.to_arcis())
    }

    // Reads one inbox window into the slot's balance.
    #[instruction]
    pub fn absorb(
        slot_id: u128,
        fresh: bool,
        balance: Enc<Shared, u64>,
        e0: Enc<Mxe, u128>,
        e1: Enc<Mxe, u128>,
        e2: Enc<Mxe, u128>,
        e3: Enc<Mxe, u128>,
        e4: Enc<Mxe, u128>,
        e5: Enc<Mxe, u128>,
        e6: Enc<Mxe, u128>,
        e7: Enc<Mxe, u128>,
        amounts: [u64; 8],
        valid: u8,
    ) -> Enc<Shared, u64> {
        let ids = [
            e0.to_arcis(),
            e1.to_arcis(),
            e2.to_arcis(),
            e3.to_arcis(),
            e4.to_arcis(),
            e5.to_arcis(),
            e6.to_arcis(),
            e7.to_arcis(),
        ];
        let b = settle(slot_id, fresh, balance.to_arcis(), ids, amounts, valid);
        balance.owner.from_arcis(b)
    }

    // Reads one window, then debits `size` if the balance covers it. Reveals only whether it
    // was approved; the program already holds the size and destination in plaintext.
    #[instruction]
    pub fn fund_request(
        slot_id: u128,
        fresh: bool,
        balance: Enc<Shared, u64>,
        e0: Enc<Mxe, u128>,
        e1: Enc<Mxe, u128>,
        e2: Enc<Mxe, u128>,
        e3: Enc<Mxe, u128>,
        e4: Enc<Mxe, u128>,
        e5: Enc<Mxe, u128>,
        e6: Enc<Mxe, u128>,
        e7: Enc<Mxe, u128>,
        amounts: [u64; 8],
        valid: u8,
        size: u64,
    ) -> (Enc<Shared, u64>, bool) {
        let ids = [
            e0.to_arcis(),
            e1.to_arcis(),
            e2.to_arcis(),
            e3.to_arcis(),
            e4.to_arcis(),
            e5.to_arcis(),
            e6.to_arcis(),
            e7.to_arcis(),
        ];
        let b = settle(slot_id, fresh, balance.to_arcis(), ids, amounts, valid);
        let approved = b >= size;
        let after = if approved { b - size } else { b };
        (balance.owner.from_arcis(after), approved.reveal())
    }

    // Same shape as fund_request, for a withdrawal of any amount to a Solana address.
    #[instruction]
    pub fn withdraw(
        slot_id: u128,
        fresh: bool,
        balance: Enc<Shared, u64>,
        e0: Enc<Mxe, u128>,
        e1: Enc<Mxe, u128>,
        e2: Enc<Mxe, u128>,
        e3: Enc<Mxe, u128>,
        e4: Enc<Mxe, u128>,
        e5: Enc<Mxe, u128>,
        e6: Enc<Mxe, u128>,
        e7: Enc<Mxe, u128>,
        amounts: [u64; 8],
        valid: u8,
        amount: u64,
    ) -> (Enc<Shared, u64>, bool) {
        let ids = [
            e0.to_arcis(),
            e1.to_arcis(),
            e2.to_arcis(),
            e3.to_arcis(),
            e4.to_arcis(),
            e5.to_arcis(),
            e6.to_arcis(),
            e7.to_arcis(),
        ];
        let b = settle(slot_id, fresh, balance.to_arcis(), ids, amounts, valid);
        let approved = b >= amount;
        let after = if approved { b - amount } else { b };
        (balance.owner.from_arcis(after), approved.reveal())
    }
}
