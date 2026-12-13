use arcis::*;

// G0 spike circuits. `add_together` is the unchanged Hello World template and serves as the
// smallest-possible baseline. `check_N` approximates Ion's `check`: N encrypted triggers, one
// plaintext price, and a revealed bitmask of the triggers that fired. `probe_out_M` reveals
// M u64 values so the callback size limit can be found.
#[encrypted]
mod circuits {
    use arcis::*;

    pub struct InputValues {
        pub v1: u8,
        pub v2: u8,
    }

    #[instruction]
    pub fn add_together(input_ctxt: Enc<Shared, InputValues>) -> Enc<Shared, u16> {
        let input = input_ctxt.to_arcis();
        let sum = input.v1 as u16 + input.v2 as u16;
        input_ctxt.owner.from_arcis(sum)
    }

    // side 0 fires when the price is at or below the level (a long's stop), side 1 when it is
    // above the level (a long's take-profit). One ordered comparison per trigger.
    #[derive(Copy, Clone)]
    pub struct Trigger {
        pub price: u64,
        pub side: u8,
    }

    fn fired(price: u64, t: Trigger) -> bool {
        let at_or_below = price <= t.price;
        let up = t.side != 0;
        (at_or_below && !up) || (!at_or_below && up)
    }

    #[instruction]
    pub fn check_1(price: u64, book: Enc<Shared, [Trigger; 1]>) -> u64 {
        let t = book.to_arcis();
        let mut mask: u64 = 0;
        if fired(price, t[0]) {
            mask = 1;
        }
        mask.reveal()
    }

    #[instruction]
    pub fn check_8(price: u64, book: Enc<Shared, [Trigger; 8]>) -> u64 {
        let t = book.to_arcis();
        let mut mask: u64 = 0;
        for i in 0..8 {
            if fired(price, t[i]) {
                mask += 1u64 << i;
            }
        }
        mask.reveal()
    }

    #[instruction]
    pub fn check_32(price: u64, book: Enc<Shared, [Trigger; 32]>) -> u64 {
        let t = book.to_arcis();
        let mut mask: u64 = 0;
        for i in 0..32 {
            if fired(price, t[i]) {
                mask += 1u64 << i;
            }
        }
        mask.reveal()
    }

    #[instruction]
    pub fn check_64(price: u64, book: Enc<Shared, [Trigger; 64]>) -> u64 {
        let t = book.to_arcis();
        let mut mask: u64 = 0;
        for i in 0..64 {
            if fired(price, t[i]) {
                mask += 1u64 << i;
            }
        }
        mask.reveal()
    }

    #[instruction]
    pub fn check_128(price: u64, book: Enc<Shared, [Trigger; 128]>) -> [u64; 2] {
        let t = book.to_arcis();
        let mut mask = [0u64; 2];
        for i in 0..128 {
            if fired(price, t[i]) {
                mask[i / 64] += 1u64 << (i % 64);
            }
        }
        mask.reveal()
    }

    #[instruction]
    pub fn check_256(price: u64, book: Enc<Shared, [Trigger; 256]>) -> [u64; 4] {
        let t = book.to_arcis();
        let mut mask = [0u64; 4];
        for i in 0..256 {
            if fired(price, t[i]) {
                mask[i / 64] += 1u64 << (i % 64);
            }
        }
        mask.reveal()
    }

    #[instruction]
    pub fn check_512(price: u64, book: Enc<Shared, [Trigger; 512]>) -> [u64; 8] {
        let t = book.to_arcis();
        let mut mask = [0u64; 8];
        for i in 0..512 {
            if fired(price, t[i]) {
                mask[i / 64] += 1u64 << (i % 64);
            }
        }
        mask.reveal()
    }

    // Same comparison on MXE-owned ciphertext (no X25519 derivation), compiled only to compare
    // circuit weight with the Shared variant above.
    #[instruction]
    pub fn check_mxe_32(price: u64, book: Enc<Mxe, [Trigger; 32]>) -> u64 {
        let t = book.to_arcis();
        let mut mask: u64 = 0;
        for i in 0..32 {
            if fired(price, t[i]) {
                mask += 1u64 << i;
            }
        }
        mask.reveal()
    }

    // Sealing probes (Arcium's sealing pattern): re-encrypt the first K triggers of a book to a
    // recipient's X25519 key. The book holds Enc<Shared, [Trigger; N]> under the client's key;
    // the recipient (the watcher enclave in Ion's hybrid) passes its public key and a nonce as a
    // `Shared` argument and is the only party that can decrypt the output.
    #[instruction]
    pub fn seal_1(book: Enc<Shared, [Trigger; 1]>, watcher: Shared) -> Enc<Shared, [Trigger; 1]> {
        watcher.from_arcis(book.to_arcis())
    }

    #[instruction]
    pub fn seal_8(book: Enc<Shared, [Trigger; 8]>, watcher: Shared) -> Enc<Shared, [Trigger; 8]> {
        watcher.from_arcis(book.to_arcis())
    }

    #[instruction]
    pub fn seal_16(book: Enc<Shared, [Trigger; 16]>, watcher: Shared) -> Enc<Shared, [Trigger; 16]> {
        watcher.from_arcis(book.to_arcis())
    }

    // Output size probes: reveal M u64 values (8M bytes of plaintext output).
    #[instruction]
    pub fn probe_out_96(x: u64) -> [u64; 96] {
        let mut out = [0u64; 96];
        for i in 0..96 {
            out[i] = x + i as u64;
        }
        out.reveal()
    }

    #[instruction]
    pub fn probe_out_128(x: u64) -> [u64; 128] {
        let mut out = [0u64; 128];
        for i in 0..128 {
            out[i] = x + i as u64;
        }
        out.reveal()
    }
}
