//! Zero-dependency C-ABI bridge for embedding `enchant-native` as a static library
//! (`libenchant_ios.a`) inside an iOS / Swift app.
//!
//! Runs in `ec_vm` / interpreter mode (no runtime JIT / `MAP_JIT`), keeping it
//! 100% compliant with iOS W^X restrictions.

use crate::macro_eval::EvalRuntime;
use std::ffi::{CStr, CString, c_char};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};

static G_IOS_READY: AtomicBool = AtomicBool::new(false);

fn ios_runtime() -> &'static Mutex<Option<EvalRuntime>> {
    static RT: OnceLock<Mutex<Option<EvalRuntime>>> = OnceLock::new();
    RT.get_or_init(|| Mutex::new(None))
}

/// Boot the Enchant runtime from an in-memory `ECIMG003` image (e.g. bundled `loomux.ecimg`).
/// Returns `1` on success, `0` on error.
#[no_mangle]
pub unsafe extern "C" fn enchant_ios_boot_ecimg(
    files_dir: *const c_char,
    ecimg_ptr: *const u8,
    ecimg_len: usize,
) -> i32 {
    if ecimg_ptr.is_null() || ecimg_len == 0 {
        return 0;
    }
    if !files_dir.is_null() {
        if let Ok(dir) = CStr::from_ptr(files_dir).to_str() {
            if !dir.is_empty() {
                std::env::set_var("HOME", dir);
                std::env::set_var("ENCHANT_FILES_DIR", dir);
            }
        }
    }
    crate::host_ec::init_process_clock();
    let bytes = std::slice::from_raw_parts(ecimg_ptr, ecimg_len);
    match crate::ecimg::load_ecimg(bytes) {
        Ok(rt) => {
            if let Ok(mut guard) = ios_runtime().lock() {
                *guard = Some(rt);
                G_IOS_READY.store(true, Ordering::Release);
                return 1;
            }
            0
        }
        Err(e) => {
            eprintln!("[EnchantIOS] ecimg load error: {}", e);
            0
        }
    }
}

/// Returns `1` if the on-device Enchant runtime is booted and ready, `0` otherwise.
#[no_mangle]
pub extern "C" fn enchant_ios_is_ready() -> i32 {
    if G_IOS_READY.load(Ordering::Acquire) { 1 } else { 0 }
}

/// Synchronously evaluate an Enchant expression in the booted runtime.
/// Caller must free the returned string with `enchant_ios_free_str`.
#[no_mangle]
pub unsafe extern "C" fn enchant_ios_eval(code_ptr: *const c_char) -> *mut c_char {
    let out = if code_ptr.is_null() {
        "error: null code".to_string()
    } else {
        let code = CStr::from_ptr(code_ptr).to_string_lossy().into_owned();
        let trimmed = code.trim();
        if let Ok(mut guard) = ios_runtime().lock() {
            if let Some(rt) = guard.as_mut() {
                let expr = match trimmed {
                    "" | ":help" | "help" => "(loomux.mobile/help)".to_string(),
                    ":status" => "(pr-str (loomux.mobile/status))".to_string(),
                    other => other.to_string(),
                };
                match rt.eval_source(expr.as_bytes()) {
                    Ok(v) => v.to_string(),
                    Err(e) => format!("error: {}", e),
                }
            } else {
                "error: enchant runtime not booted".to_string()
            }
        } else {
            "error: runtime lock poisoned".to_string()
        }
    };
    CString::new(out)
        .unwrap_or_else(|_| CString::new("error: interior NUL").unwrap())
        .into_raw()
}

/// Free a string previously returned by `enchant_ios_eval`.
#[no_mangle]
pub unsafe extern "C" fn enchant_ios_free_str(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}
