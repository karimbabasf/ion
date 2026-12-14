//! Solana reads (the profile's cluster), done by the enclave itself over TLS (never through the relayer, whose
//! data would be malleable): getProgramAccounts sweeps plus a programSubscribe stream.

use std::{
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use base64::Engine;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::Message;

use crate::accounts::{discriminator, parse_config, parse_secret, parse_stop, StopAccount};
use crate::config::PROGRAM_ID;
use crate::log;
use crate::net::{self, Http};
use crate::state::Core;

pub const SWEEP_EVERY: Duration = Duration::from_secs(30);
const MAX_RPC_BYTES: usize = 16 << 20;

fn pubkey_bytes(s: &str) -> Option<[u8; 32]> {
    bs58::decode(s).into_vec().ok()?.try_into().ok()
}

fn account_data(v: &Value) -> Option<Vec<u8>> {
    let d = v.get("data")?.as_array()?;
    if d.get(1)?.as_str()? != "base64" {
        return None;
    }
    base64::engine::general_purpose::STANDARD.decode(d.first()?.as_str()?).ok()
}

/// getProgramAccounts for one account type, by Anchor discriminator.
async fn accounts_of(http: &mut Http, name: &str) -> Result<Vec<([u8; 32], Vec<u8>)>, String> {
    let body = json!({
        "jsonrpc": "2.0", "id": 1, "method": "getProgramAccounts",
        "params": [PROGRAM_ID, {
            "encoding": "base64", "commitment": "confirmed",
            "filters": [{"memcmp": {"offset": 0, "bytes": bs58::encode(discriminator(name)).into_string()}}]
        }]
    });
    let v = http.read_json("/", body.to_string(), MAX_RPC_BYTES).await?;
    let list = v.get("result").and_then(Value::as_array).ok_or_else(|| format!("rpc error: {}", v.get("error").unwrap_or(&Value::Null)))?;
    Ok(list
        .iter()
        .filter_map(|a| Some((pubkey_bytes(a.get("pubkey")?.as_str()?)?, account_data(a.get("account")?)?)))
        .collect())
}

/// The cluster's genesis hash (getGenesisHash). Checked against the profile before any account
/// is read: the same program id can exist on devnet and mainnet.
pub async fn genesis_hash(http: &mut Http) -> Result<String, String> {
    let body = json!({"jsonrpc": "2.0", "id": 1, "method": "getGenesisHash"});
    let v = http.read_json("/", body.to_string(), 4096).await?;
    v.get("result").and_then(Value::as_str).map(str::to_string).ok_or_else(|| format!("rpc error: {}", v.get("error").unwrap_or(&Value::Null)))
}

/// Stats from the last sweep, for logs and the boot evidence line.
#[derive(Default, Clone, Debug)]
pub struct SweepStats {
    pub config: bool,
    pub secret: bool,
    pub stops: usize,
    pub armed: usize,
    pub ms: u128,
}

/// One full read of Config, Secret and every Stop, applied to the core.
pub async fn sweep(http: &mut Http, core: &Arc<Mutex<Core>>) -> Result<SweepStats, String> {
    let t0 = Instant::now();
    let configs = accounts_of(http, "Config").await?;
    let secrets = accounts_of(http, "Secret").await?;
    let stops = accounts_of(http, "Stop").await?;
    let parsed: Vec<([u8; 32], StopAccount)> = stops.iter().filter_map(|(a, d)| Some((*a, parse_stop(d)?))).collect();
    let mut c = core.lock().unwrap();
    let mut st = SweepStats { stops: parsed.len(), ..Default::default() };
    if let Some(cfg) = configs.first().and_then(|(_, d)| parse_config(d)) {
        c.on_config(cfg);
        st.config = true;
    }
    if let Some(sec) = secrets.first().and_then(|(_, d)| parse_secret(d)) {
        c.on_secret(sec);
        st.secret = true;
    }
    if st.config {
        c.on_snapshot(parsed);
        if st.secret {
            c.on_sweep(t0);
        }
    }
    st.armed = c.armed();
    st.ms = t0.elapsed().as_millis();
    Ok(st)
}

/// Applies one programSubscribe notification.
fn apply(core: &Arc<Mutex<Core>>, v: &Value) {
    let Some(value) = v.pointer("/params/result/value") else { return };
    let Some(addr) = value.get("pubkey").and_then(Value::as_str).and_then(pubkey_bytes) else { return };
    let Some(acct) = value.get("account") else { return };
    let lamports = acct.get("lamports").and_then(Value::as_u64).unwrap_or(0);
    let data = account_data(acct).unwrap_or_default();
    let mut c = core.lock().unwrap();
    if lamports == 0 || data.len() < 8 {
        c.on_stop(addr, None);
        return;
    }
    let disc: [u8; 8] = data[..8].try_into().unwrap();
    if disc == discriminator("Stop") {
        if let Some(s) = parse_stop(&data) {
            if let Some(why) = c.on_stop(addr, Some(s)) {
                log!("chain: stop update not armed ({why}); armed={}", c.armed());
            } else {
                log!("chain: stop update; armed={}", c.armed());
            }
        }
    } else if disc == discriminator("Config") {
        if let Some(cfg) = parse_config(&data) {
            c.on_config(cfg);
            log!("chain: config update; my_epoch={:?} secret={}", c.my_epoch(), c.secret_state());
        }
    } else if disc == discriminator("Secret") {
        if let Some(sec) = parse_secret(&data) {
            c.on_secret(sec);
            log!("chain: secret update; secret={}", c.secret_state());
        }
    }
}

async fn subscribe_once(core: &Arc<Mutex<Core>>) -> Result<(), String> {
    let mut ws = net::ws(&net::SOLANA, "/").await.map_err(|e| e.to_string())?;
    let sub = json!({"jsonrpc": "2.0", "id": 1, "method": "programSubscribe",
        "params": [PROGRAM_ID, {"encoding": "base64", "commitment": "confirmed"}]});
    ws.send(Message::text(sub.to_string())).await.map_err(|e| e.to_string())?;
    let mut ping = tokio::time::interval(Duration::from_secs(20));
    let mut last_rx = Instant::now();
    loop {
        let deadline = tokio::time::Instant::from_std(last_rx + net::WS_READ_DEADLINE);
        tokio::select! {
            msg = ws.next() => {
                let msg = msg.ok_or("closed")?.map_err(|e| e.to_string())?;
                last_rx = Instant::now();
                match msg {
                    Message::Text(t) => {
                        if let Ok(v) = serde_json::from_str::<Value>(&t) {
                            if v.get("method").and_then(Value::as_str) == Some("programNotification") {
                                apply(core, &v);
                            } else if v.get("id").is_some() {
                                log!("chain: programSubscribe ok ({})", v.get("result").unwrap_or(&Value::Null));
                            }
                        }
                    }
                    Message::Ping(p) => ws.send(Message::Pong(p)).await.map_err(|e| e.to_string())?,
                    Message::Close(_) => return Err("server closed".into()),
                    _ => {}
                }
            }
            _ = ping.tick() => ws.send(Message::Ping(Vec::new().into())).await.map_err(|e| e.to_string())?,
            _ = tokio::time::sleep_until(deadline) => return Err("read deadline".into()),
        }
    }
}

/// Keeps the subscription up and runs a sweep every 30 s and on every `refresh`.
pub async fn run(core: Arc<Mutex<Core>>, mut refresh: mpsc::Receiver<()>) {
    {
        let core = core.clone();
        tokio::spawn(async move {
            let mut backoff = 1;
            loop {
                let started = Instant::now();
                if let Err(e) = subscribe_once(&core).await {
                    log!("chain: subscription dropped: {e}");
                }
                if started.elapsed() > Duration::from_secs(60) {
                    backoff = 1;
                }
                tokio::time::sleep(Duration::from_secs(backoff)).await;
                backoff = (backoff * 2).min(30);
            }
        });
    }
    let mut http = Http::new(&net::SOLANA);
    let mut tick = tokio::time::interval(SWEEP_EVERY);
    loop {
        tokio::select! {
            _ = tick.tick() => {}
            r = refresh.recv() => if r.is_none() { return },
        }
        match sweep(&mut http, &core).await {
            Ok(s) => log!("chain: sweep config={} secret={} stops={} armed={} in {} ms", s.config, s.secret, s.stops, s.armed, s.ms),
            Err(e) => log!("chain: sweep failed: {e}"),
        }
    }
}
