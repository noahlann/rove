use rove_core::{Session, SessionEvent};
use serde::Deserialize;
use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};

struct ClientRegistry {
    serial: u32,
    clients: HashMap<u32, Arc<Mutex<rove_core::client::WorkbenchClient>>>,
}
fn clients() -> &'static Mutex<ClientRegistry> {
    static REGISTRY: OnceLock<Mutex<ClientRegistry>> = OnceLock::new();
    REGISTRY.get_or_init(|| {
        Mutex::new(ClientRegistry {
            serial: 0,
            clients: HashMap::new(),
        })
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn rove_client_open() -> u32 {
    let Ok(mut registry) = clients().lock() else {
        return 0;
    };
    if registry.clients.try_reserve(1).is_err() {
        return 0;
    }
    let Some(id) = registry.serial.checked_add(1) else {
        return 0;
    };
    registry.serial = id;
    registry.clients.insert(id, Default::default());
    id
}

#[unsafe(no_mangle)]
pub extern "C" fn rove_client_close(handle: u32) {
    if let Ok(mut registry) = clients().lock() {
        registry.clients.remove(&handle);
    }
}

/// # Safety
/// Input is borrowed for this call. Free the returned Rust buffer exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rove_client_apply(handle: u32, data: *const u8, len: usize) -> RoveBuffer {
    if data.is_null() || len == 0 || len > 2 * 1024 * 1024 {
        return error_buffer("invalid_input_size");
    }
    // Caller supplies a live readable allocation for this bounded call.
    let input = unsafe { std::slice::from_raw_parts(data, len) };
    let Ok(registry) = clients().lock() else {
        return error_buffer("client_registry_unavailable");
    };
    let Some(client) = registry.clients.get(&handle).cloned() else {
        return error_buffer("client_closed");
    };
    drop(registry);
    let Ok(mut client) = client.lock() else {
        return error_buffer("client_unavailable");
    };
    let result = client.apply(input);
    match result {
        Ok(value) => owned_buffer(value.to_string().into_bytes(),0),
        Err(error) => owned_buffer(serde_json::json!({"error":error.to_string(),"resync":matches!(error,rove_core::client::ClientError::Resync)}).to_string().into_bytes(),1),
    }
}

// WebAssembly uses explicit pointer/length access instead of a C struct return.
#[cfg(target_arch = "wasm32")]
mod wasm {
    use super::*;
    static RESULT: Mutex<Option<Vec<u8>>> = Mutex::new(None);
    #[unsafe(no_mangle)]
    pub extern "C" fn rove_alloc(len: usize) -> *mut u8 {
        if len > 2 * 1024 * 1024 {
            return std::ptr::null_mut();
        }
        Box::into_raw(vec![0u8; len].into_boxed_slice()) as *mut u8
    }
    /// # Safety
    /// Use the allocation from rove_alloc; this consumes it, including on errors.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn rove_web_apply(handle: u32, ptr: *mut u8, len: usize) -> i32 {
        let buffer = unsafe { rove_client_apply(handle, ptr, len) };
        // Input is exclusively owned by this host call; output ownership moves to RESULT.
        let output = unsafe {
            Vec::from(Box::from_raw(std::ptr::slice_from_raw_parts_mut(
                buffer.data,
                buffer.len,
            )))
        };
        if !ptr.is_null() {
            unsafe { rove_free_buffer(ptr, len) };
        }
        if let Ok(mut result) = RESULT.lock() {
            *result = Some(output);
        }
        buffer.status
    }
    #[unsafe(no_mangle)]
    pub extern "C" fn rove_result_ptr() -> *const u8 {
        RESULT
            .lock()
            .ok()
            .and_then(|result| result.as_ref().map(|v| v.as_ptr()))
            .unwrap_or(std::ptr::null())
    }
    #[unsafe(no_mangle)]
    pub extern "C" fn rove_result_len() -> usize {
        RESULT
            .lock()
            .ok()
            .and_then(|result| result.as_ref().map(Vec::len))
            .unwrap_or(0)
    }
}

const MAX_INPUT_BYTES: usize = 256 * 1024;
const MAX_BATCH_EVENTS: usize = 64;

#[repr(C)]
pub struct RoveBuffer {
    pub data: *mut u8,
    pub len: usize,
    pub status: i32,
}

#[derive(Deserialize)]
struct Batch {
    snapshot: Session,
    events: Vec<SessionEvent>,
}

#[unsafe(no_mangle)]
pub extern "C" fn rove_abi_version() -> u32 {
    1
}

/// Projects a bounded JSON batch. Returned bytes always belong to Rust.
///
/// # Safety
/// `data` must reference `len` readable bytes for the duration of this call.
/// Release the returned allocation exactly once using `rove_free_buffer`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rove_project_json(data: *const u8, len: usize) -> RoveBuffer {
    if data.is_null() || len == 0 || len > MAX_INPUT_BYTES {
        return error_buffer("invalid_input_size");
    }
    // The caller owns the input; this function only borrows it during the call.
    let input = unsafe { std::slice::from_raw_parts(data, len) };
    let Ok(mut batch) = serde_json::from_slice::<Batch>(input) else {
        return error_buffer("invalid_json_batch");
    };
    if batch.events.len() > MAX_BATCH_EVENTS {
        return error_buffer("too_many_events");
    }
    for event in &batch.events {
        if let Err(error) = batch.snapshot.apply(event) {
            return error_buffer(&error.to_string());
        }
    }
    match serde_json::to_vec(&batch.snapshot) {
        Ok(bytes) => owned_buffer(bytes, 0),
        Err(_) => error_buffer("serialization_failed"),
    }
}

fn error_buffer(message: &str) -> RoveBuffer {
    owned_buffer(
        serde_json::json!({ "error": message })
            .to_string()
            .into_bytes(),
        1,
    )
}

fn owned_buffer(bytes: Vec<u8>, status: i32) -> RoveBuffer {
    let boxed = bytes.into_boxed_slice();
    let len = boxed.len();
    let data = Box::into_raw(boxed) as *mut u8;
    RoveBuffer { data, len, status }
}

/// Releases a buffer returned by `rove_project_json`.
///
/// # Safety
/// Supply the exact pointer and length from one unfreed returned buffer.
/// No other allocator may free or resize that allocation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rove_free_buffer(data: *mut u8, len: usize) {
    if data.is_null() {
        return;
    }
    let slice = std::ptr::slice_from_raw_parts_mut(data, len);
    // Pointer and length originate from Box<[u8]> in owned_buffer.
    drop(unsafe { Box::from_raw(slice) });
}

#[cfg(test)]
mod tests {
    use super::*;
    use rove_core::{EventPayload, demo_session};

    fn read_and_free(buffer: RoveBuffer) -> (i32, serde_json::Value) {
        let result = unsafe {
            serde_json::from_slice(std::slice::from_raw_parts(buffer.data, buffer.len)).unwrap()
        };
        unsafe {
            rove_free_buffer(buffer.data, buffer.len);
        }
        (buffer.status, result)
    }

    #[test]
    fn foreign_boundary_projects_and_releases_owned_output() {
        let session = demo_session();
        let event = SessionEvent {
            sequence: 1,
            session_id: session.id.clone(),
            runtime_epoch: session.runtime_epoch.clone(),
            recorded_at_ms: 1,
            payload: EventPayload::OutputDelta {
                text: "native bridge".into(),
            },
        };
        let input = serde_json::json!({ "snapshot": session, "events": [event] }).to_string();
        let (status, result) =
            read_and_free(unsafe { rove_project_json(input.as_ptr(), input.len()) });
        assert_eq!(status, 0);
        assert_eq!(result["last_seq"], "1");
        assert_eq!(result["output"]["chunks"][0], "native bridge");
    }

    #[test]
    fn malformed_or_oversized_foreign_input_returns_owned_error() {
        let (status, _) = read_and_free(unsafe { rove_project_json(std::ptr::null(), 0) });
        assert_eq!(status, 1);
        let input = b"not-json";
        assert_eq!(
            read_and_free(unsafe { rove_project_json(input.as_ptr(), input.len()) }).0,
            1
        );
        assert_eq!(
            read_and_free(unsafe { rove_project_json(input.as_ptr(), MAX_INPUT_BYTES + 1) }).1["error"],
            "invalid_input_size"
        );
    }

    #[test]
    fn clients_are_isolated_and_closed_handles_cannot_be_reused() {
        let first = rove_client_open();
        let second = rove_client_open();
        assert_ne!(first, 0);
        assert_ne!(first, second);
        let select = br#"{"type":"select","task_id":"one"}"#;
        assert_eq!(
            read_and_free(unsafe { rove_client_apply(first, select.as_ptr(), select.len()) }).0,
            0
        );
        let fence = b"{ \"type\": \"fence\" }";
        assert_eq!(
            read_and_free(unsafe { rove_client_apply(second, fence.as_ptr(), fence.len()) }).0,
            1
        );
        rove_client_close(first);
        assert_eq!(
            read_and_free(unsafe { rove_client_apply(first, select.as_ptr(), select.len()) }).1["error"],
            "client_closed"
        );
        rove_client_close(second);
    }
}
