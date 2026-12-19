//! iOS links the Go Tailscale library as a static archive, so the `cts_*` entry points are
//! ordinary external symbols from `libconcord_tsnet.a` (`build.rs` fails the build when it is
//! absent). Their signatures are `go/cts.h`'s; `Library::bind_with` still checks the ABI version
//! and the RX ring layout before any of them can run.

use std::ffi::{c_char, c_void};

use crate::rx_ring::{RawRxLayout, RawRxRing};
use crate::{Callbacks, LIBRARY_NAME, LoadError};

unsafe extern "C" {
    fn cts_abi_version() -> i32;
    fn cts_rx_ring_layout(out: *mut RawRxLayout);
    fn cts_start(
        config: *const c_char,
        config_len: usize,
        callbacks: *const Callbacks,
        why: *mut c_char,
        why_len: *mut usize,
    ) -> i64;
    fn cts_rx_ring_acquire(handle: i64) -> *mut RawRxRing;
    fn cts_rx_ring_release(ring: *mut RawRxRing);
    fn cts_rx_space(handle: i64);
    fn cts_send(
        handle: i64,
        packets: *const *const u8,
        lens: *const usize,
        gso_sizes: *const u16,
        count: usize,
    ) -> usize;
    fn cts_query_dns(handle: i64, id: u64, msg: *const u8, len: usize) -> i32;
    fn cts_control(handle: i64, id: u64, request: *const c_char, len: usize) -> i32;
    fn cts_serve_peerapi(
        handle: i64,
        conn: i64,
        method: *const c_char,
        method_len: usize,
        path: *const c_char,
        path_len: usize,
    ) -> i32;
    fn cts_link_changed(handle: i64);
    fn cts_stop(handle: i64);
    fn cts_conn_ready(handle: i64, conn: i32);
    fn cts_runtime_bytes() -> i64;
}

/// Resolves a `cts_*` name to its statically linked function, so `bind_with` stays the one
/// place that validates the ABI version and RX ring layout.
pub(crate) fn resolve(name: &'static str) -> Result<*const c_void, LoadError> {
    match name {
        "cts_abi_version" => Ok(cts_abi_version as *const c_void),
        "cts_rx_ring_layout" => Ok(cts_rx_ring_layout as *const c_void),
        "cts_start" => Ok(cts_start as *const c_void),
        "cts_rx_ring_acquire" => Ok(cts_rx_ring_acquire as *const c_void),
        "cts_rx_ring_release" => Ok(cts_rx_ring_release as *const c_void),
        "cts_rx_space" => Ok(cts_rx_space as *const c_void),
        "cts_send" => Ok(cts_send as *const c_void),
        "cts_query_dns" => Ok(cts_query_dns as *const c_void),
        "cts_control" => Ok(cts_control as *const c_void),
        "cts_serve_peerapi" => Ok(cts_serve_peerapi as *const c_void),
        "cts_link_changed" => Ok(cts_link_changed as *const c_void),
        "cts_stop" => Ok(cts_stop as *const c_void),
        "cts_conn_ready" => Ok(cts_conn_ready as *const c_void),
        "cts_runtime_bytes" => Ok(cts_runtime_bytes as *const c_void),
        other => Err(LoadError::Symbol {
            name: LIBRARY_NAME.to_string(),
            symbol: other,
            cause: "unexpected symbol".to_string(),
        }),
    }
}
