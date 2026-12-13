//! Wall clock. The enclave's clock starts from the host, which the relayer's operator controls,
//! so at boot and every 10 minutes it is checked against the timestamp inside an AWS-signed NSM
//! attestation document and corrected when it is off by more than a second (see main.rs).

use std::time::{SystemTime, UNIX_EPOCH};

pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// Sets CLOCK_REALTIME (the enclave app runs as root). Returns the OS error on failure.
#[cfg(not(feature = "local"))]
pub fn set_ms(ms: u64) -> Result<(), String> {
    let ts = libc::timespec { tv_sec: (ms / 1000) as libc::time_t, tv_nsec: ((ms % 1000) * 1_000_000) as libc::c_long };
    // SAFETY: a valid timespec pointer for the duration of the call.
    let rc = unsafe { libc::clock_settime(libc::CLOCK_REALTIME, &ts) };
    if rc == 0 { Ok(()) } else { Err(std::io::Error::last_os_error().to_string()) }
}
