//! Rust boundary shared by ProxyCat's host app and packet tunnel extension.
mod control;
mod ffi;
mod identity;
mod packet_flow;
mod profile;
mod session;
mod surge;

use std::sync::LazyLock;
use tokio::runtime::{Builder, Runtime};

fn runtime() -> &'static Runtime {
    static RT: LazyLock<Runtime> = LazyLock::new(|| {
        Builder::new_multi_thread()
            .worker_threads(2)
            .max_blocking_threads(8)
            .thread_name("proxycat-core")
            .enable_all()
            .build()
            .expect("create meow runtime")
    });
    &RT
}
