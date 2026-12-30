//! All operations except the packet pump use the same length-delimited ABI.
//! No Swift object or borrowed pointer is retained after a command returns.
use anyhow::{bail, ensure, Context, Result};
use serde_json::{json, Value};
use std::{
    ffi::{c_char, CStr},
    path::Path,
    ptr,
};

#[repr(C)]
pub struct PcBytes {
    data: *mut u8,
    len: usize,
}

impl PcBytes {
    fn from(data: Vec<u8>) -> Self {
        let mut bytes = data.into_boxed_slice();
        let value = Self {
            data: bytes.as_mut_ptr(),
            len: bytes.len(),
        };
        std::mem::forget(bytes);
        value
    }
}

/// # Safety
/// `bytes` must be a result from this library and must not be released twice.
#[no_mangle]
pub unsafe extern "C" fn pc_bytes_free(bytes: PcBytes) {
    if !bytes.data.is_null() {
        // SAFETY: PcBytes::from leaked exactly this boxed slice.
        drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(bytes.data, bytes.len)) });
    }
}

fn dispatch(op: &str, args: &Value) -> Result<Value> {
    let root = Path::new(
        args["root"]
            .as_str()
            .context("Missing application directory")?,
    );
    ensure!(root.is_absolute(), "Invalid application directory");
    meow_common::set_home_dir(root.join("Working"));
    meow_config::set_external_plugins_allowed(false);
    match op {
        key if key.starts_with("nodes.") => crate::nodes::dispatch(key, args),
        key if key.starts_with("rules.") => crate::diagnostics::dispatch(key, args, root),
        key if key.starts_with("surge.") => crate::surge::dispatch(key, args, root),
        "grants" | "ipc" | "memory" | "sample" => crate::control::dispatch(op, args),
        "prepare" => {
            let _guard = LIFECYCLE.lock();
            crate::session::prepare(
                root,
                args["available"].as_u64().unwrap_or(0),
                args["httpsGrant"].as_str(),
            )
        }
        "path" => Ok(json!(crate::session::path(
            args["uplink"].as_str(),
            args["close"].as_bool().unwrap_or(false)
        )?)),
        "pressure" => {
            if let Some(live) = crate::session::current() {
                live.tunnel.resolver().clear_cache();
                live.tunnel.resolver().reset_connections();
                live.tunnel.close_all_udp_sessions();
            }
            Ok(Value::Null)
        }
        "logLevel" => Ok(json!(
            crate::session::LEVEL.load(std::sync::atomic::Ordering::Acquire)
        )),
        "version" => Ok(
            json!({"version":env!("MEOW_VERSION"),"commit":env!("MEOW_COMMIT"),"rust":env!("PC_RUSTC"),"target":env!("PC_TARGET")}),
        ),
        "validate" => {
            let yaml = args["yaml"].as_str().context("Missing YAML")?;
            let s = crate::profile::Settings::default();
            let (raw, plan) = crate::profile::parse(yaml, &s, cfg!(target_os = "ios"))?;
            crate::profile::validate(raw, root)?;
            Ok(serde_json::to_value(plan)?)
        }
        _ => bail!("Unknown core operation"),
    }
}

unsafe fn respond(out: *mut PcBytes, f: impl FnOnce() -> Result<Value>) -> i32 {
    if out.is_null() {
        return -1;
    }
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let value = f()?;
        anyhow::Ok(serde_json::to_vec(&value)?)
    }));
    let (status, data) = match result {
        Ok(Ok(data)) => (0, data),
        Ok(Err(error)) => (1, format!("{error:#}").into_bytes()),
        Err(_) => (2, b"Core request failed".to_vec()),
    };
    // SAFETY: the caller supplies an initialized, writable out slot.
    unsafe { out.write(PcBytes::from(data)) };
    status
}

/// # Safety
/// `op` is a NUL-terminated C string. `payload` holds `len` readable bytes.
/// `out` points to a writable result and the caller owns the returned buffer.
#[no_mangle]
pub unsafe extern "C" fn pc_call(
    op: *const c_char,
    payload: *const u8,
    len: usize,
    out: *mut PcBytes,
) -> i32 {
    // SAFETY: pointers are borrowed for this synchronous call only.
    unsafe {
        respond(out, || {
            ensure!(
                !op.is_null() && !payload.is_null() && (1..=128 << 20).contains(&len),
                "Invalid core request"
            );
            let op = CStr::from_ptr(op).to_str()?;
            let args = serde_json::from_slice(std::slice::from_raw_parts(payload, len))?;
            // Swift cooperative workers have small stacks. Keep deeply nested
            // YAML, DNS and policy construction on a bounded, joinable stack.
            // Polling, IPC and per-packet operations stay on the caller.
            if matches!(op, "validate" | "prepare")
                || op.starts_with("nodes.")
                || op.starts_with("rules.")
                || op.starts_with("surge.")
            {
                return std::thread::scope(|scope| {
                    std::thread::Builder::new()
                        .name("meow-admission".into())
                        .stack_size(8 << 20)
                        .spawn_scoped(scope, || dispatch(op, &args))?
                        .join()
                        .map_err(|_| anyhow::anyhow!("Core admission failed"))?
                });
            }
            dispatch(op, &args)
        })
    }
}

static LIFECYCLE: parking_lot::Mutex<()> = parking_lot::Mutex::new(());

/// # Safety
/// The callback must remain callable through pc_stop, and must copy each
/// borrowed IP frame synchronously. out follows the pc_call ownership rule.
#[no_mangle]
pub unsafe extern "C" fn pc_start_flow(
    generation: u64,
    write: Option<extern "C" fn(u64, *const u8, usize)>,
    out: *mut PcBytes,
) -> i32 {
    // SAFETY: the result slot has the same contract as pc_call.
    unsafe {
        respond(out, || {
            let _guard = LIFECYCLE.lock();
            let live = crate::session::current().context("No prepared session")?;
            live.verify_revision()?;
            crate::packet_flow::start(
                live.tunnel.clone(),
                live.plan.clone(),
                generation,
                write.context("Missing output callback")?,
            )?;
            if let Err(error) = crate::control::start(live) {
                crate::packet_flow::stop();
                return Err(error);
            }
            Ok(Value::Null)
        })
    }
}

/// # Safety
/// The input is a complete IP frame, readable for len bytes until return.
#[no_mangle]
pub unsafe extern "C" fn pc_ingest(generation: u64, packet: *const u8, len: usize) -> bool {
    if packet.is_null() || len == 0 || len > 1500 {
        return false;
    }
    // SAFETY: the bounded queue takes its own copy before returning.
    crate::packet_flow::ingest(generation, unsafe {
        std::slice::from_raw_parts(packet, len)
    })
}

#[no_mangle]
pub extern "C" fn pc_stop() {
    let _guard = LIFECYCLE.lock();
    crate::control::stop();
    crate::packet_flow::stop();
    crate::session::stop();
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn owned_buffer_and_error_boundaries() {
        for (input, expected) in [
            (b"{\"root\":\"/tmp\"}".as_slice(), 0),
            (&[255][..], 1),
            (&[][..], 1),
        ] {
            let mut out = PcBytes {
                data: ptr::null_mut(),
                len: 0,
            };
            // SAFETY: each result is copied or inspected prior to release.
            unsafe {
                assert_eq!(
                    pc_call(c"version".as_ptr(), input.as_ptr(), input.len(), &mut out),
                    expected
                );
                assert!(out.len > 0);
                if expected == 0 {
                    let value: Value =
                        serde_json::from_slice(std::slice::from_raw_parts(out.data, out.len))
                            .unwrap();
                    assert_eq!(value["version"], env!("MEOW_VERSION"));
                }
                pc_bytes_free(out);
            }
        }
    }
}
