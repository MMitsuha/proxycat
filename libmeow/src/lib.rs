//! Rust boundary shared by ProxyCat's host app and packet tunnel extension.
mod control;
mod diagnostics;
mod ffi;
mod identity;
mod nodes;
mod packet_flow;
mod profile;
mod session;
mod surge;

use anyhow::{ensure, Context, Result};
use std::{
    fs::{File, Metadata, OpenOptions},
    os::unix::fs::OpenOptionsExt,
    path::Path,
    sync::LazyLock,
};
use tokio::runtime::{Builder, Runtime};

pub(crate) fn open_regular_file(
    path: &Path,
    max: u64,
    err: &'static str,
) -> Result<(File, Metadata)> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .context(err)?;
    let meta = file.metadata()?;
    ensure!(meta.is_file() && meta.len() <= max, "{err}");
    Ok((file, meta))
}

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

// meow-config toggles offline mode process-wide. Only the app, which never
// runs a tunnel, uses offline validation. Serialize it with other builds.
fn offline<T>(operation: impl FnOnce() -> anyhow::Result<T>) -> anyhow::Result<T> {
    let _guard = meow_api::routes::CONFIG_MUTATION.blocking_lock();
    #[cfg(not(test))]
    anyhow::ensure!(
        session::current().is_none(),
        "Offline validation unavailable in a running tunnel"
    );
    struct Restore(bool, Option<String>);
    impl Drop for Restore {
        fn drop(&mut self) {
            meow_config::set_offline_validate(self.0);
            meow_common::set_global_ua(self.1.as_deref());
        }
    }
    let _restore = Restore(
        meow_config::is_offline_validate(),
        meow_common::global_ua().as_deref().map(str::to_owned),
    );
    meow_config::set_offline_validate(true);
    operation()
}
