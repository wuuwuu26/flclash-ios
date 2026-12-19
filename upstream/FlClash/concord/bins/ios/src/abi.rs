use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, OnceLock};

use concord_api::LogBridge;
use tracing_subscriber::layer::SubscriberExt;

use crate::core::Core;
use crate::log;

/// Everything one `libconcord_ios.a` holds: the runtime that carries the flows,
/// the control surface on it, and the hub through which the extension opens sessions.
static CORE: OnceLock<Option<Core>> = OnceLock::new();

/// Starts the core, once per process; later calls only report whether it runs.
/// Returns 0 when the core runs, -1 when it could not start.
#[unsafe(no_mangle)]
pub extern "C" fn concord_start() -> i32 {
    let started = catch_unwind(AssertUnwindSafe(|| CORE.get_or_init(start).is_some()));
    if started.unwrap_or(false) { 0 } else { -1 }
}

fn start() -> Option<Core> {
    std::panic::set_hook(Box::new(|info| log::error(&format!("panic: {info}"))));
    #[cfg(unix)]
    concord_platform::ignore_sigpipe();
    concord_platform::raise_fd_limit();
    match Core::new() {
        Ok(core) => {
            let bus = core.control().bus();
            let bridge = LogBridge::new(bus.gate().clone(), bus.clone(), false);
            let _ = tracing::subscriber::set_global_default(
                tracing_subscriber::registry().with(bridge),
            );
            concord_ffi::set_notice(log::info);
            concord_ffi::install(core.hub().clone());
            Some(core)
        }
        Err(err) => {
            log::error(&format!("runtime: {err}"));
            set_last_error(format!("runtime: {err}"));
            None
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn concord_ios_packet_channel_open() -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(core) = CORE.get().and_then(Option::as_ref) else {
            return 0;
        };
        let handle = NEXT_HANDLE.fetch_add(1, Ordering::Relaxed);
        core.control()
            .adopted_channels()
            .adopt(handle, Arc::new(concord_api::PacketChannel::new()));
        handle
    }))
    .unwrap_or(0)
}

fn channel(handle: u64) -> Option<Arc<concord_api::PacketChannel>> {
    CORE.get()
        .and_then(Option::as_ref)
        .map(|core| core.control().adopted_channels())
        .and_then(|channels| {
            // `take` would consume it; peek by cloning the Arc through the map.
            channels.clone_handle(handle)
        })
}

static NEXT_HANDLE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

/// Writes one IP packet (bare, no packet-information header) into the channel for the stack
/// to read. Returns 1 when queued, 0 when the ring is full (retry the packet), -1 when the
/// handle is unknown or the core is not up.
///
/// # Safety
/// `data` must point to `len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn concord_ios_packet_write(
    handle: u64,
    data: *const u8,
    len: usize,
) -> i32 {
    if data.is_null() || len == 0 || len > 65_535 {
        return -1;
    }
    let Some(channel) = channel(handle) else {
        return -1;
    };
    // SAFETY: the caller guarantees `len` readable bytes at `data`.
    let packet = unsafe { std::slice::from_raw_parts(data, len) };
    i32::from(channel.push_inbound(packet))
}

/// Reads one packet the stack wrote, non-blocking, into `buf` (capacity `cap`). Returns the
/// byte count, 0 when no packet is waiting, -1 when the handle is unknown or `buf` is null.
///
/// # Safety
/// `buf` must point to `cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn concord_ios_packet_read(
    handle: u64,
    buf: *mut u8,
    cap: usize,
) -> i32 {
    if buf.is_null() || cap == 0 {
        return -1;
    }
    let Some(channel) = channel(handle) else {
        return -1;
    };
    let Some(packet) = channel.pop_outbound() else {
        return 0;
    };
    let len = packet.len().min(cap);
    // SAFETY: the caller guarantees `cap` writable bytes at `buf`.
    unsafe { std::ptr::copy_nonoverlapping(packet.as_ptr(), buf, len) };
    i32::try_from(len).unwrap_or(-1)
}

/// Drops a packet channel: the device end is released (a running `tun.start` keeps its own
/// reference) and the packet end stops accepting packets.
#[unsafe(no_mangle)]
pub extern "C" fn concord_ios_packet_channel_close(handle: u64) {
    if let Some(channel) = channel(handle) {
        channel.close();
    }
}

/// The descriptor the extension can poll for packets the stack wrote to its channel, or -1
/// when the handle is unknown. The descriptor is readable once per wake (edge-triggered by a
/// datagram); the host pulls packets with `concord_ios_packet_read` until it returns 0.
#[unsafe(no_mangle)]
pub extern "C" fn concord_ios_packet_channel_wake_fd(handle: u64) -> i32 {
    channel(handle).map_or(-1, |channel| channel.wake_fd())
}

/// Copies the last start failure's message (UTF-8) into `buffer`, returning its length.
///
/// # Safety
/// `buffer` must point to `capacity` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn concord_ios_last_error(buffer: *mut u8, capacity: usize) -> usize {
    let message = LAST_ERROR.lock().unwrap_or_else(|e| e.into_inner()).clone();
    let bytes = message.as_bytes();
    let len = bytes.len().min(capacity);
    if buffer.is_null() {
        return bytes.len();
    }
    // SAFETY: the caller guarantees `capacity` writable bytes at `buffer`.
    unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), buffer, len) };
    len
}

static LAST_ERROR: Mutex<String> = Mutex::new(String::new());

fn set_last_error(message: String) {
    *LAST_ERROR.lock().unwrap_or_else(|e| e.into_inner()) = message;
}
