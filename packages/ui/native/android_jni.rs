//! Zero-dependency JNI bridge for running `enchant-native` as `libenchant_android.so`
//! directly inside an Android APK — replacing ERTS, Zig, `beam_jni.c`, and `bl_android_nif.c`.
//!
//! ABI slot indices are verified directly against Android NDK 27 `sysroot/usr/include/jni.h`.
//! On desktop Linux (tests / host runs), JNI exports still compile cleanly and the
//! `ec.android/*` runtime primitives expose an in-memory capture/mock hook so the entire
//! Android UI runtime and Pocket Harness can be exercised headlessly without an emulator.

use crate::host_ec::procs;
use crate::value::Value;
use std::ffi::{CStr, CString, c_char, c_void};
use std::sync::atomic::{AtomicBool, AtomicPtr, Ordering};
use std::sync::{Mutex, OnceLock};

// ── Raw JNI ABI types (NDK 27 jni.h, identical on arm64 & x86_64) ────────────

pub type JInt = i32;
pub type JLong = i64;
pub type JFloat = f32;
pub type JBoolean = u8;
pub type JSize = i32;
pub type JObject = *mut c_void;
pub type JClass = JObject;
pub type JString = JObject;
pub type JByteArray = JObject;
pub type JMethodID = *mut c_void;

pub type JNIEnv = *const *const *const c_void;
pub type JavaVM = *const *const *const c_void;

const JNI_OK: JInt = 0;
const JNI_EDETACHED: JInt = -2;
const JNI_VERSION_1_6: JInt = 0x0001_0006;
const JNI_ABORT: JInt = 2;

#[repr(C)]
#[derive(Copy, Clone)]
pub union JValue {
    pub z: u8,
    pub i: i32,
    pub j: i64,
    pub f: f32,
    pub d: f64,
    pub l: JObject,
}

// Verified JNINativeInterface slot indices from NDK 27 jni.h:
const SLOT_EXCEPTION_DESCRIBE: usize = 16;
const SLOT_EXCEPTION_CLEAR: usize = 17;
const SLOT_NEW_GLOBAL_REF: usize = 21;
const SLOT_DELETE_LOCAL_REF: usize = 23;
const SLOT_GET_STATIC_METHOD_ID: usize = 113;
const SLOT_CALL_STATIC_OBJECT_METHOD_A: usize = 116;
const SLOT_CALL_STATIC_VOID_METHOD_A: usize = 143;
const SLOT_GET_STRING_UTF_CHARS: usize = 169;
const SLOT_RELEASE_STRING_UTF_CHARS: usize = 170;
const SLOT_GET_ARRAY_LENGTH: usize = 171;
const SLOT_NEW_BYTE_ARRAY: usize = 176;
const SLOT_GET_BYTE_ARRAY_ELEMENTS: usize = 184;
const SLOT_RELEASE_BYTE_ARRAY_ELEMENTS: usize = 192;
const SLOT_GET_BYTE_ARRAY_REGION: usize = 200;
const SLOT_SET_BYTE_ARRAY_REGION: usize = 208;
const SLOT_EXCEPTION_CHECK: usize = 228;

// Verified JNIInvokeInterface slot indices:
const INVOKE_ATTACH_CURRENT_THREAD: usize = 4;
const INVOKE_DETACH_CURRENT_THREAD: usize = 5;
const INVOKE_GET_ENV: usize = 6;

// ── Global JNI State ─────────────────────────────────────────────────────────

static G_JVM: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
static G_BRIDGE_CLS: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
static G_BRIDGE_CALL_MID: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());

static G_UI_CLS: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
static G_UI_SET_ROOT_MID: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
static G_UI_SET_THEME_MID: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
static G_UI_CALL_MID: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());

static G_RUNTIME_UP: AtomicBool = AtomicBool::new(false);

// ── Desktop Headless Mock/Capture State (zero cost on Android) ───────────────

#[derive(Default)]
pub struct HostCapture {
    pub mock_attached: bool,
    pub last_root: Option<(String, String)>,
    pub root_count: u64,
    pub last_theme: Option<String>,
    pub ui_calls: Vec<(String, String)>,
    pub bridge_calls: Vec<String>,
}

pub fn host_capture() -> &'static Mutex<HostCapture> {
    static CAP: OnceLock<Mutex<HostCapture>> = OnceLock::new();
    CAP.get_or_init(|| Mutex::new(HostCapture::default()))
}

// ── Low-level JNI helpers ────────────────────────────────────────────────────

#[inline]
unsafe fn env_slot(env: JNIEnv, slot: usize) -> *const c_void {
    *(*env).add(slot)
}

#[inline]
unsafe fn vm_slot(vm: JavaVM, slot: usize) -> *const c_void {
    *(*vm).add(slot)
}

unsafe fn attach_thread() -> Option<(JNIEnv, bool)> {
    let vm = G_JVM.load(Ordering::Acquire) as JavaVM;
    if vm.is_null() {
        return None;
    }
    let get_env: unsafe extern "C" fn(JavaVM, *mut *mut c_void, JInt) -> JInt =
        std::mem::transmute(vm_slot(vm, INVOKE_GET_ENV));
    let mut raw_env: *mut c_void = std::ptr::null_mut();
    let r = get_env(vm, &mut raw_env, JNI_VERSION_1_6);
    if r == JNI_OK {
        return Some((raw_env as JNIEnv, false));
    }
    if r == JNI_EDETACHED {
        let attach: unsafe extern "C" fn(JavaVM, *mut *mut c_void, *mut c_void) -> JInt =
            std::mem::transmute(vm_slot(vm, INVOKE_ATTACH_CURRENT_THREAD));
        if attach(vm, &mut raw_env, std::ptr::null_mut()) == JNI_OK {
            return Some((raw_env as JNIEnv, true));
        }
    }
    None
}

unsafe fn detach_thread(attached: bool) {
    if !attached {
        return;
    }
    let vm = G_JVM.load(Ordering::Acquire) as JavaVM;
    if !vm.is_null() {
        let detach: unsafe extern "C" fn(JavaVM) -> JInt =
            std::mem::transmute(vm_slot(vm, INVOKE_DETACH_CURRENT_THREAD));
        detach(vm);
    }
}

unsafe fn jni_new_global_ref(env: JNIEnv, obj: JObject) -> JObject {
    let f: unsafe extern "C" fn(JNIEnv, JObject) -> JObject =
        std::mem::transmute(env_slot(env, SLOT_NEW_GLOBAL_REF));
    f(env, obj)
}

unsafe fn jni_delete_local_ref(env: JNIEnv, obj: JObject) {
    if obj.is_null() { return; }
    let f: unsafe extern "C" fn(JNIEnv, JObject) =
        std::mem::transmute(env_slot(env, SLOT_DELETE_LOCAL_REF));
    f(env, obj);
}

unsafe fn jni_get_static_method(env: JNIEnv, cls: JClass, name: &str, sig: &str) -> JMethodID {
    let f: unsafe extern "C" fn(JNIEnv, JClass, *const c_char, *const c_char) -> JMethodID =
        std::mem::transmute(env_slot(env, SLOT_GET_STATIC_METHOD_ID));
    let cname = CString::new(name).unwrap();
    let csig = CString::new(sig).unwrap();
    let mid = f(env, cls, cname.as_ptr(), csig.as_ptr());
    if mid.is_null() {
        jni_clear_exception(env);
    }
    mid
}

unsafe fn jni_exception_check(env: JNIEnv) -> bool {
    let f: unsafe extern "C" fn(JNIEnv) -> JBoolean =
        std::mem::transmute(env_slot(env, SLOT_EXCEPTION_CHECK));
    f(env) != 0
}

unsafe fn jni_clear_exception(env: JNIEnv) {
    let desc: unsafe extern "C" fn(JNIEnv) =
        std::mem::transmute(env_slot(env, SLOT_EXCEPTION_DESCRIBE));
    let clr: unsafe extern "C" fn(JNIEnv) =
        std::mem::transmute(env_slot(env, SLOT_EXCEPTION_CLEAR));
    desc(env);
    clr(env);
}

unsafe fn bytes_to_jbytearray(env: JNIEnv, data: &[u8]) -> JByteArray {
    let new_arr: unsafe extern "C" fn(JNIEnv, JSize) -> JByteArray =
        std::mem::transmute(env_slot(env, SLOT_NEW_BYTE_ARRAY));
    let set_reg: unsafe extern "C" fn(JNIEnv, JByteArray, JSize, JSize, *const i8) =
        std::mem::transmute(env_slot(env, SLOT_SET_BYTE_ARRAY_REGION));
    let arr = new_arr(env, data.len() as JSize);
    if !arr.is_null() && !data.is_empty() {
        set_reg(env, arr, 0, data.len() as JSize, data.as_ptr() as *const i8);
    }
    arr
}

unsafe fn jbytearray_to_bytes(env: JNIEnv, arr: JByteArray) -> Vec<u8> {
    if arr.is_null() {
        return Vec::new();
    }
    let get_len: unsafe extern "C" fn(JNIEnv, JByteArray) -> JSize =
        std::mem::transmute(env_slot(env, SLOT_GET_ARRAY_LENGTH));
    let get_reg: unsafe extern "C" fn(JNIEnv, JByteArray, JSize, JSize, *mut i8) =
        std::mem::transmute(env_slot(env, SLOT_GET_BYTE_ARRAY_REGION));
    let len = get_len(env, arr).max(0) as usize;
    let mut out = vec![0u8; len];
    if len > 0 {
        get_reg(env, arr, 0, len as JSize, out.as_mut_ptr() as *mut i8);
    }
    out
}

unsafe fn jstring_to_string(env: JNIEnv, js: JString) -> String {
    if js.is_null() {
        return String::new();
    }
    let get_utf: unsafe extern "C" fn(JNIEnv, JString, *mut JBoolean) -> *const c_char =
        std::mem::transmute(env_slot(env, SLOT_GET_STRING_UTF_CHARS));
    let rel_utf: unsafe extern "C" fn(JNIEnv, JString, *const c_char) =
        std::mem::transmute(env_slot(env, SLOT_RELEASE_STRING_UTF_CHARS));
    let ptr = get_utf(env, js, std::ptr::null_mut());
    if ptr.is_null() {
        return String::new();
    }
    let s = CStr::from_ptr(ptr).to_string_lossy().into_owned();
    rel_utf(env, js, ptr);
    s
}

unsafe fn call_static_bytes_to_bytes(
    cls: JClass,
    mid: JMethodID,
    arg: &[u8],
) -> Result<Vec<u8>, String> {
    if cls.is_null() || mid.is_null() {
        return Err("android bridge not attached".into());
    }
    let (env, attached) = attach_thread().ok_or("no JNI env")?;
    let jarg = bytes_to_jbytearray(env, arg);
    if jarg.is_null() {
        detach_thread(attached);
        return Err("JNI NewByteArray OOM".into());
    }
    let call_obj: unsafe extern "C" fn(JNIEnv, JClass, JMethodID, *const JValue) -> JObject =
        std::mem::transmute(env_slot(env, SLOT_CALL_STATIC_OBJECT_METHOD_A));
    let args = [JValue { l: jarg }];
    let jres = call_obj(env, cls, mid, args.as_ptr());
    let out = if jni_exception_check(env) {
        jni_clear_exception(env);
        Err("JVM bridge call threw exception".into())
    } else if jres.is_null() {
        Err("JVM bridge call returned null".into())
    } else {
        let bytes = jbytearray_to_bytes(env, jres);
        jni_delete_local_ref(env, jres);
        Ok(bytes)
    };
    jni_delete_local_ref(env, jarg);
    detach_thread(attached);
    out
}

unsafe fn call_static_void_bytes2(
    cls: JClass,
    mid: JMethodID,
    a: &[u8],
    b: &[u8],
) -> Result<(), String> {
    if cls.is_null() || mid.is_null() {
        return Err("android UI bridge not attached".into());
    }
    let (env, attached) = attach_thread().ok_or("no JNI env")?;
    let ja = bytes_to_jbytearray(env, a);
    let jb = bytes_to_jbytearray(env, b);
    let call_void: unsafe extern "C" fn(JNIEnv, JClass, JMethodID, *const JValue) =
        std::mem::transmute(env_slot(env, SLOT_CALL_STATIC_VOID_METHOD_A));
    let args = [JValue { l: ja }, JValue { l: jb }];
    call_void(env, cls, mid, args.as_ptr());
    let out = if jni_exception_check(env) {
        jni_clear_exception(env);
        Err("JVM UI call threw exception".into())
    } else {
        Ok(())
    };
    jni_delete_local_ref(env, ja);
    jni_delete_local_ref(env, jb);
    detach_thread(attached);
    out
}

// ── Public Rust API used by host_ec.rs (`ec.android/*`) & tls_ec.rs ──────────

pub fn is_attached() -> bool {
    let real = !G_BRIDGE_CLS.load(Ordering::Acquire).is_null()
        && !G_BRIDGE_CALL_MID.load(Ordering::Acquire).is_null();
    real || host_capture().lock().unwrap().mock_attached
}

pub fn bridge_call(req_json: &[u8]) -> Result<Vec<u8>, String> {
    let cls = G_BRIDGE_CLS.load(Ordering::Acquire);
    let mid = G_BRIDGE_CALL_MID.load(Ordering::Acquire);
    if !cls.is_null() && !mid.is_null() {
        return unsafe { call_static_bytes_to_bytes(cls, mid, req_json) };
    }
    let mut cap = host_capture().lock().unwrap();
    if cap.mock_attached {
        cap.bridge_calls.push(String::from_utf8_lossy(req_json).into_owned());
        return Ok(br#"{"ok":true}"#.to_vec());
    }
    Err("not_on_android".into())
}

pub fn set_root_json(json_utf8: &[u8], transition: &str) -> Result<(), String> {
    let cls = G_UI_CLS.load(Ordering::Acquire);
    let mid = G_UI_SET_ROOT_MID.load(Ordering::Acquire);
    if !cls.is_null() && !mid.is_null() {
        return unsafe { call_static_void_bytes2(cls, mid, json_utf8, transition.as_bytes()) };
    }
    let mut cap = host_capture().lock().unwrap();
    cap.last_root = Some((
        String::from_utf8_lossy(json_utf8).into_owned(),
        transition.to_string(),
    ));
    cap.root_count += 1;
    Ok(())
}

pub fn set_theme_json(json_utf8: &[u8]) -> Result<(), String> {
    let cls = G_UI_CLS.load(Ordering::Acquire);
    let mid = G_UI_SET_THEME_MID.load(Ordering::Acquire);
    if !cls.is_null() && !mid.is_null() {
        let (env, attached) = unsafe { attach_thread() }.ok_or("no JNI env")?;
        let ja = unsafe { bytes_to_jbytearray(env, json_utf8) };
        let call_void: unsafe extern "C" fn(JNIEnv, JClass, JMethodID, *const JValue) =
            unsafe { std::mem::transmute(env_slot(env, SLOT_CALL_STATIC_VOID_METHOD_A)) };
        let args = [JValue { l: ja }];
        unsafe { call_void(env, cls, mid, args.as_ptr()) };
        let res = if unsafe { jni_exception_check(env) } {
            unsafe { jni_clear_exception(env) };
            Err("setThemeBytes threw".into())
        } else {
            Ok(())
        };
        unsafe {
            jni_delete_local_ref(env, ja);
            detach_thread(attached);
        }
        return res;
    }
    let mut cap = host_capture().lock().unwrap();
    cap.last_theme = Some(String::from_utf8_lossy(json_utf8).into_owned());
    Ok(())
}

pub fn ui_call(op: &str, payload_json: &[u8]) -> Result<Vec<u8>, String> {
    let cls = G_UI_CLS.load(Ordering::Acquire);
    let mid = G_UI_CALL_MID.load(Ordering::Acquire);
    if !cls.is_null() && !mid.is_null() {
        let mut combined = Vec::with_capacity(op.len() + 1 + payload_json.len());
        combined.extend_from_slice(op.as_bytes());
        combined.push(b'\n');
        combined.extend_from_slice(payload_json);
        return unsafe { call_static_bytes_to_bytes(cls, mid, &combined) };
    }
    let mut cap = host_capture().lock().unwrap();
    cap.ui_calls.push((
        op.to_string(),
        String::from_utf8_lossy(payload_json).into_owned(),
    ));
    Ok(br#"{"ok":true}"#.to_vec())
}

/// Send an event tuple directly to a registered Enchant actor (e.g. `:android_events` or `:android_ui`).
pub fn send_to_registered(reg_name: &str, msg: Value) -> bool {
    let target = Value::keyword(reg_name);
    let r = procs().send_in_realm(0, &target, msg);
    !r.is_nil()
}

/// Android HTTPS transport delegated to JVM `BlBridge` (`op = "http"` -> `HttpURLConnection`),
/// using Android's native truststore & TLS 1.3 with zero OpenSSL bundling.
#[cfg(target_os = "android")]
pub fn android_https_request(
    method: &str,
    url: &str,
    headers: &[(String, String)],
    body: &[u8],
    timeout_ms: u64,
) -> Result<crate::tls_ec::HttpResponse, String> {
    let mut hdr_map = Value::empty_map();
    for (k, v) in headers {
        hdr_map = hdr_map.map_assoc(Value::string(k), Value::string(v));
    }
    let req = Value::empty_map()
        .map_assoc(Value::string("op"), Value::string("http"))
        .map_assoc(Value::string("method"), Value::string(method))
        .map_assoc(Value::string("url"), Value::string(url))
        .map_assoc(Value::string("headers"), hdr_map)
        .map_assoc(Value::string("body_b64"), Value::string(&crate::host_ec::b64_encode(body)))
        .map_assoc(Value::string("timeout_ms"), Value::int(timeout_ms as i64));
    let req_json = crate::host_ec::json_encode(&req)?;
    let resp_bytes = bridge_call(req_json.as_bytes())?;
    let resp_str = String::from_utf8(resp_bytes).map_err(|e| format!("android http utf8: {}", e))?;
    let parsed = crate::host_ec::json_decode(&resp_str)?;
    let err = parsed.map_get(&Value::string("error"));
    if !err.is_nil() {
        return Err(crate::host_ec::value_to_string_loose(&err));
    }
    let ok = parsed.map_get(&Value::string("ok"));
    let status = ok.map_get(&Value::string("status")).as_int().unwrap_or(200) as u16;
    let body_b64 = crate::host_ec::value_to_string_loose(&ok.map_get(&Value::string("body_b64")));
    let body_raw = if body_b64.is_empty() {
        Vec::new()
    } else {
        crate::host_ec::b64_decode(&body_b64)?
    };
    let mut out_headers = Vec::new();
    for (k, v) in ok.map_get(&Value::string("headers")).map_entries() {
        out_headers.push((
            crate::host_ec::value_to_string_loose(&k),
            crate::host_ec::value_to_string_loose(&v),
        ));
    }
    Ok(crate::tls_ec::HttpResponse {
        status,
        reason: if status < 300 { "OK".into() } else { format!("HTTP {}", status) },
        headers: out_headers,
        body: body_raw,
    })
}


#[cfg(target_os = "android")]
fn android_log(msg: &str) {
    unsafe extern "C" {
        fn dlopen(filename: *const c_char, flags: i32) -> *mut c_void;
        fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    }
    type LogWriteFn = unsafe extern "C" fn(i32, *const c_char, *const c_char) -> i32;
    static LOG_FN: OnceLock<Option<LogWriteFn>> = OnceLock::new();
    let f = *LOG_FN.get_or_init(|| unsafe {
        let lib = dlopen(b"liblog.so\0".as_ptr() as *const c_char, 2);
        if lib.is_null() { return None; }
        let sym = dlsym(lib, b"__android_log_write\0".as_ptr() as *const c_char);
        if sym.is_null() { None } else { Some(std::mem::transmute(sym)) }
    });
    if let Some(write_fn) = f {
        if let Ok(cmsg) = CString::new(msg) {
            unsafe { write_fn(4 /* ANDROID_LOG_INFO */, b"EnchantAndroid\0".as_ptr() as *const c_char, cmsg.as_ptr()); }
        }
    }
}

#[cfg(not(target_os = "android"))]
fn android_log(msg: &str) {
    eprintln!("[EnchantAndroid] {}", msg);
}

// ── Exported JNI Entry Points (`libenchant_android.so`) ──────────────────────

#[no_mangle]
pub extern "C" fn JNI_OnLoad(vm: JavaVM, _reserved: *mut c_void) -> JInt {
    G_JVM.store(vm as *mut c_void, Ordering::Release);
    JNI_VERSION_1_6
}

#[no_mangle]
pub unsafe extern "C" fn Java_io_beamlisp_android_BlBridge_nativeRegister(
    env: JNIEnv,
    cls: JClass,
) {
    if !G_BRIDGE_CLS.load(Ordering::Acquire).is_null() {
        return;
    }
    let gref = jni_new_global_ref(env, cls);
    let mid = jni_get_static_method(env, cls, "callBytes", "([B)[B");
    G_BRIDGE_CALL_MID.store(mid, Ordering::Release);
    G_BRIDGE_CLS.store(gref, Ordering::Release);
}

#[no_mangle]
pub unsafe extern "C" fn Java_io_beamlisp_android_BlBridge_nativeEmit(
    env: JNIEnv,
    _cls: JClass,
    jtag: JString,
    jjson: JByteArray,
) -> JBoolean {
    if !G_RUNTIME_UP.load(Ordering::Acquire) {
        return 0;
    }
    let tag = jstring_to_string(env, jtag);
    let bytes = jbytearray_to_bytes(env, jjson);
    let payload = match String::from_utf8(bytes) {
        Ok(s) => Value::string(&s),
        Err(e) => Value::bytes(&e.into_bytes()),
    };
    let msg = Value::tuple(vec![Value::keyword("android"), Value::string(&tag), payload]);
    if send_to_registered("android_events", msg) { 1 } else { 0 }
}

#[no_mangle]
pub unsafe extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeRegisterUi(
    env: JNIEnv,
    cls: JClass,
) {
    let gref = jni_new_global_ref(env, cls);
    let set_root = jni_get_static_method(env, cls, "setRootJsonBytes", "([B[B)V");
    let set_theme = jni_get_static_method(env, cls, "setThemeBytes", "([B)V");
    let ui_call_mid = jni_get_static_method(env, cls, "uiCallBytes", "([B)[B");
    G_UI_SET_ROOT_MID.store(set_root, Ordering::Release);
    G_UI_SET_THEME_MID.store(set_theme, Ordering::Release);
    G_UI_CALL_MID.store(ui_call_mid, Ordering::Release);
    G_UI_CLS.store(gref, Ordering::Release);
}

/// Boots the entire Enchant-Native runtime from an in-memory `ECIMG003` image
/// (e.g. read straight from `assets/app.ecimg`) and calls `(android.app/start! app-ns)`.
#[no_mangle]
pub unsafe extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeStartImage(
    env: JNIEnv,
    _cls: JClass,
    jfiles_dir: JString,
    jecimg: JByteArray,
    japp_ns: JString,
) -> JBoolean {
    let files_dir = jstring_to_string(env, jfiles_dir);
    let ecimg_bytes = jbytearray_to_bytes(env, jecimg);
    let app_ns = jstring_to_string(env, japp_ns);
    if ecimg_bytes.is_empty() {
        return 0;
    }
    if !files_dir.is_empty() {
        std::env::set_var("HOME", &files_dir);
        std::env::set_var("MOB_DATA_DIR", &files_dir);
        std::env::set_var("PH_DATA_DIR", &files_dir);
        std::env::set_var("ENCHANT_FILES_DIR", &files_dir);
    }
    android_log(&format!("nativeStartImage: app={} ecimg_bytes={} files_dir={}", app_ns, ecimg_bytes.len(), files_dir));
    crate::host_ec::init_process_clock();
    let res = std::thread::Builder::new()
        .name("enchant-android-main".into())
        .stack_size(4 * 1024 * 1024)
        .spawn(move || {
            let t0 = std::time::Instant::now();
            match crate::ecimg::load_ecimg(&ecimg_bytes) {
                Ok(mut rt) => {
                    let load_ms = t0.elapsed().as_secs_f64() * 1000.0;
                    android_log(&format!("ECIMG003 loaded in {:.2} ms", load_ms));
                    G_RUNTIME_UP.store(true, Ordering::Release);
                    let boot_src = format!(
                        "(do (try (android.events/start!) (catch _ nil)) (try (android.debug/start! 19742) (catch _ nil)) (android.app/start! '{}))",
                        app_ns
                    );
                    match rt.eval_source(boot_src.as_bytes()) {
                        Ok(_) => android_log(&format!("booted {} in {:.2} ms total", app_ns, t0.elapsed().as_secs_f64() * 1000.0)),
                        Err(e) => android_log(&format!("boot error: {}", e)),
                    }
                    loop {
                        std::thread::sleep(std::time::Duration::from_secs(3600));
                    }
                }
                Err(e) => {
                    android_log(&format!("ecimg load error: {}", e));
                }
            }
        });
    if res.is_ok() { 1 } else { 0 }
}

// ── UI Event Delivery (Compose → `:android_ui` actor) ────────────────────────

#[no_mangle]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeSendTap(
    _env: JNIEnv, _cls: JClass, handle: JInt,
) {
    send_to_registered("android_ui", Value::tuple(vec![Value::keyword("ui_tap"), Value::int(handle as i64)]));
}

#[no_mangle]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeSendLongPress(
    _env: JNIEnv, _cls: JClass, handle: JInt,
) {
    send_to_registered("android_ui", Value::tuple(vec![Value::keyword("ui_long_press"), Value::int(handle as i64)]));
}

#[no_mangle]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeSendDoubleTap(
    _env: JNIEnv, _cls: JClass, handle: JInt,
) {
    send_to_registered("android_ui", Value::tuple(vec![Value::keyword("ui_double_tap"), Value::int(handle as i64)]));
}

#[no_mangle]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeSendDismiss(
    _env: JNIEnv, _cls: JClass, handle: JInt,
) {
    send_to_registered("android_ui", Value::tuple(vec![Value::keyword("ui_dismiss"), Value::int(handle as i64)]));
}

#[no_mangle]
pub unsafe extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeSendChangeStr(
    env: JNIEnv, _cls: JClass, handle: JInt, jval: JByteArray,
) {
    let s = String::from_utf8_lossy(&jbytearray_to_bytes(env, jval)).into_owned();
    send_to_registered(
        "android_ui",
        Value::tuple(vec![Value::keyword("ui_change"), Value::int(handle as i64), Value::string(&s)]),
    );
}

#[no_mangle]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeSendChangeBool(
    _env: JNIEnv, _cls: JClass, handle: JInt, val: JBoolean,
) {
    send_to_registered(
        "android_ui",
        Value::tuple(vec![Value::keyword("ui_change"), Value::int(handle as i64), Value::bool(val != 0)]),
    );
}

#[no_mangle]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeSendChangeFloat(
    _env: JNIEnv, _cls: JClass, handle: JInt, val: JFloat,
) {
    send_to_registered(
        "android_ui",
        Value::tuple(vec![Value::keyword("ui_change"), Value::int(handle as i64), Value::float(val as f64)]),
    );
}

#[no_mangle]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeSendFocus(
    _env: JNIEnv, _cls: JClass, handle: JInt,
) {
    send_to_registered("android_ui", Value::tuple(vec![Value::keyword("ui_focus"), Value::int(handle as i64)]));
}

#[no_mangle]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeSendBlur(
    _env: JNIEnv, _cls: JClass, handle: JInt,
) {
    send_to_registered("android_ui", Value::tuple(vec![Value::keyword("ui_blur"), Value::int(handle as i64)]));
}

#[no_mangle]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeSendSubmit(
    _env: JNIEnv, _cls: JClass, handle: JInt,
) {
    send_to_registered("android_ui", Value::tuple(vec![Value::keyword("ui_submit"), Value::int(handle as i64)]));
}

#[no_mangle]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeHandleBack(
    _env: JNIEnv, _cls: JClass,
) {
    send_to_registered("android_ui", Value::keyword("ui_back"));
}

#[no_mangle]
pub unsafe extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeNotifyConnectivity(
    env: JNIEnv, _cls: JClass, online: JBoolean, jtransport: JString, expensive: JBoolean, validated: JBoolean,
) {
    let transport = jstring_to_string(env, jtransport);
    let m = Value::empty_map()
        .map_assoc(Value::keyword("online"), Value::bool(online != 0))
        .map_assoc(Value::keyword("transport"), Value::keyword(&transport))
        .map_assoc(Value::keyword("expensive"), Value::bool(expensive != 0))
        .map_assoc(Value::keyword("validated"), Value::bool(validated != 0));
    send_to_registered("android_ui", Value::tuple(vec![Value::keyword("ui_connectivity"), m]));
}

#[no_mangle]
pub unsafe extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeNotifyOrientation(
    env: JNIEnv, _cls: JClass, jorient: JString,
) {
    let o = jstring_to_string(env, jorient);
    send_to_registered("android_ui", Value::tuple(vec![Value::keyword("ui_orientation"), Value::keyword(&o)]));
}

#[no_mangle]
pub unsafe extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeDeliverDeviceEvent(
    env: JNIEnv, _cls: JClass, jkind: JString, jjson: JByteArray,
) {
    let kind = jstring_to_string(env, jkind);
    let json = String::from_utf8_lossy(&jbytearray_to_bytes(env, jjson)).into_owned();
    send_to_registered(
        "android_ui",
        Value::tuple(vec![Value::keyword("ui_device_event"), Value::keyword(&kind), Value::string(&json)]),
    );
}

// ── Unified OpenGL ES 3.0 Surface JNI Hooks (`gl_ec.rs`) ────────────────────

#[cfg(target_os = "android")]
unsafe fn android_native_window_from_surface(env: JNIEnv, surface: JObject) -> *mut c_void {
    unsafe extern "C" {
        fn dlopen(filename: *const c_char, flags: i32) -> *mut c_void;
        fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    }
    let lib = unsafe { dlopen(b"libandroid.so\0".as_ptr() as *const c_char, 2) };
    if lib.is_null() { return std::ptr::null_mut(); }
    let sym = unsafe { dlsym(lib, b"ANativeWindow_fromSurface\0".as_ptr() as *const c_char) };
    if sym.is_null() { return std::ptr::null_mut(); }
    let f: unsafe extern "C" fn(JNIEnv, JObject) -> *mut c_void = unsafe { std::mem::transmute(sym) };
    unsafe { f(env, surface) }
}

#[unsafe(no_mangle)]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeGlAttach(
    env: JNIEnv,
    _cls: JClass,
    surface: JObject,
    width: JInt,
    height: JInt,
    density: JFloat,
) -> JBoolean {
    #[cfg(target_os = "android")]
    {
        let win = unsafe { android_native_window_from_surface(env, surface) };
        if win.is_null() { return 0; }
        crate::gl_ec::set_text_rasterizer(android_rasterize_text);
        if crate::gl_ec::attach_native_window(win as usize, width, height, density) { 1 } else { 0 }
    }
    #[cfg(not(target_os = "android"))]
    {
        let _ = (env, surface, width, height, density);
        0
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeGlResize(
    _env: JNIEnv,
    _cls: JClass,
    width: JInt,
    height: JInt,
    density: JFloat,
) {
    crate::gl_ec::resize_viewport(width, height, density);
}

#[unsafe(no_mangle)]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeGlDetach(
    _env: JNIEnv,
    _cls: JClass,
) {
    crate::gl_ec::detach_native_window();
}

#[unsafe(no_mangle)]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeGlUploadFont(
    env: JNIEnv,
    _cls: JClass,
    pixels_arr: JByteArray,
    width: JInt,
    height: JInt,
    cols: JInt,
    rows: JInt,
    advances_json: JByteArray,
) {
    let pixels = unsafe { jbytearray_to_bytes(env, pixels_arr) };
    let adv_bytes = unsafe { jbytearray_to_bytes(env, advances_json) };
    let adv_str = String::from_utf8_lossy(&adv_bytes);
    let advs: Vec<f32> = adv_str
        .split(',')
        .filter_map(|s| s.trim().parse::<f32>().ok())
        .collect();
    if !pixels.is_empty() && width > 0 && height > 0 {
        crate::gl_ec::upload_font_atlas(pixels, width, height, cols, rows, &advs);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn Java_io_beamlisp_android_EnchantHost_nativeGlTouch(
    _env: JNIEnv,
    _cls: JClass,
    action: JInt,
    x_dp: JFloat,
    y_dp: JFloat,
) {
    crate::gl_ec::on_touch(action, x_dp, y_dp);
    let act_kw = match action {
        0 => "down",
        1 => "move",
        2 => "up",
        3 => "long_press",
        _ => "cancel",
    };
    let msg = Value::tuple(vec![
        Value::keyword("gl_touch"),
        Value::keyword(act_kw),
        Value::float(x_dp as f64),
        Value::float(y_dp as f64),
    ]);
    send_to_registered("android_ui", msg);
}

fn android_rasterize_text(text: &str, size_px: i32, weight: i32, argb: i32) -> Option<(i32, i32, Vec<u8>)> {
    let cls = G_UI_CLS.load(Ordering::Acquire);
    if cls.is_null() { return None; }
    unsafe {
        let (env, attached) = attach_thread()?;
        let mid = jni_get_static_method(env, cls, "rasterizeTextRun", "([BIII)[B");
        if mid.is_null() {
            if jni_exception_check(env) { jni_clear_exception(env); }
            detach_thread(attached);
            return None;
        }
        let jbytes = bytes_to_jbytearray(env, text.as_bytes());
        if jbytes.is_null() { detach_thread(attached); return None; }
        let call_obj: unsafe extern "C" fn(JNIEnv, JClass, JMethodID, *const JValue) -> JObject =
            std::mem::transmute(env_slot(env, SLOT_CALL_STATIC_OBJECT_METHOD_A));
        let args = [
            JValue { l: jbytes },
            JValue { i: size_px },
            JValue { i: weight },
            JValue { i: argb },
        ];
        let jres = call_obj(env, cls, mid, args.as_ptr());
        let out = if jni_exception_check(env) {
            jni_clear_exception(env);
            None
        } else if jres.is_null() {
            None
        } else {
            let raw = jbytearray_to_bytes(env, jres);
            jni_delete_local_ref(env, jres);
            if raw.len() >= 8 {
                let w = i32::from_be_bytes([raw[0], raw[1], raw[2], raw[3]]);
                let h = i32::from_be_bytes([raw[4], raw[5], raw[6], raw[7]]);
                if w > 0 && h > 0 && raw.len() >= 8 + (w * h * 4) as usize {
                    Some((w, h, raw[8..8 + (w * h * 4) as usize].to_vec()))
                } else { None }
            } else { None }
        };
        jni_delete_local_ref(env, jbytes);
        detach_thread(attached);
        out
    }
}
