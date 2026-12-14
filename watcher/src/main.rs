//! The enclave entry point. Boot order: clock check, X25519 key, Hyperliquid lot sizes, a first
//! chain sweep (so hello knows the Secret state), then the control, chain, mark and exchange tasks.
//! Takes no arguments and reads no files or environment: everything else is baked in.

use std::{
    sync::{Arc, Mutex},
    time::Duration,
};

use ion_watcher::{
    chain, config, control, log,
    marks,
    net::{self, Http},
    state::Core,
};
use rand_core::OsRng;
use tokio::sync::{mpsc, Mutex as AsyncMutex};
use x25519_dalek::StaticSecret;

/// Checks the clock against an AWS-signed attestation timestamp and corrects it if off by more
/// than CLOCK_TOLERANCE_MS. The host controls the enclave's starting clock; AWS's PKI does not.
/// Mark freshness (state::MARK_MAX_AGE_MS) is measured against this clock, so it stays tight.
#[cfg(not(feature = "local"))]
const CLOCK_TOLERANCE_MS: i64 = 250;

#[cfg(not(feature = "local"))]
fn check_clock(pubkey: &[u8; 32]) {
    use ion_watcher::{nsm, time};
    let mut nonce = [0u8; 16];
    rand_core::RngCore::fill_bytes(&mut OsRng, &mut nonce);
    match nsm::attestation(pubkey, &nonce, None).ok().and_then(|d| nsm::doc_timestamp_ms(&d)) {
        Some(signed) => {
            let local = time::now_ms();
            let off = local as i64 - signed as i64;
            if off.abs() > CLOCK_TOLERANCE_MS {
                match time::set_ms(signed) {
                    Ok(()) => log!("clock: was off by {off} ms from the NSM timestamp; set"),
                    Err(e) => log!("clock: off by {off} ms and could not be set: {e}"),
                }
            } else {
                log!("clock: within {off} ms of the NSM timestamp");
            }
        }
        None => log!("clock: no NSM timestamp"),
    }
}

#[cfg(feature = "local")]
fn check_clock(_: &[u8; 32]) {}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let p = config::ACTIVE;
    log!("boot: ion-watcher {} network={} hl={} solana={} program={} placeholder_config={}", env!("CARGO_PKG_VERSION"), p.name, p.hl.name(), p.solana.name(), p.program_id, p.placeholder);
    if p.placeholder {
        // A profile whose program is not deployed yet: no key, no hello, nothing signed. The image
        // exists to be measured, never to run.
        log!("boot: placeholder config, refusing to run");
        std::future::pending::<()>().await;
    }
    let secret = StaticSecret::random_from_rng(OsRng);
    let core = Core::new(secret, config::MXE_X25519);
    let pubkey = core.x25519_pub;
    log!("boot: x25519 {}", hex::encode(pubkey));
    check_clock(&pubkey);
    let core = Arc::new(Mutex::new(core));

    let mut info = Http::new(&net::HYPERLIQUID);
    loop {
        match marks::load_meta(&mut info).await {
            Ok(m) if !m.asset.is_empty() => {
                log!("boot: hyperliquid {} meta, {} perps", p.hl.name(), m.asset.len());
                core.lock().unwrap().set_meta(m);
                break;
            }
            Ok(_) => log!("boot: empty hyperliquid meta"),
            Err(e) => log!("boot: hyperliquid meta failed: {e}"),
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
    drop(info);

    let mut rpc = Http::new(&net::SOLANA);
    // The cluster must be the profile's before any account is read (see network::Solana).
    loop {
        match chain::genesis_hash(&mut rpc).await {
            Ok(g) if g == p.solana.genesis_hash() => {
                log!("boot: solana {} genesis {g}", p.solana.name());
                break;
            }
            Ok(g) => {
                log!("boot: solana genesis {g} is not {}; refusing to run", p.solana.name());
                std::future::pending::<()>().await;
            }
            Err(e) => log!("boot: getGenesisHash failed: {e}"),
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
    loop {
        match chain::sweep(&mut rpc, &core).await {
            Ok(s) => {
                let c = core.lock().unwrap();
                log!("boot: getProgramAccounts config={} secret={} stops={} armed={} in {} ms; secret_state={}; refused coins {:?}", s.config, s.secret, s.stops, s.armed, s.ms, c.secret_state(), c.refused_coins());
                drop(c);
                break;
            }
            Err(e) => log!("boot: chain sweep failed: {e}"),
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
    drop(rpc);

    let (refresh_tx, refresh_rx) = mpsc::channel(4);
    let (fired_tx, fired_rx) = mpsc::channel(1024);
    let exchange = Arc::new(AsyncMutex::new(Http::new(&net::HYPERLIQUID)));

    tokio::spawn(control::run(core.clone(), refresh_tx, fired_rx));
    tokio::spawn(chain::run(core.clone(), refresh_rx));
    tokio::spawn(marks::keep_warm(exchange.clone()));
    tokio::spawn(marks::run(core.clone(), exchange, fired_tx));

    #[cfg(not(feature = "local"))]
    loop {
        tokio::time::sleep(Duration::from_secs(600)).await;
        check_clock(&pubkey);
    }
    #[cfg(feature = "local")]
    std::future::pending::<()>().await;
}
