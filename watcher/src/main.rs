//! The enclave entry point. Boot order: clock check, X25519 key, Hyperliquid lot sizes, a first
//! chain sweep (so hello knows the Secret state), then the control, chain, mark and exchange tasks.
//! Takes no arguments and reads no files or environment: everything else is baked in.

use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};

use ion_watcher::{
    chain, config, control, log,
    marks::{self, MarkTimes},
    net::{self, Http},
    state::Core,
};
use rand_core::OsRng;
use tokio::sync::{mpsc, Mutex as AsyncMutex};
use x25519_dalek::StaticSecret;

/// Checks the clock against an AWS-signed attestation timestamp and corrects it if off by more
/// than a second. The host controls the enclave's starting clock; AWS's PKI does not.
#[cfg(not(feature = "local"))]
fn check_clock(pubkey: &[u8; 32]) {
    use ion_watcher::{nsm, time};
    let mut nonce = [0u8; 16];
    rand_core::RngCore::fill_bytes(&mut OsRng, &mut nonce);
    match nsm::attestation(pubkey, &nonce, None).ok().and_then(|d| nsm::doc_timestamp_ms(&d)) {
        Some(signed) => {
            let local = time::now_ms();
            let off = local as i64 - signed as i64;
            if off.abs() > 1000 {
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
    log!("boot: ion-watcher {} placeholder_config={} program={}", env!("CARGO_PKG_VERSION"), config::PLACEHOLDER, config::PROGRAM_ID);
    let secret = StaticSecret::random_from_rng(OsRng);
    let core = Core::new(secret, config::MXE_X25519);
    let pubkey = core.x25519_pub;
    log!("boot: x25519 {}", hex::encode(pubkey));
    check_clock(&pubkey);
    let core = Arc::new(Mutex::new(core));

    let mut info = Http::new(&net::HYPERLIQUID);
    loop {
        match marks::load_sz_decimals(&mut info).await {
            Ok(m) if !m.is_empty() => {
                log!("boot: hyperliquid meta, {} perps", m.len());
                core.lock().unwrap().set_sz_decimals(m);
                break;
            }
            Ok(_) => log!("boot: empty hyperliquid meta"),
            Err(e) => log!("boot: hyperliquid meta failed: {e}"),
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
    drop(info);

    let mut rpc = Http::new(&net::SOLANA);
    loop {
        match chain::sweep(&mut rpc, &core).await {
            Ok(s) => {
                log!("boot: getProgramAccounts config={} secret={} stops={} armed={} in {} ms; secret_state={}", s.config, s.secret, s.stops, s.armed, s.ms, core.lock().unwrap().secret_state());
                break;
            }
            Err(e) => log!("boot: chain sweep failed: {e}"),
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
    drop(rpc);

    let times: MarkTimes = Arc::new(Mutex::new(HashMap::new()));
    let (refresh_tx, refresh_rx) = mpsc::channel(4);
    let (fired_tx, fired_rx) = mpsc::channel(1024);
    let exchange = Arc::new(AsyncMutex::new(Http::new(&net::HYPERLIQUID)));

    tokio::spawn(control::run(core.clone(), times.clone(), refresh_tx, fired_rx));
    tokio::spawn(chain::run(core.clone(), refresh_rx));
    tokio::spawn(marks::keep_warm(exchange.clone()));
    tokio::spawn(marks::run(core.clone(), times, exchange, fired_tx));

    #[cfg(not(feature = "local"))]
    loop {
        tokio::time::sleep(Duration::from_secs(600)).await;
        check_clock(&pubkey);
    }
    #[cfg(feature = "local")]
    std::future::pending::<()>().await;
}
