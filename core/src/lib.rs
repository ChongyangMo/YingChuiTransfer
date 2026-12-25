mod engine;
mod receive;
mod send;
mod storage;
mod types;

use engine::Engine;
use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    ffi::{c_char, CStr, CString},
    sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock},
    time::Duration,
};
use types::{Command, Config};

const MAX_EVENT_QUEUE: usize = 2048;

static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
static CURRENT: Mutex<Option<Arc<Engine>>> = Mutex::new(None);
static EVENTS: Mutex<VecDeque<Value>> = Mutex::new(VecDeque::new());
static EVENTS_READY: Condvar = Condvar::new();
static LIFECYCLE: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

pub(crate) fn lock_mutex<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

fn runtime() -> &'static tokio::runtime::Runtime {
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("传输线程初始化失败")
    })
}

pub(crate) fn emit(value: Value) {
    let mut events = lock_mutex(&EVENTS);
    if value["type"] == "devices" {
        if let Some(old) = events.iter_mut().find(|v| v["type"] == "devices") {
            *old = value;
            drop(events);
            EVENTS_READY.notify_all();
            return;
        }
    }
    if value["type"] == "progress" {
        let id = &value["id"];
        if let Some(old) = events
            .iter_mut()
            .find(|v| v["type"] == "progress" && &v["id"] == id)
        {
            *old = value;
            drop(events);
            EVENTS_READY.notify_all();
            return;
        }
    }
    if events.len() >= MAX_EVENT_QUEUE {
        if let Some(index) = events
            .iter()
            .position(|v| v["type"] == "progress" || v["type"] == "devices")
        {
            events.remove(index);
        } else {
            events.pop_front();
        }
    }
    events.push_back(value);
    drop(events);
    EVENTS_READY.notify_all();
}

pub(crate) fn fail(context: &str, error: impl std::fmt::Display) {
    emit(json!({"type": "error", "message": format!("{context}：{error}")}));
}

unsafe fn read_json(ptr: *const c_char) -> anyhow::Result<Value> {
    anyhow::ensure!(!ptr.is_null(), "参数不能为空");
    Ok(serde_json::from_slice(CStr::from_ptr(ptr).to_bytes())?)
}

fn value_to_c_string(value: &Value) -> *mut c_char {
    let serialized = value.to_string();
    match CString::new(serialized) {
        Ok(cstring) => cstring.into_raw(),
        Err(_) => {
            let cleaned = value.to_string().replace('\0', "");
            CString::new(cleaned)
                .map(CString::into_raw)
                .unwrap_or(std::ptr::null_mut())
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn qt_start(ptr: *const c_char) {
    let config = read_json(ptr).and_then(|v| Ok(serde_json::from_value::<Config>(v)?));
    match config {
        Err(err) => fail("配置读取失败", err),
        Ok(config) => {
            runtime().spawn(async move {
                let _guard = LIFECYCLE.lock().await;
                let previous = lock_mutex(&CURRENT).take();
                if let Some(previous) = previous {
                    previous.stop().await;
                }
                match Engine::start(config).await {
                    Ok(engine) => {
                        *lock_mutex(&CURRENT) = Some(engine);
                    }
                    Err(err) => fail("启动失败", err),
                }
            });
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn qt_command(ptr: *const c_char) {
    let command = match read_json(ptr).and_then(|v| Ok(serde_json::from_value::<Command>(v)?)) {
        Ok(command) => command,
        Err(err) => {
            fail("操作失败", err);
            return;
        }
    };
    let engine = lock_mutex(&CURRENT).clone();
    if let Some(engine) = engine {
        runtime().spawn(async move {
            if let Err(err) = engine.command(command).await {
                fail("操作失败", err);
            }
        });
    } else {
        fail("操作失败", "传输服务尚未启动");
    }
}

#[no_mangle]
pub extern "C" fn qt_stop() {
    runtime().spawn(async {
        let _guard = LIFECYCLE.lock().await;
        let engine = lock_mutex(&CURRENT).take();
        if let Some(engine) = engine {
            engine.stop().await;
        }
    });
    EVENTS_READY.notify_all();
}

#[no_mangle]
pub extern "C" fn qt_stop_wait(timeout_ms: u32) {
    let timeout = Duration::from_millis(timeout_ms as u64);
    let (tx, rx) = std::sync::mpsc::channel();
    runtime().spawn(async move {
        let _guard = LIFECYCLE.lock().await;
        let engine = lock_mutex(&CURRENT).take();
        if let Some(engine) = engine {
            engine.stop().await;
        }
        let _ = tx.send(());
    });
    EVENTS_READY.notify_all();
    let _ = rx.recv_timeout(timeout);
}

#[no_mangle]
pub extern "C" fn qt_wait(timeout_ms: u32) -> i32 {
    let events = lock_mutex(&EVENTS);
    if !events.is_empty() {
        return 1;
    }
    let duration = Duration::from_millis(timeout_ms as u64);
    let guard = match EVENTS_READY.wait_timeout(events, duration) {
        Ok((guard, _)) => guard,
        Err(poisoned) => poisoned.into_inner().0,
    };
    if guard.is_empty() {
        0
    } else {
        1
    }
}

#[no_mangle]
pub extern "C" fn qt_poll() -> *mut c_char {
    let value = lock_mutex(&EVENTS).pop_front();
    match value {
        Some(value) => value_to_c_string(&value),
        None => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn qt_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn emit_coalesces_devices_and_progress() {
        lock_mutex(&EVENTS).clear();
        emit(json!({"type": "devices", "devices": [{"id": "a"}]}));
        emit(json!({"type": "devices", "devices": [{"id": "b"}]}));
        emit(json!({"type": "progress", "id": "t1", "bytes": 10}));
        emit(json!({"type": "progress", "id": "t1", "bytes": 50}));
        emit(json!({"type": "progress", "id": "t2", "bytes": 20}));

        let queue = lock_mutex(&EVENTS);
        assert_eq!(queue.len(), 3);
        assert_eq!(queue[0]["devices"][0]["id"], "b");
        assert_eq!(queue[1]["bytes"], 50);
        assert_eq!(queue[2]["id"], "t2");
    }
}
