# Watcher notes: decisions, dead ends, evidence

Gate: Ion G2 watcher (branch `g2-watcher`, worktree `../ion-g2-watcher`). Contract: `docs/g2-design.md` (Watcher section; not edited here). Deviations from it are listed at the end.

## Decisions and why

- Rescue is ported (`src/rescue.rs`, about 250 lines), not taken from `arcis-compiler`. arcis-compiler 0.16.0 pulls Arcium's MPC `primitives` and `core-utils` with dev features, rayon, zk-elgamal-proof and rc-pinned crypto crates (der, pkcs8, sec1, block-buffer). All of that would sit inside the enclave that holds every stop, for a 250-line cipher. The port is pinned instead by vectors from Arcium's own TS client in both directions (`vectors/`), and by the devnet fixture once the program exists.
- Field arithmetic: crypto-bigint 0.5.5 constant-modulus Montgomery residues (constant time, no alloc).
- Crypto crates stay on the mature RustCrypto line (k256 0.13, x25519-dalek 2, chacha20poly1305 0.10, hkdf 0.12): one rand_core (0.6) and one generic-array across them.
- TLS: rustls 0.23 with the ring provider and webpki-roots compiled in. The image has no CA files, no DNS: the enclave dials vsock ports and uses the host name only for SNI and certificate checks.
- `panic = "abort"`: a bug anywhere stops the process, so heartbeats stop and the backstop takes over, instead of a half-alive watcher reporting healthy.
- Feature `local` (TCP instead of vsock, no NSM) exists for Mac dev runs and the Mac-side order example. The enclave image is built without it.
- Chain reads find Config, Secret and Stops by Anchor discriminator through getProgramAccounts, so the watcher needs no PDA math.

## Plan

1. Rescue port plus TS vectors (both directions). 2. HL signer plus SDK vectors, wire rules. 3. Account parsing, seed state machine, trade keys, trade_key box. 4. Net: vsock, TLS, HTTP keep-alive, WS. 5. Control channel. 6. NSM. 7. Reproducible EIF (Mac Docker for the binary and image, host nitro-cli for the EIF). 8. Host scripts and stub. 9. TS verifier. 10. Runs, PR, review, merge.

## Open

- deploy.json from the program agent does not exist yet (checked at start). Placeholders until then.
