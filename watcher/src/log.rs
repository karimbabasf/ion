//! Log lines go to stdout. In a production (non-debug) enclave nothing reads them; in a debug run
//! they reach `nitro-cli console`. They never carry a key, a seed, or any field of a stop.

#[macro_export]
macro_rules! log {
    ($($arg:tt)*) => {
        println!("[{}] {}", $crate::time::now_ms(), format_args!($($arg)*))
    };
}
