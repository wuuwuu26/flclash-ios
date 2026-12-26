//! The packet channel the iOS NetworkExtension moves packets through.
//!
//! iOS hands a packet tunnel provider a `packetFlow` rather than a utun descriptor, so the
//! core cannot read the interface itself. The host owns the utun and pushes each outbound IP
//! packet into a [`PacketChannel`]; the stack writes its inbound packets back into the same
//! channel for the host to send. A packet is a bare IP datagram in both directions.

use std::collections::VecDeque;
use std::io;
use std::os::fd::RawFd;
use std::os::unix::net::UnixDatagram;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll, Waker};

use concord_netstack::SocketReady;

/// Packets each direction may hold before new ones are dropped.
const CHANNEL_CAPACITY: usize = 2048;

/// One bidirectional packet queue shared between the stack and the host process.
pub struct PacketChannel {
    inbound: Mutex<VecDeque<Vec<u8>>>,
    outbound: Mutex<VecDeque<Vec<u8>>>,
    closed: AtomicBool,
    driver: Mutex<Option<Waker>>,
    /// Wakes the stack's driver when the host pushes a packet or closes the channel.
    stack_wake: Mutex<Option<UnixDatagram>>,
    /// Wakes the host when the stack queues a packet for it.
    host_wake: Mutex<Option<UnixDatagram>>,
    host_wake_fd: Mutex<Option<RawFd>>,
    dropped: AtomicU64,
}

impl PacketChannel {
    pub fn new() -> Self {
        Self {
            inbound: Mutex::new(VecDeque::new()),
            outbound: Mutex::new(VecDeque::new()),
            closed: AtomicBool::new(false),
            driver: Mutex::new(None),
            stack_wake: Mutex::new(None),
            host_wake: Mutex::new(None),
            host_wake_fd: Mutex::new(None),
            dropped: AtomicU64::new(0),
        }
    }

    /// Installs the write end of the socketpair that wakes the stack.
    pub(crate) fn set_stack_wake(&self, tx: UnixDatagram) {
        *self.stack_wake.lock().unwrap_or_else(|e| e.into_inner()) = Some(tx);
    }

    /// Installs the write end of the socketpair the host polls, and its read end's descriptor.
    pub(crate) fn set_host_wake(&self, tx: UnixDatagram, fd: RawFd) {
        *self.host_wake.lock().unwrap_or_else(|e| e.into_inner()) = Some(tx);
        *self.host_wake_fd.lock().unwrap_or_else(|e| e.into_inner()) = Some(fd);
    }

    /// The descriptor the host polls for packets the stack wrote, or -1.
    pub fn wake_fd(&self) -> RawFd {
        self.host_wake_fd
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .unwrap_or(-1)
    }

    /// Queues one outbound IP packet from the host. `false` when the queue is full or closed.
    pub fn push_inbound(&self, packet: &[u8]) -> bool {
        if self.is_closed() || packet.is_empty() {
            return false;
        }
        let mut queue = self.inbound.lock().unwrap_or_else(|e| e.into_inner());
        if queue.len() >= CHANNEL_CAPACITY {
            self.dropped.fetch_add(1, Ordering::Relaxed);
            return false;
        }
        queue.push_back(packet.to_vec());
        drop(queue);
        self.wake();
        true
    }

    /// Takes one inbound IP packet for the host, or `None` when none is waiting.
    pub fn pop_outbound(&self) -> Option<Vec<u8>> {
        self.outbound
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .pop_front()
    }

    /// Queues one inbound IP packet the stack sent, dropping the oldest when the host has not
    /// been draining the queue.
    pub fn push_outbound_packet(&self, packet: &[u8]) {
        let mut queue = self.outbound.lock().unwrap_or_else(|e| e.into_inner());
        if queue.len() >= CHANNEL_CAPACITY {
            queue.pop_front();
            self.dropped.fetch_add(1, Ordering::Relaxed);
        }
        queue.push_back(packet.to_vec());
        drop(queue);
        if let Some(tx) = self.host_wake.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
            let _ = tx.send(&[1u8]);
        }
    }

    fn has_inbound(&self) -> bool {
        !self
            .inbound
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_empty()
    }

    fn wake(&self) {
        if let Some(tx) = self.stack_wake.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
            let _ = tx.send(&[1u8]);
        }
        if let Some(waker) = self.driver.lock().unwrap_or_else(|e| e.into_inner()).take() {
            waker.wake();
        }
    }

    /// Marks the channel closed and wakes the stack, which then sees the end of the channel.
    pub fn close(&self) {
        self.closed.store(true, Ordering::Release);
        self.wake();
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }
}

impl Default for PacketChannel {
    fn default() -> Self {
        Self::new()
    }
}

/// The two wake socketpairs a channel uses: one wakes the stack's driver when the host
/// pushes a packet, the other wakes the host when the stack queues one. Each direction has
/// its own pair, so a datagram written for one reader is never consumed by the other.
pub(crate) struct ChannelRegistration {
    /// Held so the host's read end stays open for the life of the channel.
    _host_rx: UnixDatagram,
}

impl ChannelRegistration {
    /// Creates the wake socketpairs: the stack's read end is registered with `ready`, and
    /// the host's read end stays alive here for the life of the channel.
    pub(crate) fn register(
        ready: &Arc<SocketReady>,
    ) -> io::Result<(Self, UnixDatagram, UnixDatagram, RawFd)> {
        let (stack_rx, stack_tx) = UnixDatagram::pair()?;
        stack_rx.set_nonblocking(true)?;
        stack_tx.set_nonblocking(true)?;
        ready.set_channel_wake(Arc::new(stack_rx))?;
        let (host_rx, host_tx) = UnixDatagram::pair()?;
        host_rx.set_nonblocking(true)?;
        host_tx.set_nonblocking(true)?;
        let fd = std::os::fd::AsRawFd::as_raw_fd(&host_rx);
        Ok((Self { _host_rx: host_rx }, stack_tx, host_tx, fd))
    }
}

pub(crate) fn poll_recv(
    channel: &PacketChannel,
    cx: &mut Context<'_>,
    buf: &mut [u8],
) -> Poll<io::Result<usize>> {
    let mut queue = channel.inbound.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(packet) = queue.pop_front() {
        let len = packet.len().min(buf.len());
        buf[..len].copy_from_slice(&packet[..len]);
        return Poll::Ready(Ok(len));
    }
    if channel.is_closed() {
        return Poll::Ready(Err(io::ErrorKind::UnexpectedEof.into()));
    }
    drop(queue);
    *channel.driver.lock().unwrap_or_else(|e| e.into_inner()) = Some(cx.waker().clone());
    if channel.has_inbound() || channel.is_closed() {
        if let Some(waker) = channel.driver.lock().unwrap_or_else(|e| e.into_inner()).take() {
            waker.wake();
        }
        cx.waker().wake_by_ref();
    }
    Poll::Pending
}

pub(crate) fn poll_send(
    channel: &PacketChannel,
    _cx: &mut Context<'_>,
    buf: &[u8],
) -> Poll<io::Result<usize>> {
    if channel.is_closed() {
        return Poll::Ready(Err(io::ErrorKind::BrokenPipe.into()));
    }
    channel.push_outbound_packet(buf);
    Poll::Ready(Ok(buf.len()))
}
