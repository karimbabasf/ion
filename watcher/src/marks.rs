//! Hyperliquid mark prices (activeAssetCtx over WSS) and firing over a kept-alive HTTPS
//! connection to POST /exchange.

use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio::sync::{mpsc, Mutex as AsyncMutex};
use tokio_tungstenite::tungstenite::Message;

use crate::hl;
use crate::log;
use crate::net::{self, Http, HttpError};
use crate::state::{Core, Fire};
use crate::time::now_ms;

/// When the last mark per coin arrived (heartbeat `mark_age_ms`).
pub type MarkTimes = Arc<Mutex<HashMap<String, Instant>>>;

/// The `fired` report for the relayer: ids and timings, never stop contents.
#[derive(Debug, Clone)]
pub struct FiredReport {
    pub id: [u8; 16],
    pub recv_ms: u64,
    pub sent_ms: u64,
    pub ack_ms: u64,
    pub recv_to_ack_us: u64,
    pub ok: bool,
    pub oid: Option<u64>,
    pub err_kind: Option<String>,
}

/// szDecimals per coin from /info meta (the venue is trusted for its own lot sizes).
pub async fn load_sz_decimals(http: &mut Http) -> Result<HashMap<String, u32>, String> {
    let v = http.read_json("/info", json!({"type": "meta"}).to_string(), 4 << 20).await?;
    let uni = v.get("universe").and_then(Value::as_array).ok_or("meta without universe")?;
    Ok(uni
        .iter()
        .filter_map(|a| Some((a.get("name")?.as_str()?.to_string(), a.get("szDecimals")?.as_u64()? as u32)))
        .collect())
}

/// Reads the venue's answer to one order: (ok, oid, err_kind).
pub fn parse_order_response(status: u16, body: &[u8]) -> (bool, Option<u64>, Option<String>) {
    if status != 200 {
        return (false, None, Some(format!("http_{status}")));
    }
    let Ok(v) = serde_json::from_slice::<Value>(body) else { return (false, None, Some("bad_json".into())) };
    if v.get("status").and_then(Value::as_str) != Some("ok") {
        return (false, None, Some("venue_rejected".into()));
    }
    let st = v.pointer("/response/data/statuses/0");
    let oid = |k: &str| st.and_then(|s| s.pointer(&format!("/{k}/oid"))).and_then(Value::as_u64);
    if let Some(o) = oid("filled").or_else(|| oid("resting")) {
        return (true, Some(o), None);
    }
    if st.and_then(|s| s.get("error")).is_some() {
        return (false, None, Some("order_rejected".into()));
    }
    (false, None, Some("unknown_status".into()))
}

/// Sends one fire and reports it. Exactly one attempt: a retry after an ambiguous failure could
/// fill twice.
pub async fn send_fire(exchange: &AsyncMutex<Http>, fire: Fire, recv_ms: u64, recv_at: Instant) -> FiredReport {
    let mut r = FiredReport { id: fire.id, recv_ms, sent_ms: 0, ack_ms: 0, recv_to_ack_us: 0, ok: false, oid: None, err_kind: None };
    let body = match fire.body {
        Ok(b) => b,
        Err(kind) => {
            r.err_kind = Some(kind.to_string());
            return r;
        }
    };
    let mut http = exchange.lock().await;
    r.sent_ms = now_ms();
    let res = http.post_json("/exchange", body, Duration::from_secs(5), 1 << 20).await;
    r.ack_ms = now_ms();
    r.recv_to_ack_us = recv_at.elapsed().as_micros() as u64;
    match res {
        Ok((status, b)) => {
            let (ok, oid, err) = parse_order_response(status, &b);
            r.ok = ok;
            r.oid = oid;
            r.err_kind = err;
        }
        Err(HttpError::Connect(_)) => r.err_kind = Some("connect_failed".into()),
        Err(HttpError::Ambiguous(_)) => r.err_kind = Some("ambiguous".into()),
        Err(HttpError::Timeout) => r.err_kind = Some("timeout".into()),
    }
    r
}

/// Keeps the /exchange connection warm so a fire never pays a TLS handshake.
pub async fn keep_warm(exchange: Arc<AsyncMutex<Http>>) {
    loop {
        {
            let mut h = exchange.lock().await;
            if let Err(e) = h.warm().await {
                log!("exchange: warm failed: {e:?}");
            }
        }
        tokio::time::sleep(Duration::from_secs(5)).await;
    }
}

fn mark_of(v: &Value) -> Option<(&str, u64)> {
    if v.get("channel")?.as_str()? != "activeAssetCtx" {
        return None;
    }
    let d = v.get("data")?;
    Some((d.get("coin")?.as_str()?, hl::parse_e8(d.pointer("/ctx/markPx")?.as_str()?)?))
}

async fn stream_once(
    core: &Arc<Mutex<Core>>,
    coins: &[String],
    times: &MarkTimes,
    exchange: &Arc<AsyncMutex<Http>>,
    fired: &mpsc::Sender<FiredReport>,
) -> Result<(), String> {
    let mut ws = net::ws(&net::HYPERLIQUID, "/ws").await.map_err(|e| e.to_string())?;
    for c in coins {
        let sub = json!({"method": "subscribe", "subscription": {"type": "activeAssetCtx", "coin": c}});
        ws.send(Message::text(sub.to_string())).await.map_err(|e| e.to_string())?;
    }
    log!("marks: subscribed {:?}", coins);
    let mut ping = tokio::time::interval(Duration::from_secs(30));
    let mut first = true;
    let mut last_rx = Instant::now();
    loop {
        let deadline = tokio::time::Instant::from_std(last_rx + net::WS_READ_DEADLINE);
        tokio::select! {
            msg = ws.next() => {
                let msg = msg.ok_or("closed")?.map_err(|e| e.to_string())?;
                let recv_at = Instant::now();
                last_rx = recv_at;
                let Message::Text(t) = msg else {
                    if let Message::Close(_) = msg { return Err("server closed".into()) }
                    continue;
                };
                let Ok(v) = serde_json::from_str::<Value>(&t) else { continue };
                let Some((coin, mark)) = mark_of(&v) else { continue };
                let recv_ms = now_ms();
                times.lock().unwrap().insert(coin.to_string(), recv_at);
                if first {
                    log!("marks: first activeAssetCtx mark for {coin}");
                    first = false;
                }
                let fires = core.lock().unwrap().on_mark(coin, mark, recv_ms);
                for f in fires {
                    let exchange = exchange.clone();
                    let fired = fired.clone();
                    tokio::spawn(async move {
                        let report = send_fire(&exchange, f, recv_ms, recv_at).await;
                        log!("fire: ok={} err={:?} recv_to_ack_us={}", report.ok, report.err_kind, report.recv_to_ack_us);
                        let _ = fired.send(report).await;
                    });
                }
            }
            _ = ping.tick() => ws.send(Message::text(r#"{"method":"ping"}"#)).await.map_err(|e| e.to_string())?,
            _ = tokio::time::sleep_until(deadline) => return Err("read deadline".into()),
        }
    }
}

/// Streams marks for the coins in Config; resubscribes when the coin list changes.
pub async fn run(core: Arc<Mutex<Core>>, times: MarkTimes, exchange: Arc<AsyncMutex<Http>>, fired: mpsc::Sender<FiredReport>) {
    let mut backoff = 1;
    loop {
        let coins = core.lock().unwrap().coins();
        if coins.is_empty() {
            tokio::time::sleep(Duration::from_secs(2)).await;
            continue;
        }
        let started = Instant::now();
        let watch = {
            let core = core.clone();
            let coins = coins.clone();
            async move {
                loop {
                    tokio::time::sleep(Duration::from_secs(5)).await;
                    if core.lock().unwrap().coins() != coins {
                        return;
                    }
                }
            }
        };
        tokio::select! {
            r = stream_once(&core, &coins, &times, &exchange, &fired) => if let Err(e) = r { log!("marks: stream dropped: {e}") },
            _ = watch => log!("marks: coin list changed"),
        }
        if started.elapsed() > Duration::from_secs(60) {
            backoff = 1;
        }
        tokio::time::sleep(Duration::from_secs(backoff)).await;
        backoff = (backoff * 2).min(30);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn order_responses() {
        let filled = br#"{"status":"ok","response":{"type":"order","data":{"statuses":[{"filled":{"totalSz":"0.0002","avgPx":"95000.0","oid":42}}]}}}"#;
        assert_eq!(parse_order_response(200, filled), (true, Some(42), None));
        let err = br#"{"status":"ok","response":{"type":"order","data":{"statuses":[{"error":"Order could not immediately match"}]}}}"#;
        assert_eq!(parse_order_response(200, err), (false, None, Some("order_rejected".into())));
        assert_eq!(parse_order_response(200, br#"{"status":"err","response":"User or API Wallet 0x1 does not exist."}"#).2.as_deref(), Some("venue_rejected"));
        assert_eq!(parse_order_response(502, b"").2.as_deref(), Some("http_502"));
    }

    #[test]
    fn marks_parse_from_active_asset_ctx() {
        let v: Value = serde_json::from_str(r#"{"channel":"activeAssetCtx","data":{"coin":"BTC","ctx":{"funding":"0.0000125","markPx":"91234.5","midPx":"91234.0"}}}"#).unwrap();
        assert_eq!(mark_of(&v), Some(("BTC", 9_123_450_000_000)));
        let v: Value = serde_json::from_str(r#"{"channel":"subscriptionResponse","data":{}}"#).unwrap();
        assert_eq!(mark_of(&v), None);
    }
}
