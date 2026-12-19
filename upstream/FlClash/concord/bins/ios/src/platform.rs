use std::net::SocketAddr;
use std::sync::Arc;

use async_trait::async_trait;
use concord_common::{FlowKey, ProcessInfo, RawSocket};
use concord_platform::{FdPressure, InterfaceInfo, Platform};

/// What the NetworkExtension can tell the core about its environment: nothing. iOS exposes no
/// per-flow owner to an extension, the system owns the tunnel interface and its routes, and the
/// core's own sockets are never captured by the tunnel it sits behind.
pub struct IosPlatform {
    pressure: FdPressure,
}

impl Default for IosPlatform {
    fn default() -> Self {
        Self::new()
    }
}

impl IosPlatform {
    pub fn new() -> Self {
        Self {
            pressure: FdPressure::new(),
        }
    }
}

#[async_trait]
impl Platform for IosPlatform {
    fn protect(&self, _socket: RawSocket) -> bool {
        true
    }

    async fn find_owner(&self, _flow: &FlowKey) -> Option<ProcessInfo> {
        None
    }

    fn default_interface(&self) -> Option<InterfaceInfo> {
        None
    }

    fn system_dns(&self) -> Option<Vec<SocketAddr>> {
        Some(Vec::new())
    }

    fn fd_pressure(&self) -> bool {
        self.pressure.should_block()
    }
}

pub type SharedIosPlatform = Arc<IosPlatform>;
