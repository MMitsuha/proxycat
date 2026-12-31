use super::Endpoint;
use crate::runtime;
use anyhow::{ensure, Result};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{path::Path, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixStream,
    time::timeout,
};

pub(super) const INPUT_LIMIT: usize = 128 * 1024;
pub(super) const OUTPUT_LIMIT: usize = 32 * 1024 * 1024;

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Command {
    pub(super) method: String,
    pub(super) path: String,
    #[serde(default)]
    pub(super) body: String,
    #[serde(default = "timeout_default")]
    pub(super) timeout_ms: u64,
}

fn timeout_default() -> u64 {
    5000
}

impl Command {
    fn deadline(&self) -> Duration {
        Duration::from_millis(self.timeout_ms.clamp(100, 120_000))
    }
}

pub(super) struct Reply(pub(super) u16, pub(super) Vec<u8>);

impl Reply {
    pub(super) fn json(data: Value) -> Result<Self> {
        Ok(Self(200, serde_json::to_vec(&data)?))
    }

    pub(super) fn text(status: u16, data: &str) -> Self {
        Self(status, data.as_bytes().to_vec())
    }
}

pub(super) async fn serve_one(mut stream: UnixStream, ep: Arc<Endpoint>) -> Result<()> {
    let size = stream.read_u32().await? as usize;
    ensure!(size <= INPUT_LIMIT, "Oversized request");
    let mut bytes = vec![0; size];
    stream.read_exact(&mut bytes).await?;
    let command: Command = serde_json::from_slice(&bytes)?;
    let reply = match timeout(command.deadline(), ep.handle(command)).await {
        Ok(Ok(reply)) => reply,
        Ok(Err(_)) => Reply::text(400, "Invalid controller request"),
        Err(_) => Reply::text(504, "Controller request timed out"),
    };
    ensure!(reply.1.len() <= OUTPUT_LIMIT, "Oversized response");
    stream.write_u16(reply.0).await?;
    stream.write_u32(reply.1.len() as u32).await?;
    stream.write_all(&reply.1).await?;
    Ok(())
}

pub(super) fn client(root: &Path, args: &Value) -> Result<Value> {
    let req: Command = serde_json::from_value(args.clone())?;
    let bytes = serde_json::to_vec(&req)?;
    ensure!(bytes.len() <= INPUT_LIMIT, "Request too large");
    runtime().block_on(async move {
        timeout(req.deadline() + Duration::from_secs(1), async {
            let mut stream = UnixStream::connect(root.join("m.sock")).await?;
            stream.write_u32(bytes.len() as u32).await?;
            stream.write_all(&bytes).await?;
            let status = stream.read_u16().await?;
            let len = stream.read_u32().await? as usize;
            ensure!(len <= OUTPUT_LIMIT, "Oversized response");
            let mut body = vec![0; len];
            stream.read_exact(&mut body).await?;
            anyhow::Ok(json!({"status":status,"body":STANDARD.encode(body)}))
        })
        .await?
    })
}
