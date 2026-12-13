//! Hyperliquid mark prices (activeAssetCtx over WSS), dated by Hyperliquid's own clock, and
//! firing over a kept-alive HTTPS connection to POST /exchange.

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

/// How often the mark stream asks Hyperliquid for its time (see `StreamClock`).
pub const CLOCK_EVERY: Duration = Duration::from_millis(500);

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

/// The clock request: a small l2Book info request over the mark WebSocket. Its answer carries
/// Hyperliquid's `time` (ms); the book itself is ignored.
pub fn clock_request(id: u64, coin: &str) -> String {
    json!({"method": "post", "id": id, "request": {"type": "info", "payload": {"type": "l2Book", "coin": coin, "nSigFigs": 2}}}).to_string()
}

fn clock_of(v: &Value) -> Option<u64> {
    if v.get("channel")?.as_str()? != "post" {
        return None;
    }
    v.pointer("/data/response/payload/data/time")?.as_u64()
}

/// Dates the marks of one WebSocket connection. activeAssetCtx carries no time, so the stream asks
/// for Hyperliquid's time every CLOCK_EVERY over the same connection. TLS keeps the order of
/// frames, so a mark that arrives after an answer stamped t was sent by the server after t,
/// however long the host held the bytes: t is a lower bound on the mark's send time, and its age
/// bounds the delay. Marks before the first answer of a connection are undated and never fire.
#[derive(Default)]
pub struct StreamClock {
    server_ms: Option<u64>,
}

/// One frame of the mark stream, read.
#[derive(Debug, PartialEq)]
pub enum Frame<'a> {
    /// Hyperliquid's time from a clock answer.
    Clock(u64),
    /// coin, mark (1e8), date (ms, Hyperliquid's clock).
    Mark(&'a str, u64, u64),
    Other,
}

impl StreamClock {
    pub fn on_frame<'a>(&mut self, v: &'a Value) -> Frame<'a> {
        if let Some(t) = clock_of(v) {
            self.server_ms = Some(self.server_ms.map_or(t, |c| c.max(t)));
            return Frame::Clock(t);
        }
        match (mark_of(v), self.server_ms) {
            (Some((coin, mark)), Some(t)) => Frame::Mark(coin, mark, t),
            _ => Frame::Other,
        }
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
    exchange: &Arc<AsyncMutex<Http>>,
    fired: &mpsc::Sender<FiredReport>,
) -> Result<(), String> {
    let mut ws = net::ws(&net::HYPERLIQUID, "/ws").await.map_err(|e| e.to_string())?;
    for c in coins {
        let sub = json!({"method": "subscribe", "subscription": {"type": "activeAssetCtx", "coin": c}});
        ws.send(Message::text(sub.to_string())).await.map_err(|e| e.to_string())?;
    }
    log!("marks: subscribed {:?}", coins);
    // The clock requests also keep the connection busy, so no separate ping.
    let mut tick = tokio::time::interval(CLOCK_EVERY);
    let mut clock = StreamClock::default();
    let mut req = 0u64;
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
                let (coin, mark, dated) = match clock.on_frame(&v) {
                    Frame::Mark(coin, mark, dated) => (coin, mark, dated),
                    Frame::Clock(t) => {
                        core.lock().unwrap().on_clock(t);
                        continue;
                    }
                    Frame::Other => continue,
                };
                let recv_ms = now_ms();
                if first {
                    log!("marks: first dated mark for {coin}, {} ms behind Hyperliquid's clock", recv_ms as i64 - dated as i64);
                    first = false;
                }
                let fires = core.lock().unwrap().on_mark(coin, mark, dated, recv_ms);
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
            _ = tick.tick() => {
                req += 1;
                ws.send(Message::text(clock_request(req, &coins[0]))).await.map_err(|e| e.to_string())?;
            }
            _ = tokio::time::sleep_until(deadline) => return Err("read deadline".into()),
        }
    }
}

/// Streams marks for the coins in Config; resubscribes when the coin list changes.
pub async fn run(core: Arc<Mutex<Core>>, exchange: Arc<AsyncMutex<Http>>, fired: mpsc::Sender<FiredReport>) {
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
            r = stream_once(&core, &coins, &exchange, &fired) => if let Err(e) = r { log!("marks: stream dropped: {e}") },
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

    /// I4: marks are dated by the newest clock answer before them on the connection; none before
    /// the first answer; an older answer never moves the clock back.
    #[test]
    fn marks_are_dated_by_the_last_clock_answer_on_the_stream() {
        let frame = |s: &str| serde_json::from_str::<Value>(s).unwrap();
        let mark = frame(r#"{"channel":"activeAssetCtx","data":{"coin":"BTC","ctx":{"markPx":"91234.5"}}}"#);
        let answer = |t: u64| frame(&format!(r#"{{"channel":"post","data":{{"id":1,"response":{{"type":"info","payload":{{"type":"l2Book","data":{{"coin":"BTC","time":{t},"levels":[[],[]]}}}}}}}}}}"#));
        let mut c = StreamClock::default();
        assert_eq!(c.on_frame(&mark), Frame::Other, "undated before the first answer");
        assert_eq!(c.on_frame(&answer(1_000)), Frame::Clock(1_000));
        assert_eq!(c.on_frame(&mark), Frame::Mark("BTC", 9_123_450_000_000, 1_000));
        assert_eq!(c.on_frame(&answer(900)), Frame::Clock(900));
        assert_eq!(c.on_frame(&mark), Frame::Mark("BTC", 9_123_450_000_000, 1_000), "never back");
        assert_eq!(c.on_frame(&answer(2_500)), Frame::Clock(2_500));
        assert_eq!(c.on_frame(&mark), Frame::Mark("BTC", 9_123_450_000_000, 2_500));
        let req: Value = serde_json::from_str(&clock_request(7, "BTC")).unwrap();
        assert_eq!(req["request"]["payload"]["type"], "l2Book");
    }
}
