//! Device-local native Meow signing identity. Only public certificates cross
//! the C boundary. The caller is responsible for asking for system trust.
use anyhow::{ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use meow_http::{Authority, PolicyBuilder};
use serde::Deserialize;
use serde_json::Value;
use std::{
    fs,
    io::{Read, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use zeroize::Zeroizing;

fn location(root: &Path) -> Result<PathBuf> {
    let dir = root.join("Private");
    ensure!(
        dir.is_dir() && !dir.is_symlink(),
        "Cannot access the local identity directory"
    );
    let id = dir.join("identity.json");
    ensure!(!id.is_symlink(), "Invalid local identity");
    Ok(id)
}

pub fn identity(root: &Path, create: bool) -> Result<Value> {
    let path = location(root)?;
    if !path.try_exists()? && create {
        // Generate into an exclusive staging file. Never rotate existing
        // material, even if another launch has concurrently created it.
        let temporary = tempfile::NamedTempFile::new_in(path.parent().unwrap())?;
        let mut file = temporary.reopen()?;
        file.write_all(b"{}")?;
        file.sync_all()?;
        drop(file);
        let mut backup = temporary.path().as_os_str().to_os_string();
        backup.push(".bak");
        let result = meow_config::surge_modules::mitm_certificate(
            temporary.path().to_str().context("Invalid path")?,
            true,
        );
        let _ = fs::remove_file(&backup);
        let result = result?;
        // Meow atomically replaced the inode, so publish the new *path*.
        fs::set_permissions(temporary.path(), fs::Permissions::from_mode(0o600))?;
        match fs::hard_link(temporary.path(), &path) {
            Ok(()) => return Ok(result),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e.into()),
        }
    }
    let meta = path.symlink_metadata()?;
    ensure!(
        meta.is_file() && meta.len() <= 8 << 20 && meta.permissions().mode() & 0o077 == 0,
        "Invalid local identity"
    );
    meow_config::surge_modules::mitm_certificate(path.to_str().context("Invalid path")?, false)
}

#[derive(Deserialize)]
struct Credentials {
    mitm: Archive,
}
#[derive(Deserialize)]
#[serde(rename_all = "kebab-case", deny_unknown_fields)]
struct Archive {
    ca_p12: Zeroizing<String>,
    ca_passphrase: Zeroizing<String>,
}
pub fn authority(root: &Path) -> Result<Arc<Authority>> {
    let path = location(root)?;
    let mut file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&path)
        .context("Invalid local identity")?;
    let meta = file.metadata()?;
    ensure!(
        meta.is_file() && meta.len() <= 8 << 20 && meta.permissions().mode() & 0o077 == 0,
        "Invalid local identity"
    );
    let mut bytes = Zeroizing::new(Vec::with_capacity(meta.len() as usize));
    (&mut file).take((8 << 20) + 1).read_to_end(&mut bytes)?;
    ensure!(bytes.len() <= 8 << 20, "Invalid local identity");
    let id: Credentials =
        serde_json::from_slice(&bytes).map_err(|_| anyhow::anyhow!("Invalid local identity"))?;
    let archive = Zeroizing::new(STANDARD.decode(id.mitm.ca_p12.as_bytes())?);
    Ok(Arc::new(Authority::import(
        &archive,
        &id.mitm.ca_passphrase,
        None,
    )?))
}
pub fn fingerprint(ca: &Authority) -> Result<String> {
    Ok(meow_config::sha256_bytes(&ca.certificate().to_der()?)
        .map(|b| format!("{b:02x}"))
        .concat())
}

pub const PROBE: &str = "verify.proxycat.test";

// Ask the same handler used by the tunnel for a test leaf. Both ends use
// bounded in-memory streams. The upstream side is closed without sending
// HTTP data. No network, file export or changes to the trust store.
pub fn probe(root: &Path) -> Result<String> {
    let ca = authority(root)?;
    let module = meow_module::parse(
        &format!("[MITM]\nhostname = {PROBE}"),
        &Default::default(),
        std::env::consts::OS,
    )?;
    let mut b = PolicyBuilder::default();
    b.extend(&module.https)?;
    let policy = b.build(ca.clone())?.context("No HTTPS policy")?;
    crate::runtime().block_on(probe_chain(policy, ca))
}

async fn probe_chain(
    policy: Arc<dyn meow_common::conn::HttpsHandler>,
    ca: Arc<Authority>,
) -> Result<String> {
    use meow_transport::tls::{ConnectTypedError, TlsConfig, TlsLayer};
    use std::{
        pin::Pin,
        task::{Context as TaskContext, Poll},
    };
    use tokio::io::{AsyncRead, AsyncWrite};

    // No upstream socket is opened. The two ends of the client handshake
    // communicate exclusively through this bounded in-memory stream.
    struct Closed;
    impl AsyncRead for Closed {
        fn poll_read(
            self: Pin<&mut Self>,
            _: &mut TaskContext<'_>,
            _: &mut tokio::io::ReadBuf<'_>,
        ) -> Poll<std::io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }
    impl AsyncWrite for Closed {
        fn poll_write(
            self: Pin<&mut Self>,
            _: &mut TaskContext<'_>,
            _: &[u8],
        ) -> Poll<std::io::Result<usize>> {
            Poll::Ready(Err(std::io::ErrorKind::BrokenPipe.into()))
        }
        fn poll_flush(self: Pin<&mut Self>, _: &mut TaskContext<'_>) -> Poll<std::io::Result<()>> {
            Poll::Ready(Ok(()))
        }
        fn poll_shutdown(
            self: Pin<&mut Self>,
            _: &mut TaskContext<'_>,
        ) -> Poll<std::io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }
    impl meow_common::conn::ProxyConn for Closed {}

    let (mut server, client) = tokio::io::duplex(16384);
    let mut config = TlsConfig::new(PROBE);
    config.additional_roots.push(ca.certificate().to_der()?);
    let layer = TlsLayer::new(&config)?;
    let result = tokio::time::timeout(Duration::from_secs(3), async {
        tokio::select! {
            result = layer.connect_typed(client) => result
                .map_err(ConnectTypedError::into_transport)
                .map_err(anyhow::Error::from),
            _ = policy.serve(PROBE, 443, &mut server, Box::new(Closed)) =>
                Err(anyhow::anyhow!("Certificate probe ended early")),
        }
    })
    .await??;
    let mut pem = result
        .ssl()
        .peer_certificate()
        .context("Missing probe leaf")?
        .to_pem()?;
    pem.extend(ca.certificate().to_pem()?);
    Ok(String::from_utf8(pem)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn local_identity_is_stable_and_probe_only_returns_public_pem() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        fs::create_dir(root.join("Private")).unwrap();
        assert!(identity(root, false).is_err());
        let value = identity(root, true).unwrap();
        assert_eq!(value["generated"], true);
        assert_eq!(value["sha256"], identity(root, true).unwrap()["sha256"]);
        assert!(!value.to_string().contains("ca-p12"));
        let pem = probe(root).unwrap();
        assert_eq!(pem.matches("BEGIN CERTIFICATE").count(), 2);
        assert!(!pem.contains("PRIVATE KEY"));
        fs::write(location(root).unwrap(), b"broken").unwrap();
        assert!(identity(root, true).is_err());
        assert_eq!(fs::read(location(root).unwrap()).unwrap(), b"broken");
    }

    #[test]
    fn identity_leaves_no_backup_and_authority_rejects_symlinks_and_fifos() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let private = root.join("Private");
        fs::create_dir(&private).unwrap();
        let _ = identity(root, true).unwrap();
        let entries: Vec<_> = fs::read_dir(&private)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(entries, vec!["identity.json"]);

        let id_path = private.join("identity.json");
        let saved = private.join("saved.json");
        fs::rename(&id_path, &saved).unwrap();
        std::os::unix::fs::symlink(&saved, &id_path).unwrap();
        assert!(authority(root).is_err());
        fs::remove_file(&id_path).unwrap();

        let c_path = std::ffi::CString::new(id_path.as_os_str().as_encoded_bytes()).unwrap();
        // SAFETY: c_path is a valid NUL-terminated path in our temporary directory.
        assert_eq!(unsafe { libc::mkfifo(c_path.as_ptr(), 0o600) }, 0);
        assert!(authority(root).is_err());
    }
}
