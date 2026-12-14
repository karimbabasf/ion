//! Mac-side proof of the fire path on Hyperliquid TESTNET (acceptance 2). Not part of the image.
//!
//! It runs the watcher's own code end to end: a stop sealed to a test watcher key with a test MXE
//! key, decrypted and armed by `state::Core`, a live activeAssetCtx mark dated by Hyperliquid's
//! clock (`marks::StreamClock`), the signed IOC body the core builds, and the same kept-alive HTTPS
//! client. The trade key comes from a fresh test seed through the production HKDF derivation;
//! wallet 2 approves it as an agent first. The open is a plain IOC signed with that trade key (the
//! enclave arms reduce-only stops only); the close is a hidden stop fired by the core.
//!
//!   security find-generic-password -s ion-hl-testnet-wallet-2 -a ion -w | \
//!     cargo run --example hl_order --features local
//!
//! The wallet key is read from stdin and never printed. Opens a long of about 12 USDC notional on
//! BTC and closes it with a reduce-only IOC.

use std::{io::Read, time::{Duration, Instant}};

use futures_util::{SinkExt, StreamExt};
use ion_watcher::{
    accounts::{build, parse_config, parse_secret, parse_stop, SECRET_STORED, STOP_LIVE},
    hl::{self, keccak, map, s, Val},
    keys::open_pair,
    marks::{self, clock_request, parse_order_response, Frame, StreamClock},
    net::{self, Http},
    rescue::{encrypt_u128s, RescueCipher},
    state::{Core, StopPlain},
};
use k256::ecdsa::SigningKey;
use rand_core::OsRng;
use serde_json::{json, Value};
use tokio_tungstenite::tungstenite::Message;
use x25519_dalek::{PublicKey, StaticSecret};

fn word(n: u64) -> Vec<u8> {
    let mut w = vec![0u8; 24];
    w.extend(n.to_be_bytes());
    w
}

/// EIP-712 digest of HyperliquidTransaction:ApproveAgent (user-signed, signatureChainId 0x66eee).
fn approve_agent_digest(agent: &[u8; 20], name: &str, nonce: u64) -> [u8; 32] {
    let mut dom = keccak(b"EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)").to_vec();
    dom.extend(keccak(b"HyperliquidSignTransaction"));
    dom.extend(keccak(b"1"));
    dom.extend(word(421_614));
    dom.extend([0u8; 32]);
    let mut st = keccak(b"HyperliquidTransaction:ApproveAgent(string hyperliquidChain,address agentAddress,string agentName,uint64 nonce)").to_vec();
    st.extend(keccak(b"Testnet"));
    st.extend([0u8; 12]);
    st.extend(agent);
    st.extend(keccak(name.as_bytes()));
    st.extend(word(nonce));
    let mut d = vec![0x19, 0x01];
    d.extend(keccak(&dom));
    d.extend(keccak(&st));
    keccak(&d)
}

/// A live mark and its date, read the way the enclave reads them: a clock answer, then the next
/// activeAssetCtx frame on the same connection.
async fn mark(coin: &str) -> (u64, u64) {
    let mut ws = net::ws(&net::HYPERLIQUID, "/ws").await.expect("ws");
    ws.send(Message::text(json!({"method": "subscribe", "subscription": {"type": "activeAssetCtx", "coin": coin}}).to_string())).await.unwrap();
    ws.send(Message::text(clock_request(1, coin))).await.unwrap();
    let mut clock = StreamClock::default();
    loop {
        if let Some(Ok(Message::Text(t))) = ws.next().await {
            let v: Value = serde_json::from_str(&t).unwrap();
            if let Frame::Mark(_, m, dated) = clock.on_frame(&v) {
                return (m, dated);
            }
        }
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    assert_eq!(ion_watcher::config::ACTIVE.name, "devnet", "hl_order trades on testnet only: build it without the staging or mainnet feature");
    // 1. The approveAgent signer must reproduce the SDK vector before it touches the network.
    let sdk = SigningKey::from_slice(&hex::decode("0123456789012345678901234567890123456789012345678901234567890123").unwrap()).unwrap();
    let vec_agent: [u8; 20] = hex::decode("5e9ee1089755c3435139848e47e6635505d5a13a").unwrap().try_into().unwrap();
    let sig = hl::sign_digest(&sdk, &approve_agent_digest(&vec_agent, "ion", 1_700_000_000_000));
    assert_eq!(hex::encode(sig.r), "f0bf88fc2f8739d37571ccbdcd7056d69d5c7215f8bf2981cc5f42745f919f9f");
    assert_eq!(sig.v, 28);
    println!("approveAgent signer matches the SDK vector");

    let mut raw = String::new();
    std::io::stdin().read_to_string(&mut raw).unwrap();
    let wallet = SigningKey::from_slice(&hex::decode(raw.trim().trim_start_matches("0x")).expect("hex key")).expect("secp256k1 key");
    raw.clear();
    let user = hl::address(&wallet);
    println!("wallet 2: {}", hl::address_hex(&user));

    // 2. A Core with a test MXE key, the seed flow run to Ready, and BTC in Config.
    let mxe = StaticSecret::random_from_rng(OsRng);
    let mut core = Core::new(StaticSecret::random_from_rng(OsRng), PublicKey::from(&mxe).to_bytes());
    let mut info = Http::new(&net::HYPERLIQUID);
    core.set_meta(marks::load_meta(&mut info).await.expect("meta"));
    let me = core.x25519_pub;
    core.on_config(parse_config(&build::config(me, 1, &[("BTC", 3)])).unwrap());
    core.on_sweep(Instant::now()); // stands in for a chain sweep: fires need fresh chain data
    core.on_secret(parse_secret(&build::secret(0, 0, 0, [[0; 32]; 2])).unwrap());
    let offer = core.offer().unwrap();
    let to_mxe = mxe.diffie_hellman(&PublicKey::from(offer.pubkey)).to_bytes();
    let seed = open_pair(&RescueCipher::from_shared_secret(&to_mxe), &offer.cts, u128::from_le_bytes(offer.nonce), 0).unwrap();
    let to_watcher = mxe.diffie_hellman(&PublicKey::from(me)).to_bytes();
    let sealed = encrypt_u128s(&to_watcher, &seed, 11);
    core.on_secret(parse_secret(&build::secret(SECRET_STORED, 1, 11, [sealed[0], sealed[1]])).unwrap());
    assert_eq!(core.secret_state(), "ready");
    let key_id: u64 = rand_core::RngCore::next_u64(&mut OsRng);
    let agent = core.trade_key_address(key_id).unwrap();
    println!("trade key for a random key_id: {}", hl::address_hex(&agent));

    // 3. Wallet 2 approves the trade key as an agent.
    let mut exchange = Http::new(&net::HYPERLIQUID);
    let nonce = ion_watcher::time::now_ms();
    let name = "ionwatch";
    let sig = hl::sign_digest(&wallet, &approve_agent_digest(&agent, name, nonce));
    let action = map(vec![
        ("type", s("approveAgent")),
        ("hyperliquidChain", s("Testnet")),
        ("signatureChainId", s("0x66eee")),
        ("agentAddress", Val::Str(hl::address_hex(&agent))),
        ("agentName", s(name)),
        ("nonce", Val::Int(nonce as i64)),
    ]);
    let (st, body) = exchange.post_json("/exchange", hl::exchange_body(&action, nonce, &sig), Duration::from_secs(10), 1 << 20).await.expect("approve");
    println!("approveAgent: http {st} {}", String::from_utf8_lossy(&body));

    // 4. Open a long with a plain IOC from the trade key, then close it with a hidden reduce-only
    //    stop (above 1) that the core arms and fires on a live dated mark.
    let (m, _) = mark("BTC").await;
    let size = (12 * 100_000_000u128 * 100_000_000 / m as u128) as u64 / 1000 * 1000 + 1000;
    println!("BTC mark {} ; size {}", hl::wire(m), hl::wire(size));
    let trade_key = core.seed().unwrap().trade_key(key_id);
    let open = hl::order_action(&hl::Order { asset: 3, is_buy: true, px_e8: hl::fire_limit(m, true, 500, 5), sz_e8: size, reduce_only: false });
    let nonce = ion_watcher::time::now_ms();
    let open_body = hl::exchange_body(&open, nonce, &hl::sign_l1(&trade_key, &open, nonce));
    let t0 = Instant::now();
    let (st, resp) = exchange.post_json("/exchange", open_body, Duration::from_secs(10), 1 << 20).await.expect("open");
    println!("order 1 (open): {} ms http {st} {}", t0.elapsed().as_millis(), String::from_utf8_lossy(&resp));
    tokio::time::sleep(Duration::from_secs(1)).await;
    let plain = StopPlain { key_id, coin: 0, is_buy: false, above: true, reduce_only: true, trigger: 1, size };
    let cts = encrypt_u128s(&to_watcher, &plain.pack(), 101);
    // created_at 0: the test stop predates every mark.
    let acct = parse_stop(&build::stop([2; 16], STOP_LIVE, 1, 101, 0, [cts[0], cts[1]])).unwrap();
    assert_eq!(core.on_stop([2; 32], Some(acct)), None);
    let (live, dated) = mark("BTC").await;
    let fires = core.on_mark("BTC", live, dated, ion_watcher::time::now_ms());
    assert_eq!(fires.len(), 1);
    let t0 = Instant::now();
    let body = fires.into_iter().next().unwrap().body.expect("order body");
    let (st, resp) = exchange.post_json("/exchange", body.clone(), Duration::from_secs(10), 1 << 20).await.expect("order");
    println!("order 2 (reduce-only close): {} ms http {st} {}", t0.elapsed().as_millis(), String::from_utf8_lossy(&resp));
    println!("  parsed: {:?}", parse_order_response(st, &resp));
    let posted: Value = serde_json::from_str(&body).unwrap();
    println!("  posted action: {}", posted["action"]);
}
