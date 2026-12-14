//! The control channel to the relayer: JSON lines over vsock (CID 3, port 7000), enclave as the
//! client. Exactly three requests come in (attest, trade_key, refresh); none of them carries a key,
//! a seed, a stop or an order, and nothing that goes out carries a trigger, size, coin or side.
//! Message reference: watcher/README.md.

use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
    time::Duration,
};

use base64::Engine;
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::mpsc;

use crate::keys::{open_trade_key_request, StoreSecretOffer};
use crate::log;
use crate::marks::FiredReport;
use crate::net;
use crate::nsm;
use crate::state::Core;
use crate::time::now_ms;

pub const HEARTBEAT_EVERY: Duration = Duration::from_secs(5);
/// Longest line accepted from the relayer; longer input drops the connection.
const MAX_LINE: usize = 16 * 1024;

fn offer_json(o: &StoreSecretOffer) -> Value {
    json!({"pubkey": hex::encode(o.pubkey), "nonce": hex::encode(o.nonce), "cts": [hex::encode(o.cts[0]), hex::encode(o.cts[1])]})
}

pub fn hello(core: &Core) -> Value {
    // `network` and `hl` name the profile baked into this image, so a relayer for another network
    // can refuse it on sight (the PCR pin refuses it anyway).
    let mut m = json!({"type": "hello", "x25519": hex::encode(core.x25519_pub), "secret_state": core.secret_state(),
        "network": crate::config::ACTIVE.name, "hl": crate::config::ACTIVE.hl.name()});
    if let Some(o) = core.offer() {
        m["store_secret"] = offer_json(o);
    }
    m
}

/// What an `attest` answer binds besides the key and the nonce: while a store_secret offer stands,
/// user_data = its binding, and the answer carries the offer itself. The hello that announced the
/// offer passed through the host; this copy is the only one to store, and only after the document
/// verifies.
pub fn attest_offer(core: &Core) -> Option<([u8; 32], Value)> {
    core.offer().map(|o| (o.binding(), offer_json(o)))
}

/// The hello to send now, if it differs from the last one sent (`last` starts as Null). A Secret
/// state change or a new offer (a reset_secret can take the state out of offered and back within
/// one heartbeat) both count, so the relayer always holds the current offer or knows there is none.
pub fn hello_update(core: &Core, last: &mut Value) -> Option<Value> {
    let h = hello(core);
    if h == *last {
        return None;
    }
    *last = h.clone();
    Some(h)
}

/// `mark_age_ms` is the age of each coin's last applied mark by Hyperliquid's clock, so a host
/// that delays the stream shows up here instead of hiding behind fresh local receive times.
/// `refused` names the Config coins whose asset id the image, the program and the venue do not
/// agree on (`Core::coin_asset`); stops on them never arm. Normally empty.
pub fn heartbeat(core: &Core, seq: u64, now: u64) -> Value {
    let ages: serde_json::Map<String, Value> = core.mark_ages(now).into_iter().map(|(c, age)| (c, json!(age))).collect();
    let ids: Vec<String> = core.armed_ids().iter().map(hex::encode).collect();
    json!({"type": "hb", "seq": seq, "ts": now, "x25519": hex::encode(core.x25519_pub),
        "stops": ids.len(), "ids": ids, "secret_state": core.secret_state(), "mark_age_ms": ages,
        "refused": core.refused_coins().into_iter().map(|(c, _)| c).collect::<Vec<_>>()})
}

pub fn fired(r: &FiredReport) -> Value {
    json!({"type": "fired", "id": hex::encode(r.id), "recv_ms": r.recv_ms, "sent_ms": r.sent_ms, "ack_ms": r.ack_ms,
        "recv_to_ack_us": r.recv_to_ack_us, "ok": r.ok, "oid": r.oid, "err_kind": r.err_kind})
}

fn hex_n<const N: usize>(v: &Value, k: &str) -> Option<[u8; N]> {
    hex::decode(v.get(k)?.as_str()?).ok()?.try_into().ok()
}

/// Handles one request line. Returns the response (always a `resp` echoing a short `rid`).
pub fn handle(core: &Arc<Mutex<Core>>, refresh: &mpsc::Sender<()>, line: &str) -> Value {
    let Ok(v) = serde_json::from_str::<Value>(line) else { return json!({"type": "resp", "rid": null, "err": "bad_json"}) };
    let rid = match v.get("rid") {
        Some(Value::String(s)) if s.len() <= 64 => Value::String(s.clone()),
        Some(Value::Number(n)) => Value::Number(n.clone()),
        _ => return json!({"type": "resp", "rid": null, "err": "bad_rid"}),
    };
    let resp = |body: Value| {
        let mut b = body;
        b["type"] = json!("resp");
        b["rid"] = rid.clone();
        b
    };
    let b64 = |d: Vec<u8>| base64::engine::general_purpose::STANDARD.encode(d);
    match v.get("type").and_then(Value::as_str) {
        Some("attest") => {
            let nonce = v.get("nonce").and_then(Value::as_str).and_then(|h| hex::decode(h).ok());
            let Some(nonce) = nonce.filter(|n| !n.is_empty() && n.len() <= 64) else { return resp(json!({"err": "bad_nonce"})) };
            let (pk, offer) = {
                let c = core.lock().unwrap();
                (c.x25519_pub, attest_offer(&c))
            };
            match nsm::attestation(&pk, &nonce, offer.as_ref().map(|(binding, _)| &binding[..])) {
                Ok(doc) => {
                    let mut r = json!({"doc": b64(doc)});
                    if let Some((_, o)) = offer {
                        r["store_secret"] = o;
                    }
                    resp(r)
                }
                Err(e) => resp(json!({"err": e})),
            }
        }
        Some("trade_key") => {
            let (Some(client_pub), Some(box_nonce)) = (hex_n::<32>(&v, "client_pub"), hex_n::<12>(&v, "box_nonce")) else {
                return resp(json!({"err": "bad_request"}));
            };
            let Some(sealed) = v.get("box").and_then(Value::as_str).and_then(|h| hex::decode(h).ok()).filter(|b| b.len() <= 256) else {
                return resp(json!({"err": "bad_request"}));
            };
            let (pk, opened, address) = {
                let c = core.lock().unwrap();
                let opened = open_trade_key_request(c.x25519_secret(), &client_pub, &box_nonce, &sealed);
                let address = opened.as_ref().ok().and_then(|(key_id, _, _)| c.trade_key_address(*key_id));
                (c.x25519_pub, opened, address)
            };
            let Ok((key_id, challenge, request_key)) = opened else { return resp(json!({"err": "bad_box"})) };
            let Some(address) = address else { return resp(json!({"err": "seed_not_ready"})) };
            match nsm::attestation(&pk, &challenge, Some(&request_key.user_data(key_id, &address))) {
                Ok(doc) => resp(json!({"address": crate::hl::address_hex(&address), "doc": b64(doc)})),
                Err(e) => resp(json!({"err": e})),
            }
        }
        Some("refresh") => {
            let _ = refresh.try_send(());
            resp(json!({"ok": true}))
        }
        _ => resp(json!({"err": "unknown_type"})),
    }
}

/// Writes queued fire reports in order. A report whose write fails stays queued for the next
/// session, so the relayer still learns of the fire and retires the stop.
async fn flush_fired<W: AsyncWrite + Unpin>(wr: &mut W, unsent: &mut VecDeque<FiredReport>) -> Result<(), String> {
    while let Some(r) = unsent.front() {
        let mut line = fired(r).to_string();
        line.push('\n');
        wr.write_all(line.as_bytes()).await.map_err(|e| e.to_string())?;
        unsent.pop_front();
    }
    Ok(())
}

async fn session(
    core: &Arc<Mutex<Core>>,
    refresh: &mpsc::Sender<()>,
    fired_rx: &mut mpsc::Receiver<FiredReport>,
    unsent: &mut VecDeque<FiredReport>,
    seq: &mut u64,
) -> Result<(), String> {
    let stream = net::dial_control().await.map_err(|e| e.to_string())?;
    let (mut rd, mut wr) = tokio::io::split(stream);
    let send = |v: Value| {
        let mut s = v.to_string();
        s.push('\n');
        s
    };
    let mut last_hello = Value::Null;
    let h = hello_update(&core.lock().unwrap(), &mut last_hello).expect("the first hello differs from Null");
    wr.write_all(send(h).as_bytes()).await.map_err(|e| e.to_string())?;
    log!("control: connected, hello sent");
    flush_fired(&mut wr, unsent).await?;
    let mut hb = tokio::time::interval(HEARTBEAT_EVERY);
    let mut buf = Vec::with_capacity(4096);
    let mut chunk = [0u8; 4096];
    loop {
        tokio::select! {
            _ = hb.tick() => {
                let update = hello_update(&core.lock().unwrap(), &mut last_hello);
                if let Some(h) = update {
                    wr.write_all(send(h).as_bytes()).await.map_err(|e| e.to_string())?;
                }
                // No heartbeat on chain data or marks the watcher cannot vouch for (it also holds
                // fires then): to the relayer it looks down, and the backstop takes over.
                let beat = {
                    let c = core.lock().unwrap();
                    let now = now_ms();
                    (c.chain_fresh() && c.marks_fresh(now)).then(|| {
                        *seq += 1;
                        heartbeat(&c, *seq, now)
                    })
                };
                if let Some(m) = beat {
                    wr.write_all(send(m).as_bytes()).await.map_err(|e| e.to_string())?;
                }
            }
            Some(r) = fired_rx.recv() => {
                unsent.push_back(r);
                flush_fired(&mut wr, unsent).await?;
            }
            n = rd.read(&mut chunk) => {
                let n = n.map_err(|e| e.to_string())?;
                if n == 0 { return Err("relayer closed".into()) }
                buf.extend_from_slice(&chunk[..n]);
                while let Some(pos) = buf.iter().position(|&b| b == b'\n') {
                    let line: Vec<u8> = buf.drain(..=pos).collect();
                    let text = String::from_utf8_lossy(&line[..line.len() - 1]).to_string();
                    if text.trim().is_empty() { continue }
                    let r = handle(core, refresh, &text);
                    wr.write_all(send(r).as_bytes()).await.map_err(|e| e.to_string())?;
                }
                if buf.len() > MAX_LINE { return Err("line too long".into()) }
            }
        }
    }
}

/// Keeps the control connection up. Fire reports queue while it is down.
pub async fn run(core: Arc<Mutex<Core>>, refresh: mpsc::Sender<()>, mut fired_rx: mpsc::Receiver<FiredReport>) {
    let mut seq = 0u64;
    let mut unsent = VecDeque::new();
    loop {
        if let Err(e) = session(&core, &refresh, &mut fired_rx, &mut unsent, &mut seq).await {
            log!("control: {e}");
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::accounts::{build, parse_config, parse_secret};
    use x25519_dalek::{PublicKey, StaticSecret};

    fn core() -> Arc<Mutex<Core>> {
        let mxe = StaticSecret::from([0x42; 32]);
        let mut c = Core::new(StaticSecret::from([0x11; 32]), PublicKey::from(&mxe).to_bytes());
        let me = c.x25519_pub;
        c.on_config(parse_config(&build::config(me, 1, &[("BTC", 3)])).unwrap());
        c.on_secret(parse_secret(&build::secret(0, 0, 0, [[0; 32]; 2])).unwrap());
        Arc::new(Mutex::new(c))
    }

    #[test]
    fn hello_offers_the_seed_only_when_secret_is_empty() {
        let c = core();
        let h = hello(&c.lock().unwrap());
        assert_eq!(h["secret_state"], "offered");
        assert_eq!(h["network"], crate::config::ACTIVE.name);
        assert_eq!(h["hl"], crate::config::ACTIVE.hl.name());
        assert_eq!(h["store_secret"]["cts"].as_array().unwrap().len(), 2);
        assert_eq!(h["store_secret"]["nonce"].as_str().unwrap().len(), 32);
    }

    /// I5: while the seed is offered, `attest` binds the exact offer bytes the relayer will store
    /// (SHA-256 over the hex fields it receives) and hands them over with the document; with the
    /// Secret stored there is no offer and no user_data.
    #[test]
    fn attest_binds_the_offer_it_returns() {
        let c = core();
        let (binding, offer) = attest_offer(&c.lock().unwrap()).expect("offered");
        let field = |k: &str| hex::decode(offer[k].as_str().unwrap()).unwrap();
        let mut bytes = b"ion-store-secret-v1".to_vec();
        bytes.extend(field("pubkey"));
        bytes.extend(field("nonce"));
        for ct in offer["cts"].as_array().unwrap() {
            bytes.extend(hex::decode(ct.as_str().unwrap()).unwrap());
        }
        assert_eq!(bytes.len(), 19 + 32 + 16 + 64);
        use sha2::Digest;
        assert_eq!(binding.as_slice(), sha2::Sha256::digest(&bytes).as_slice());
        assert_eq!(offer, hello(&c.lock().unwrap())["store_secret"], "the same offer the hello announced");
        let mut stored = c.lock().unwrap();
        let me = stored.x25519_pub;
        stored.on_config(parse_config(&build::config(me, 1, &[("BTC", 3)])).unwrap());
        stored.on_secret(parse_secret(&build::secret(crate::accounts::SECRET_STORED, 0, 0, [[0; 32]; 2])).unwrap());
        assert!(attest_offer(&stored).is_none());
    }

    #[test]
    fn heartbeat_carries_ids_counts_and_ages_only() {
        let c = core();
        let hb = heartbeat(&c.lock().unwrap(), 7, 1_700_000_000_000);
        let keys: Vec<&str> = hb.as_object().unwrap().keys().map(|k| k.as_str()).collect();
        assert_eq!(keys.len(), 9, "{keys:?}");
        assert_eq!(hb["refused"], json!(["BTC"]), "no venue meta loaded in this test, so BTC is unverified");
        assert_eq!(hb["mark_age_ms"]["BTC"], Value::Null);
        assert_eq!(hb["stops"], 0);
        assert_eq!(hb["ids"], json!([]));
    }

    struct Broken;

    impl AsyncWrite for Broken {
        fn poll_write(self: std::pin::Pin<&mut Self>, _: &mut std::task::Context<'_>, _: &[u8]) -> std::task::Poll<std::io::Result<usize>> {
            std::task::Poll::Ready(Err(std::io::ErrorKind::BrokenPipe.into()))
        }
        fn poll_flush(self: std::pin::Pin<&mut Self>, _: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
            std::task::Poll::Ready(Ok(()))
        }
        fn poll_shutdown(self: std::pin::Pin<&mut Self>, _: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
            std::task::Poll::Ready(Ok(()))
        }
    }

    #[tokio::test]
    async fn fire_reports_survive_a_failed_write() {
        let report = |b: u8| FiredReport { id: [b; 16], recv_ms: 1, sent_ms: 2, ack_ms: 3, recv_to_ack_us: 4, ok: true, oid: Some(5), err_kind: None };
        let mut unsent = VecDeque::from([report(1), report(2)]);
        assert!(flush_fired(&mut Broken, &mut unsent).await.is_err());
        assert_eq!(unsent.len(), 2, "kept for the next session");
        let mut out = Vec::new();
        flush_fired(&mut out, &mut unsent).await.unwrap();
        assert!(unsent.is_empty());
        let lines: Vec<Value> = String::from_utf8(out).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect();
        assert_eq!(lines.iter().map(|v| v["id"].as_str().unwrap().to_string()).collect::<Vec<_>>(), vec![hex::encode([1u8; 16]), hex::encode([2u8; 16])]);
    }

    /// A watcher that booted with the Secret stored, then saw reset_secret empty it: it offers a
    /// seed, and the next hello carries the store_secret offer.
    #[test]
    fn reset_secret_after_boot_brings_a_new_hello_with_an_offer() {
        let mxe = StaticSecret::from([0x42; 32]);
        let mut c = Core::new(StaticSecret::from([0x11; 32]), PublicKey::from(&mxe).to_bytes());
        let me = c.x25519_pub;
        c.on_config(parse_config(&build::config(me, 2, &[("BTC", 3)])).unwrap());
        c.on_secret(parse_secret(&build::secret(crate::accounts::SECRET_STORED, 1, 9, [[1; 32]; 2])).unwrap());
        let mut last = Value::Null;
        let h = hello_update(&c, &mut last).unwrap();
        assert_eq!(h["secret_state"], "awaiting_seal");
        assert!(h.get("store_secret").is_none());
        assert!(hello_update(&c, &mut last).is_none(), "unchanged: no hello");
        c.on_secret(parse_secret(&build::secret(0, 0, 0, [[0; 32]; 2])).unwrap());
        let h = hello_update(&c, &mut last).unwrap();
        assert_eq!(h["secret_state"], "offered");
        assert_eq!(h["store_secret"]["cts"].as_array().unwrap().len(), 2);
        assert_eq!(&h["store_secret"]["nonce"].as_str().unwrap()[16..], "0000000000000000", "client nonce below 2^64");
        assert!(hello_update(&c, &mut last).is_none());
    }

    #[test]
    fn requests_are_validated_and_nothing_else_is_accepted() {
        let c = core();
        let (tx, mut rx) = mpsc::channel(1);
        assert_eq!(handle(&c, &tx, r#"{"type":"refresh","rid":"a"}"#)["ok"], true);
        assert!(rx.try_recv().is_ok());
        assert_eq!(handle(&c, &tx, r#"{"type":"attest","rid":"b","nonce":""}"#)["err"], "bad_nonce");
        assert_eq!(handle(&c, &tx, r#"{"type":"add_stop","rid":"c"}"#)["err"], "unknown_type");
        assert_eq!(handle(&c, &tx, r#"{"type":"refresh"}"#)["err"], "bad_rid");
        assert_eq!(handle(&c, &tx, "not json")["err"], "bad_json");
        // A well-formed box before the seed is ready.
        let client = StaticSecret::from([6u8; 32]);
        let wpub = c.lock().unwrap().x25519_pub;
        let (sealed, _) = crate::keys::seal_trade_key_request(&client, &wpub, &[1; 12], 5, &[2; 16]);
        let req = json!({"type": "trade_key", "rid": 9, "client_pub": hex::encode(PublicKey::from(&client).to_bytes()), "box_nonce": hex::encode([1u8; 12]), "box": hex::encode(&sealed)});
        let r = handle(&c, &tx, &req.to_string());
        assert_eq!(r["err"], "seed_not_ready");
        assert_eq!(r["rid"], 9);
        let mut bad = sealed.clone();
        bad[0] ^= 1;
        let req = json!({"type": "trade_key", "rid": 9, "client_pub": hex::encode(PublicKey::from(&client).to_bytes()), "box_nonce": hex::encode([1u8; 12]), "box": hex::encode(&bad)});
        assert_eq!(handle(&c, &tx, &req.to_string())["err"], "bad_box");
    }
}
