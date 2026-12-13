//! flib-core: everything that touches data lives here so it can be tested
//! without a window. The Tauri shell in `src-tauri` is a thin adapter.
//!
//! Safety rule: nothing in this crate opens user files for writing. The
//! scanner only reads directory entries and metadata. Mutating user files is
//! reserved for a future `file_ops` module that requires an explicit,
//! user-confirmed operation token.

pub mod db;
pub mod error;
pub mod kinds;
pub mod library;
pub mod model;
pub mod scan;
pub mod store;
pub mod thumbs;
pub mod volumes;

pub use error::{Error, Result};
pub use library::Library;
pub use store::AppStore;

pub(crate) fn now_ms() -> i64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}
