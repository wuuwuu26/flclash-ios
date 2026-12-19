use std::sync::Arc;

use concord_api::{Control, ControlOptions, EventBus};
use concord_engine::{Engine, EngineConfig};
use concord_ffi::Hub;
use concord_rpc::Server;
use tokio::runtime::{Builder, Runtime};
use tokio_util::sync::CancellationToken;

use crate::platform::IosPlatform;

const CAPABILITIES: [&str; 2] = ["tun.channel", "host.protect"];

/// Everything one `libconcord_ios.a` holds: the runtime that carries the flows, the control
/// surface on it, and the hub through which the extension opens sessions.
pub struct Core {
    _runtime: Runtime,
    control: Arc<Control>,
    platform: Arc<IosPlatform>,
    hub: Arc<Hub>,
}

impl Core {
    pub fn new() -> std::io::Result<Self> {
        let workers = concord_platform::assignable_cpus().map_or(1, |count| count.get());
        let mut builder = Builder::new_multi_thread();
        builder
            .worker_threads(workers)
            .thread_name("concord")
            .enable_all();
        let runtime = builder.build()?;
        let entered = runtime.enter();
        let bus = EventBus::new();
        let platform = Arc::new(IosPlatform::new());
        let engine = Engine::new(EngineConfig {
            sink: bus.clone(),
            android: false,
            platform: platform.clone(),
        });
        let control = Control::new(
            engine,
            bus,
            ControlOptions {
                privileged: false,
                capabilities: CAPABILITIES.map(String::from).to_vec(),
                build: env!("CARGO_PKG_VERSION").to_owned(),
                profile_controller: false,
            },
        );
        let server = Arc::new(Server::new(control.clone()));
        runtime.spawn(concord_controller::serve(
            control.clone(),
            CancellationToken::new(),
        ));
        drop(entered);
        let hub = Hub::new(runtime.handle().clone(), server);
        Ok(Core {
            _runtime: runtime,
            control,
            platform,
            hub,
        })
    }

    pub fn control(&self) -> &Arc<Control> {
        &self.control
    }

    pub fn hub(&self) -> &Arc<Hub> {
        &self.hub
    }

    #[allow(dead_code, reason = "the platform is kept for the core's lifetime")]
    pub fn platform(&self) -> &Arc<IosPlatform> {
        &self.platform
    }
}
