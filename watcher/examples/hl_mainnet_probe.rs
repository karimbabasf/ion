//! Mac-side proof of the fire path on Hyperliquid MAINNET with no funds (G7). Not part of the image.
//!
//!   cargo run --example hl_mainnet_probe --features local,staging [-- --watch 120]
//!
//! Runs the watcher's own code for the profile it is built with (staging or mainnet): the venue's
//! live meta against the profile's coin pins, a stop sealed with a test MXE key and armed by
//! `state::Core`, a live activeAssetCtx mark dated by Hyperliquid's clock, the signed reduce-only
//! IOC the core builds, and the same HTTPS client. The trade key comes from a fresh random seed, so
//! it is nobody's agent and holds nothing: the venue must refuse the order, and its refusal names
//! the signer it recovered. That address equal to our trade key proves the mainnet signature
//! (source "a"). The same action signed with testnet's source "b" is posted as a control: the venue
//! then names an unrelated address.
//!
//! `--watch <s>` then arms one stop per coin far from any market (a sell below 1e-8, a buy above
//! 4.6e10, alternating) and runs the real mark loop for that long, printing a heartbeat every 5 s while the
//! stream clock is fresh. It must end with zero fires. Chain reads are stood in for (no program
//! here), so the heartbeat's chain view is refreshed by the probe itself.

use std::{sync::{Arc, Mutex}, time::{Duration, Instant}};

use futures_util::{SinkExt, StreamExt};
use ion_watcher::{
    accounts::{build, parse_config, parse_secret, parse_stop, SECRET_STORED, STOP_LIVE},
    config::ACTIVE,
    control, hl,
    keys::open_pair,
    marks::{self, clock_request, Frame, StreamClock},
    net::{self, Http},
    network::Hl,
    rescue::{encrypt_u128s, RescueCipher},
    state::{Core, StopPlain},
    time::now_ms,
};
use rand_core::OsRng;
use serde_json::{json, Value};
use tokio::sync::{mpsc, Mutex as AsyncMutex};
use tokio_tungstenite::tungstenite::Message;
use x25519_dalek::{PublicKey, StaticSecret};

/// A live mark for `coin` and its date, read the way the enclave reads them.
async fn dated_mark(coin: &str) -> (u64, u64) {
    let mut ws = net::ws(&net::HYPERLIQUID, "/ws").await.expect("ws");
    ws.send(Message::text(json!({"method": "subscribe", "subscription": {"type": "activeAssetCtx", "coin": coin}}).to_string())).await.unwrap();
    ws.send(Message::text(clock_request(1, coin))).await.unwrap();
    let mut clock = StreamClock::default();
    loop {
        if let Some(Ok(Message::Text(t))) = ws.next().await {
            if let Frame::Mark(_, m, dated) = clock.on_frame(&serde_json::from_str::<Value>(&t).unwrap()) {
                return (m, dated);
            }
        }
    }
}

/// The address in "User or API Wallet 0x... does not exist."
fn named_signer(body: &[u8]) -> Option<String> {
    let v: Value = serde_json::from_slice(body).ok()?;
    let text = v.get("response")?.as_str()?;
    let at = text.find("0x")?;
    Some(text[at..at + 42].to_lowercase())
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    assert_eq!(ACTIVE.hl, Hl::Mainnet, "build with --features local,staging or local,mainnet");
    let watch_s: u64 = std::env::args().skip_while(|a| a != "--watch").nth(1).map(|s| s.parse().expect("--watch seconds")).unwrap_or(0);
    println!("profile {} (hyperliquid {}, host {}, source {:?})", ACTIVE.name, ACTIVE.hl.name(), net::HYPERLIQUID.host, hl::SOURCE);

    // 1. The venue's live meta must agree with the coins this image pins.
    let mut info = Http::new(&net::HYPERLIQUID);
    let meta = marks::load_meta(&mut info).await.expect("meta");
    let mxe = StaticSecret::random_from_rng(OsRng);
    let mut core = Core::new(StaticSecret::random_from_rng(OsRng), PublicKey::from(&mxe).to_bytes());
    core.set_meta(meta);
    let me = core.x25519_pub;
    let coins: Vec<(&str, u32)> = ACTIVE.coins.iter().map(|c| (c.name, c.hl_asset)).collect();
    core.on_config(parse_config(&build::config(me, 1, &coins)).unwrap());
    core.on_sweep(Instant::now());
    for c in ACTIVE.coins {
        println!("coin {} -> pinned asset {}, venue {:?}", c.name, c.hl_asset, core.coin_asset(c.index as usize));
    }
    assert!(core.refused_coins().is_empty(), "the venue disagrees with the pins: {:?}", core.refused_coins());

    // 2. Seed flow to Ready with the test MXE, then a trade key for a random key_id.
    core.on_secret(parse_secret(&build::secret(0, 0, 0, [[0; 32]; 2])).unwrap());
    let offer = core.offer().unwrap();
    let to_mxe = mxe.diffie_hellman(&PublicKey::from(offer.pubkey)).to_bytes();
    let seed = open_pair(&RescueCipher::from_shared_secret(&to_mxe), &offer.cts, u128::from_le_bytes(offer.nonce), 0).unwrap();
    let to_watcher = mxe.diffie_hellman(&PublicKey::from(me)).to_bytes();
    let sealed = encrypt_u128s(&to_watcher, &seed, 11);
    core.on_secret(parse_secret(&build::secret(SECRET_STORED, 1, 11, [sealed[0], sealed[1]])).unwrap());
    assert_eq!(core.secret_state(), "ready");
    let key_id: u64 = rand_core::RngCore::next_u64(&mut OsRng);
    let agent = hl::address_hex(&core.trade_key_address(key_id).unwrap());
    println!("trade key (fresh seed, random key_id; no account, no funds): {agent}");

    // 3. A reduce-only BTC stop that crosses on any mark, fired by the core on a live dated mark.
    let btc = ACTIVE.coins.iter().find(|c| c.name == "BTC").expect("BTC pinned");
    let plain = StopPlain { key_id, coin: btc.index, is_buy: false, above: true, reduce_only: true, trigger: 1, size: 1_000_000 };
    let cts = encrypt_u128s(&to_watcher, &plain.pack(), 101);
    assert_eq!(core.on_stop([2; 32], Some(parse_stop(&build::stop([2; 16], STOP_LIVE, 1, 101, 0, [cts[0], cts[1]])).unwrap())), None);
    let (mark, dated) = dated_mark("BTC").await;
    println!("BTC mark {} dated {} ms behind Hyperliquid's clock", hl::wire(mark), now_ms() as i64 - dated as i64);
    let fires = core.on_mark("BTC", mark, dated, now_ms());
    assert_eq!(fires.len(), 1, "the stop must fire on a fresh crossing mark");
    let body = fires.into_iter().next().unwrap().body.expect("signed order");
    let posted: Value = serde_json::from_str(&body).unwrap();
    println!("posted action: {}", posted["action"]);
    assert_eq!(posted["action"]["orders"][0]["a"], json!(btc.hl_asset));
    assert_eq!(posted["action"]["orders"][0]["r"], json!(true));
    let mut exchange = Http::new(&net::HYPERLIQUID);
    let t0 = Instant::now();
    let (st, resp) = exchange.post_json("/exchange", body, Duration::from_secs(10), 1 << 20).await.expect("post");
    println!("mainnet answer ({} ms, http {st}): {}", t0.elapsed().as_millis(), String::from_utf8_lossy(&resp));
    let named = named_signer(&resp).expect("the venue names a signer");
    assert_eq!(named, agent, "the venue recovered another signer: the mainnet signature is wrong");
    println!("PROOF: the venue recovered our trade key {named} from the source-a signature");

    // 4. Control: the same action and nonce signed with testnet's source recovers to another address.
    let action = hl::order_action(&hl::Order { asset: btc.hl_asset, is_buy: false, px_e8: hl::parse_e8(posted["action"]["orders"][0]["p"].as_str().unwrap()).unwrap(), sz_e8: hl::parse_e8(posted["action"]["orders"][0]["s"].as_str().unwrap()).unwrap(), reduce_only: true });
    let key = core.seed().unwrap().trade_key(key_id);
    let nonce = now_ms();
    let wrong = hl::sign_digest(&key, &hl::l1_digest(&action, nonce, "b", None));
    let (_, resp) = exchange.post_json("/exchange", hl::exchange_body(&action, nonce, &wrong), Duration::from_secs(10), 1 << 20).await.expect("post");
    let other = named_signer(&resp).expect("the venue names a signer");
    println!("control, source b on mainnet: {}", String::from_utf8_lossy(&resp));
    assert_ne!(other, agent);

    if watch_s == 0 {
        return;
    }

    // 5. Far-from-market stops on every coin, the real mark loop, a heartbeat every 5 s.
    let core = Arc::new(Mutex::new(core));
    {
        let mut c = core.lock().unwrap();
        for (i, pin) in ACTIVE.coins.iter().enumerate() {
            let (above, trigger) = if i % 2 == 0 { (false, 1) } else { (true, u64::MAX / 2) };
            let p = StopPlain { key_id, coin: pin.index, is_buy: above, above, reduce_only: true, trigger, size: 1_000_000 };
            let cts = encrypt_u128s(&to_watcher, &p.pack(), 200 + i as u128);
            let id = [0x50 + i as u8; 16];
            assert_eq!(c.on_stop([0x50 + i as u8; 32], Some(parse_stop(&build::stop(id, STOP_LIVE, 1, 200 + i as u128, 0, [cts[0], cts[1]])).unwrap())), None);
        }
        println!("armed {} far-from-market stops: {:?}", c.armed(), c.armed_ids().iter().map(hex::encode).collect::<Vec<_>>());
    }
    let (fired_tx, mut fired_rx) = mpsc::channel(16);
    let exchange = Arc::new(AsyncMutex::new(Http::new(&net::HYPERLIQUID)));
    tokio::spawn(marks::run(core.clone(), exchange, fired_tx));
    let end = Instant::now() + Duration::from_secs(watch_s);
    let mut seq = 0u64;
    let (mut sent, mut held, mut worst) = (0u32, 0u32, 0u64);
    while Instant::now() < end {
        tokio::time::sleep(Duration::from_secs(5)).await;
        let now = now_ms();
        let mut c = core.lock().unwrap();
        c.on_sweep(Instant::now()); // stands in for the chain sweep
        if c.chain_fresh() && c.marks_fresh(now) {
            seq += 1;
            sent += 1;
            let hb = control::heartbeat(&c, seq, now);
            for age in hb["mark_age_ms"].as_object().unwrap().values().filter_map(Value::as_u64) {
                worst = worst.max(age);
            }
            println!("hb {}", hb);
        } else {
            held += 1;
            println!("hb held: stream clock stale");
        }
    }
    let fired = fired_rx.try_recv().is_ok();
    println!("watch {watch_s} s: {sent} heartbeats sent, {held} held, worst mark age {worst} ms, fires {}", if fired { "SOME" } else { "0" });
    assert!(!fired, "a far-from-market stop fired");
}
