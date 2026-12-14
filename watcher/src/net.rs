//! Transport. In the enclave every connection is a vsock stream to the parent (CID 3), where
//! `vsock-proxy` forwards it to one allowlisted host. TLS runs end to end inside the enclave with
//! Mozilla's roots compiled in, so the parent relays ciphertext it can delay or drop but not read
//! or change. With feature `local` (Mac dev runs only) the same code dials TCP instead.

use std::{io, sync::Arc, sync::OnceLock, time::Duration};

use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper::client::conn::http1::SendRequest;
use hyper_util::rt::TokioIo;
use rustls::pki_types::ServerName;
use tokio_rustls::{client::TlsStream, TlsConnector};

use crate::config::ACTIVE;

pub struct Endpoint {
    /// TLS server name and HTTP Host.
    pub host: &'static str,
    /// Port of the parent's vsock-proxy for this host.
    pub vsock_port: u32,
}

/// The active profile's Hyperliquid venue (config::ACTIVE): testnet for devnet, mainnet otherwise.
pub const HYPERLIQUID: Endpoint = Endpoint { host: ACTIVE.hl.host(), vsock_port: ACTIVE.hl.vsock_port() };
/// The active profile's Solana cluster.
pub const SOLANA: Endpoint = Endpoint { host: ACTIVE.solana.host(), vsock_port: ACTIVE.solana.vsock_port() };
/// The relayer's control listener for this profile, through the parent's vsock-proxy to
/// 127.0.0.1 on the same port.
pub const CONTROL_VSOCK_PORT: u32 = ACTIVE.control_port;
pub const PARENT_CID: u32 = 3;

#[cfg(not(feature = "local"))]
pub type Raw = tokio_vsock::VsockStream;
#[cfg(feature = "local")]
pub type Raw = tokio::net::TcpStream;

#[cfg(not(feature = "local"))]
async fn dial_raw(port: u32, _host: &str, _tcp_port: u16) -> io::Result<Raw> {
    tokio_vsock::VsockStream::connect(tokio_vsock::VsockAddr::new(PARENT_CID, port)).await
}

#[cfg(feature = "local")]
async fn dial_raw(_port: u32, host: &str, tcp_port: u16) -> io::Result<Raw> {
    let s = tokio::net::TcpStream::connect((host, tcp_port)).await?;
    s.set_nodelay(true)?;
    Ok(s)
}

pub async fn dial_control() -> io::Result<Raw> {
    dial_raw(CONTROL_VSOCK_PORT, "127.0.0.1", CONTROL_VSOCK_PORT as u16).await
}

// ring is deprecated in recent rustls for lacking post-quantum key exchange. What crosses these
// connections (public chain data, orders that are public on the venue a moment later) does not need
// it, and ring builds for musl without cmake, keeping the image build small and reproducible.
#[allow(deprecated)]
fn tls_config() -> Arc<rustls::ClientConfig> {
    static CFG: OnceLock<Arc<rustls::ClientConfig>> = OnceLock::new();
    CFG.get_or_init(|| {
        let roots = rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
        let mut cfg = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .expect("ring supports the default protocol versions")
            .with_root_certificates(roots)
            .with_no_client_auth();
        cfg.alpn_protocols = vec![b"http/1.1".to_vec()];
        Arc::new(cfg)
    })
    .clone()
}

/// A TLS connection to `ep`, certificate checked against `ep.host`.
pub async fn tls(ep: &Endpoint) -> io::Result<TlsStream<Raw>> {
    let raw = tokio::time::timeout(Duration::from_secs(10), dial_raw(ep.vsock_port, ep.host, 443))
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "dial timeout"))??;
    let name = ServerName::try_from(ep.host).map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
    tokio::time::timeout(Duration::from_secs(10), TlsConnector::from(tls_config()).connect(name, raw))
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "tls timeout"))?
}

/// One kept-alive HTTP/1.1 connection to one host. Re-dials only while nothing has been sent.
pub struct Http {
    ep: &'static Endpoint,
    sender: Option<SendRequest<Full<Bytes>>>,
}

#[derive(Debug)]
pub enum HttpError {
    /// Nothing reached the server.
    Connect(String),
    /// The request may have reached the server; the outcome is unknown.
    Ambiguous(String),
    Timeout,
}

impl Http {
    pub fn new(ep: &'static Endpoint) -> Self {
        Http { ep, sender: None }
    }

    async fn connect(&mut self) -> Result<(), HttpError> {
        let stream = tls(self.ep).await.map_err(|e| HttpError::Connect(e.to_string()))?;
        let (sender, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
            .await
            .map_err(|e| HttpError::Connect(e.to_string()))?;
        tokio::spawn(async move {
            let _ = conn.await;
        });
        self.sender = Some(sender);
        Ok(())
    }

    /// Makes sure a live connection is ready, dialing if the old one closed.
    pub async fn warm(&mut self) -> Result<(), HttpError> {
        for _ in 0..2 {
            if let Some(s) = self.sender.as_mut() {
                if !s.is_closed() && s.ready().await.is_ok() {
                    return Ok(());
                }
            }
            self.sender = None;
            self.connect().await?;
        }
        Err(HttpError::Connect("connection closed twice".into()))
    }

    /// POSTs JSON. Never retries once the request may have left: a second order could fill twice.
    pub async fn post_json(&mut self, path: &str, body: String, timeout: Duration, max_bytes: usize) -> Result<(u16, Bytes), HttpError> {
        self.warm().await?;
        let req = hyper::Request::post(path)
            .header(hyper::header::HOST, self.ep.host)
            .header(hyper::header::CONTENT_TYPE, "application/json")
            .body(Full::new(Bytes::from(body)))
            .expect("static request parts");
        let sender = self.sender.as_mut().unwrap();
        let fut = async {
            let resp = sender.send_request(req).await.map_err(|e| HttpError::Ambiguous(e.to_string()))?;
            let status = resp.status().as_u16();
            let body = Limited::new(resp.into_body(), max_bytes)
                .collect()
                .await
                .map_err(|e| HttpError::Ambiguous(e.to_string()))?
                .to_bytes();
            Ok((status, body))
        };
        match tokio::time::timeout(timeout, fut).await {
            Ok(r) => {
                if r.is_err() {
                    self.sender = None;
                }
                r
            }
            Err(_) => {
                self.sender = None;
                Err(HttpError::Timeout)
            }
        }
    }

    /// For idempotent reads: one fresh retry on any failure.
    pub async fn read_json(&mut self, path: &str, body: String, max_bytes: usize) -> Result<serde_json::Value, String> {
        let mut last = String::new();
        for _ in 0..2 {
            match self.post_json(path, body.clone(), Duration::from_secs(20), max_bytes).await {
                Ok((200, b)) => return serde_json::from_slice(&b).map_err(|e| format!("json: {e}")),
                Ok((code, _)) => last = format!("http {code}"),
                Err(e) => last = format!("{e:?}"),
            }
            self.sender = None;
        }
        Err(last)
    }
}

pub type Ws = tokio_tungstenite::WebSocketStream<TlsStream<Raw>>;

/// A WebSocket with nothing received for this long is dropped and redialed. Both streams see
/// traffic far more often (marks about every second, pongs to our pings every 20 or 30 s), so
/// only a stalled connection hits it.
pub const WS_READ_DEADLINE: Duration = Duration::from_secs(60);

/// A WebSocket over TLS to `ep` at `path`.
pub async fn ws(ep: &Endpoint, path: &str) -> io::Result<Ws> {
    let stream = tls(ep).await?;
    let url = format!("wss://{}{}", ep.host, path);
    let (ws, _) = tokio::time::timeout(Duration::from_secs(10), tokio_tungstenite::client_async(url, stream))
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "ws handshake timeout"))?
        .map_err(|e| io::Error::other(e.to_string()))?;
    Ok(ws)
}
