//! Outbound HTTP/1.1 + HTTPS (TLS 1.2/1.3) client for Enchant (`ec.http/request`).
//!
//! Zero external Cargo crates:
//! - Plain `http://` uses `std::net::TcpStream` directly (0.0 MB TLS overhead).
//! - `https://` lazily `dlopen`s the host's OpenSSL 3 `libssl.so.3` on first HTTPS
//!   request via `OnceLock`, performing full SNI, hostname verification (`SSL_set1_host`),
//!   and system CA certificate chain verification (`/etc/ssl/certs/ca-bundle.crt`).

use std::ffi::{CStr, CString, c_char, c_int, c_long, c_void};
use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::OnceLock;
use std::time::Duration;

// Minimal POSIX dynamic linker FFI (libc is already linked into every Rust binary on Linux).
unsafe extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
}

const RTLD_NOW: c_int = 2;
#[cfg(any(target_os = "macos", target_os = "ios"))]
const RTLD_GLOBAL: c_int = 0x8;
#[cfg(not(any(target_os = "macos", target_os = "ios")))]
const RTLD_GLOBAL: c_int = 0x100;
#[cfg(any(target_os = "macos", target_os = "ios"))]
const RTLD_DEFAULT: *mut c_void = -2isize as *mut c_void;
#[cfg(not(any(target_os = "macos", target_os = "ios")))]
const RTLD_DEFAULT: *mut c_void = std::ptr::null_mut();
const SSL_VERIFY_PEER: c_int = 1;
const SSL_CTRL_SET_TLSEXT_HOSTNAME: c_int = 55;
const TLSEXT_NAMETYPE_HOST_NAME: c_long = 0;
const SSL_CTRL_MODE: c_int = 33;
const SSL_MODE_AUTO_RETRY: c_long = 0x0000_0004;
const SSL_FILETYPE_PEM: c_int = 1;

struct OpenSslApi {
    tls_client_method: unsafe extern "C" fn() -> *const c_void,
    tls_server_method: unsafe extern "C" fn() -> *const c_void,
    ssl_ctx_use_certificate_chain_file: unsafe extern "C" fn(*mut c_void, *const c_char) -> c_int,
    ssl_ctx_use_privatekey_file: unsafe extern "C" fn(*mut c_void, *const c_char, c_int) -> c_int,
    ssl_accept: unsafe extern "C" fn(*mut c_void) -> c_int,
    ssl_ctx_new: unsafe extern "C" fn(*const c_void) -> *mut c_void,
    ssl_ctx_free: unsafe extern "C" fn(*mut c_void),
    ssl_ctx_set_default_verify_paths: unsafe extern "C" fn(*mut c_void) -> c_int,
    ssl_ctx_load_verify_locations:
        unsafe extern "C" fn(*mut c_void, *const c_char, *const c_char) -> c_int,
    ssl_ctx_set_verify: unsafe extern "C" fn(*mut c_void, c_int, *const c_void),
    ssl_new: unsafe extern "C" fn(*mut c_void) -> *mut c_void,
    ssl_free: unsafe extern "C" fn(*mut c_void),
    ssl_set_fd: unsafe extern "C" fn(*mut c_void, c_int) -> c_int,
    ssl_ctrl: unsafe extern "C" fn(*mut c_void, c_int, c_long, *mut c_void) -> c_long,
    ssl_set1_host: unsafe extern "C" fn(*mut c_void, *const c_char) -> c_int,
    ssl_connect: unsafe extern "C" fn(*mut c_void) -> c_int,
    ssl_write: unsafe extern "C" fn(*mut c_void, *const c_void, c_int) -> c_int,
    ssl_get_error: unsafe extern "C" fn(*mut c_void, c_int) -> c_int,
    ssl_read: unsafe extern "C" fn(*mut c_void, *mut c_void, c_int) -> c_int,
    ssl_shutdown: unsafe extern "C" fn(*mut c_void) -> c_int,
    ssl_get_verify_result: unsafe extern "C" fn(*const c_void) -> c_long,
    err_get_error: Option<unsafe extern "C" fn() -> u64>,
    err_error_string_n: Option<unsafe extern "C" fn(u64, *mut c_char, usize)>,
}

unsafe impl Send for OpenSslApi {}
unsafe impl Sync for OpenSslApi {}

static OPENSSL_API: OnceLock<Result<OpenSslApi, String>> = OnceLock::new();

fn candidate_libssl_paths() -> Vec<String> {
    let mut paths = Vec::new();
    if let Ok(p) = std::env::var("ENCHANT_LIBSSL") {
        if !p.is_empty() {
            paths.push(p);
        }
    }
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    {
        paths.push("libssl.3.dylib".to_string());
        paths.push("/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib".to_string());
        paths.push("/usr/local/opt/openssl@3/lib/libssl.3.dylib".to_string());
        paths.push("/opt/homebrew/lib/libssl.3.dylib".to_string());
        paths.push("/usr/local/lib/libssl.3.dylib".to_string());
        paths.push("libssl.dylib".to_string());
    }
    #[cfg(not(any(target_os = "macos", target_os = "ios")))]
    {
        paths.push("libssl.so.3".to_string());
        paths.push("/run/current-system/sw/lib/libssl.so.3".to_string());
        paths.push("/usr/lib/libssl.so.3".to_string());
        paths.push("/usr/lib/x86_64-linux-gnu/libssl.so.3".to_string());
        paths.push("/usr/lib/aarch64-linux-gnu/libssl.so.3".to_string());
    }
    // NixOS store discovery (deterministic newest match)
    if let Ok(rd) = std::fs::read_dir("/nix/store") {
        let mut nix_hits: Vec<String> = rd
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                if name.contains("-openssl-3.") && !name.ends_with("-dev") && !name.ends_with("-bin") && !name.ends_with("-man") {
                    let p = e.path().join("lib/libssl.so.3");
                    if p.exists() {
                        return Some(p.to_string_lossy().into_owned());
                    }
                }
                None
            })
            .collect();
        nix_hits.sort();
        nix_hits.reverse();
        paths.extend(nix_hits);
    }
    paths
}

fn load_openssl() -> Result<&'static OpenSslApi, String> {
    let res = OPENSSL_API.get_or_init(|| unsafe {
        let mut handle: *mut c_void = std::ptr::null_mut();
        let mut crypto_handle: *mut c_void = std::ptr::null_mut();
        for path in candidate_libssl_paths() {
            // Also try loading sibling libcrypto first so symbols resolve cleanly
            if let Some(parent) = std::path::Path::new(&path).parent() {
                #[cfg(any(target_os = "macos", target_os = "ios"))]
                let crypto_name = "libcrypto.3.dylib";
                #[cfg(not(any(target_os = "macos", target_os = "ios")))]
                let crypto_name = "libcrypto.so.3";
                let crypto_p = parent.join(crypto_name);
                if crypto_p.exists() {
                    if let Ok(cs) = CString::new(crypto_p.to_string_lossy().as_bytes()) {
                        let ch = dlopen(cs.as_ptr(), RTLD_NOW | RTLD_GLOBAL);
                        if !ch.is_null() {
                            crypto_handle = ch;
                        }
                    }
                }
            }
            if let Ok(cs) = CString::new(path.as_bytes()) {
                let h = dlopen(cs.as_ptr(), RTLD_NOW | RTLD_GLOBAL);
                if !h.is_null() {
                    handle = h;
                    break;
                }
            }
        }
        if handle.is_null() {
            return Err("tls: unable to dlopen libssl.so.3".into());
        }
        macro_rules! load_sym {
            ($h:expr, $name:literal) => {{
                let cname = CString::new($name).unwrap();
                let ptr = dlsym($h, cname.as_ptr());
                if ptr.is_null() {
                    return Err(format!("tls: missing OpenSSL symbol {}", $name));
                }
                std::mem::transmute(ptr)
            }};
        }
        let err_h = if !crypto_handle.is_null() { crypto_handle } else { handle };
        let err_get_error = {
            let p = dlsym(err_h, CString::new("ERR_get_error").unwrap().as_ptr());
            if p.is_null() { None } else { Some(std::mem::transmute(p)) }
        };
        let err_error_string_n = {
            let p = dlsym(err_h, CString::new("ERR_error_string_n").unwrap().as_ptr());
            if p.is_null() { None } else { Some(std::mem::transmute(p)) }
        };
        Ok(OpenSslApi {
            tls_client_method: load_sym!(handle, "TLS_client_method"),
            tls_server_method: load_sym!(handle, "TLS_server_method"),
            ssl_ctx_use_certificate_chain_file: load_sym!(handle, "SSL_CTX_use_certificate_chain_file"),
            ssl_ctx_use_privatekey_file: load_sym!(handle, "SSL_CTX_use_PrivateKey_file"),
            ssl_accept: load_sym!(handle, "SSL_accept"),
            ssl_ctx_new: load_sym!(handle, "SSL_CTX_new"),
            ssl_ctx_free: load_sym!(handle, "SSL_CTX_free"),
            ssl_ctx_set_default_verify_paths: load_sym!(handle, "SSL_CTX_set_default_verify_paths"),
            ssl_ctx_load_verify_locations: load_sym!(handle, "SSL_CTX_load_verify_locations"),
            ssl_ctx_set_verify: load_sym!(handle, "SSL_CTX_set_verify"),
            ssl_new: load_sym!(handle, "SSL_new"),
            ssl_free: load_sym!(handle, "SSL_free"),
            ssl_set_fd: load_sym!(handle, "SSL_set_fd"),
            ssl_ctrl: load_sym!(handle, "SSL_ctrl"),
            ssl_set1_host: load_sym!(handle, "SSL_set1_host"),
            ssl_connect: load_sym!(handle, "SSL_connect"),
            ssl_write: load_sym!(handle, "SSL_write"),
            ssl_get_error: load_sym!(handle, "SSL_get_error"),
            ssl_read: load_sym!(handle, "SSL_read"),
            ssl_shutdown: load_sym!(handle, "SSL_shutdown"),
            ssl_get_verify_result: load_sym!(handle, "SSL_get_verify_result"),
            err_get_error,
            err_error_string_n,
        })
    });
    res.as_ref().map_err(|e| e.clone())
}

fn openssl_last_error(api: &OpenSslApi) -> String {
    if let (Some(get_err), Some(err_str)) = (api.err_get_error, api.err_error_string_n) {
        unsafe {
            let code = get_err();
            if code != 0 {
                let mut buf = [0u8; 256];
                err_str(code, buf.as_mut_ptr() as *mut c_char, buf.len());
                return CStr::from_ptr(buf.as_ptr() as *const c_char)
                    .to_string_lossy()
                    .into_owned();
            }
        }
    }
    "unknown TLS error".into()
}

struct TlsStream {
    api: &'static OpenSslApi,
    ctx: *mut c_void,
    ssl: *mut c_void,
    _tcp: TcpStream,
}

impl TlsStream {
    fn connect(tcp: TcpStream, host: &str, verify_peer: bool) -> Result<Self, String> {
        use std::os::fd::AsRawFd;
        let api = load_openssl()?;
        unsafe {
            let method = (api.tls_client_method)();
            if method.is_null() {
                return Err("tls: TLS_client_method returned null".into());
            }
            let ctx = (api.ssl_ctx_new)(method);
            if ctx.is_null() {
                return Err("tls: SSL_CTX_new failed".into());
            }
            if verify_peer {
                (api.ssl_ctx_set_default_verify_paths)(ctx);
                for ca_path in &[
                    "/etc/ssl/certs/ca-bundle.crt",
                    "/etc/ssl/certs/ca-certificates.crt",
                    "/etc/pki/tls/certs/ca-bundle.crt",
                ] {
                    if std::path::Path::new(ca_path).exists() {
                        if let Ok(cs) = CString::new(*ca_path) {
                            (api.ssl_ctx_load_verify_locations)(ctx, cs.as_ptr(), std::ptr::null());
                            break;
                        }
                    }
                }
                (api.ssl_ctx_set_verify)(ctx, SSL_VERIFY_PEER, std::ptr::null());
            }
            let ssl = (api.ssl_new)(ctx);
            if ssl.is_null() {
                (api.ssl_ctx_free)(ctx);
                return Err("tls: SSL_new failed".into());
            }
            (api.ssl_ctrl)(ssl, SSL_CTRL_MODE, SSL_MODE_AUTO_RETRY, std::ptr::null_mut());
            let host_c = CString::new(host).map_err(|_| "tls: invalid host")?;
            (api.ssl_ctrl)(
                ssl,
                SSL_CTRL_SET_TLSEXT_HOSTNAME,
                TLSEXT_NAMETYPE_HOST_NAME,
                host_c.as_ptr() as *mut c_void,
            );
            if verify_peer {
                (api.ssl_set1_host)(ssl, host_c.as_ptr());
            }
            if (api.ssl_set_fd)(ssl, tcp.as_raw_fd()) != 1 {
                (api.ssl_free)(ssl);
                (api.ssl_ctx_free)(ctx);
                return Err("tls: SSL_set_fd failed".into());
            }
            let rc = (api.ssl_connect)(ssl);
            if rc != 1 {
                let vr = (api.ssl_get_verify_result)(ssl);
                let msg = openssl_last_error(api);
                (api.ssl_free)(ssl);
                (api.ssl_ctx_free)(ctx);
                return Err(format!("tls: handshake failed (verify={}): {}", vr, msg));
            }
            Ok(Self { api, ctx, ssl, _tcp: tcp })
        }
    }

    fn write_all_tls(&mut self, mut buf: &[u8]) -> Result<(), String> {
        while !buf.is_empty() {
            let chunk = buf.len().min(16384) as c_int;
            let n = unsafe { (self.api.ssl_write)(self.ssl, buf.as_ptr() as *const c_void, chunk) };
            if n <= 0 {
                return Err(format!("tls: write failed: {}", openssl_last_error(self.api)));
            }
            buf = &buf[n as usize..];
        }
        Ok(())
    }

    fn read_to_end_tls(&mut self, out: &mut Vec<u8>) -> Result<(), String> {
        let mut buf = [0u8; 16384];
        loop {
            let n = unsafe { (self.api.ssl_read)(self.ssl, buf.as_mut_ptr() as *mut c_void, buf.len() as c_int) };
            if n > 0 {
                out.extend_from_slice(&buf[..n as usize]);
            } else {
                break;
            }
        }
        Ok(())
    }
}

impl Drop for TlsStream {
    fn drop(&mut self) {
        unsafe {
            (self.api.ssl_shutdown)(self.ssl);
            (self.api.ssl_free)(self.ssl);
            (self.api.ssl_ctx_free)(self.ctx);
        }
    }
}

pub struct HttpResponse {
    pub status: u16,
    pub reason: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

struct ParsedUrl {
    https: bool,
    host: String,
    port: u16,
    path: String,
    host_header: String,
}

fn parse_url(url: &str) -> Result<ParsedUrl, String> {
    let (https, rest) = if let Some(r) = url.strip_prefix("https://") {
        (true, r)
    } else if let Some(r) = url.strip_prefix("http://") {
        (false, r)
    } else {
        return Err(format!("http: unsupported URL scheme: {}", url));
    };
    let (authority, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => match rest.find('?') {
            Some(i) => (&rest[..i], &rest[i..]),
            None => (rest, "/"),
        },
    };
    let path_str = if path.starts_with('?') {
        format!("/{}", path)
    } else {
        path.to_string()
    };
    let default_port = if https { 443u16 } else { 80u16 };
    let (host, port) = if authority.starts_with('[') {
        if let Some(end) = authority.find(']') {
            let h = &authority[1..end];
            let p = authority[end + 1..]
                .strip_prefix(':')
                .and_then(|s| s.parse::<u16>().ok())
                .unwrap_or(default_port);
            (h.to_string(), p)
        } else {
            return Err("http: malformed IPv6 host".into());
        }
    } else if let Some((h, p_str)) = authority.rsplit_once(':') {
        let p = p_str.parse::<u16>().map_err(|_| "http: invalid port")?;
        (h.to_string(), p)
    } else {
        (authority.to_string(), default_port)
    };
    let host_header = if port == default_port {
        host.clone()
    } else {
        format!("{}:{}", host, port)
    };
    Ok(ParsedUrl { https, host, port, path: path_str, host_header })
}

fn decode_chunked(data: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos < data.len() {
        let line_end = data[pos..]
            .windows(2)
            .position(|w| w == b"\r\n")
            .ok_or("http: malformed chunked encoding")?;
        let size_str = std::str::from_utf8(&data[pos..pos + line_end])
            .map_err(|_| "http: invalid chunk size utf8")?
            .split(';')
            .next()
            .unwrap_or("")
            .trim();
        let chunk_len = usize::from_str_radix(size_str, 16)
            .map_err(|_| format!("http: invalid chunk size '{}'", size_str))?;
        pos += line_end + 2;
        if chunk_len == 0 {
            break;
        }
        if pos + chunk_len > data.len() {
            out.extend_from_slice(&data[pos..]);
            break;
        }
        out.extend_from_slice(&data[pos..pos + chunk_len]);
        pos += chunk_len;
        if pos + 2 <= data.len() && &data[pos..pos + 2] == b"\r\n" {
            pos += 2;
        }
    }
    Ok(out)
}

pub fn http_request(
    method: &str,
    url: &str,
    headers: &[(String, String)],
    body: &[u8],
    timeout_ms: u64,
    verify_peer: bool,
) -> Result<HttpResponse, String> {
    let parsed = parse_url(url)?;
    #[cfg(target_os = "android")]
    if parsed.https {
        return crate::android_jni::android_https_request(method, url, headers, body, timeout_ms);
    }
    let addr_str = format!("{}:{}", parsed.host, parsed.port);
    let mut addrs = addr_str
        .to_socket_addrs()
        .map_err(|e| format!("http: resolve {}: {}", addr_str, e))?;
    let sock_addr = addrs
        .next()
        .ok_or_else(|| format!("http: no address for {}", addr_str))?;
    let timeout = Duration::from_millis(timeout_ms.max(100));
    let tcp = TcpStream::connect_timeout(&sock_addr, timeout)
        .map_err(|e| format!("http: connect {}: {}", addr_str, e))?;
    let _ = tcp.set_read_timeout(Some(timeout));
    let _ = tcp.set_write_timeout(Some(timeout));

    // Build HTTP/1.1 wire request
    let mut req = Vec::with_capacity(256 + body.len());
    req.extend_from_slice(format!("{} {} HTTP/1.1\r\n", method.to_uppercase(), parsed.path).as_bytes());
    let has_hdr = |name: &str| headers.iter().any(|(k, _)| k.eq_ignore_ascii_case(name));
    if !has_hdr("host") {
        req.extend_from_slice(format!("Host: {}\r\n", parsed.host_header).as_bytes());
    }
    if !has_hdr("user-agent") {
        req.extend_from_slice(b"User-Agent: runtime/0.1\r\n");
    }
    if !has_hdr("connection") {
        req.extend_from_slice(b"Connection: close\r\n");
    }
    if !has_hdr("accept-encoding") {
        req.extend_from_slice(b"Accept-Encoding: gzip, identity\r\n");
    }
    if (!body.is_empty() || matches!(method.to_uppercase().as_str(), "POST" | "PUT" | "PATCH"))
        && !has_hdr("content-length")
    {
        req.extend_from_slice(format!("Content-Length: {}\r\n", body.len()).as_bytes());
    }
    for (k, v) in headers {
        req.extend_from_slice(format!("{}: {}\r\n", k, v).as_bytes());
    }
    req.extend_from_slice(b"\r\n");
    req.extend_from_slice(body);

    let mut raw = Vec::new();
    if parsed.https {
        let mut tls = TlsStream::connect(tcp, &parsed.host, verify_peer)?;
        tls.write_all_tls(&req)?;
        tls.read_to_end_tls(&mut raw)?;
    } else {
        let mut tcp = tcp;
        tcp.write_all(&req).map_err(|e| format!("http: write: {}", e))?;
        let _ = tcp.read_to_end(&mut raw);
    }

    let hdr_end = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| format!("http: malformed response ({} bytes)", raw.len()))?;
    let head_str = String::from_utf8_lossy(&raw[..hdr_end]);
    let mut lines = head_str.split("\r\n");
    let status_line = lines.next().ok_or("http: empty status line")?;
    let mut sp = status_line.splitn(3, ' ');
    let _ver = sp.next().unwrap_or("HTTP/1.1");
    let status: u16 = sp
        .next()
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| format!("http: invalid status line '{}'", status_line))?;
    let reason = sp.next().unwrap_or("OK").to_string();

    let mut resp_headers = Vec::new();
    let mut chunked = false;
    let mut is_gzip = false;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let kl = k.trim().to_ascii_lowercase();
            let vt = v.trim().to_string();
            if kl == "transfer-encoding" && vt.to_ascii_lowercase().contains("chunked") {
                chunked = true;
            }
            if kl == "content-encoding" && vt.to_ascii_lowercase().contains("gzip") {
                is_gzip = true;
            }
            resp_headers.push((kl, vt));
        }
    }

    let body_slice = &raw[hdr_end + 4..];
    let body_raw = if chunked {
        decode_chunked(body_slice)?
    } else {
        body_slice.to_vec()
    };
    let final_body = if is_gzip && !body_raw.is_empty() {
        crate::zlib_ec::gzip_uncompress(&body_raw).unwrap_or(body_raw)
    } else {
        body_raw
    };

    Ok(HttpResponse { status, reason, headers: resp_headers, body: final_body })
}


// ============================================================================
// Server-side TLS stream (`ec.tls/handshake`, used by `:ssl` / service-gateway)
// ============================================================================

enum TlsTransport {
    Tcp(TcpStream),
    UnixBridge {
        sock: std::os::unix::net::UnixStream,
        tcp_ref: TcpStream,
    },
}

impl TlsTransport {
    fn raw_fd(&self) -> c_int {
        use std::os::fd::AsRawFd;
        match self {
            TlsTransport::Tcp(t) => t.as_raw_fd(),
            TlsTransport::UnixBridge { sock, .. } => sock.as_raw_fd(),
        }
    }
    fn set_read_timeout(&self, dur: Option<Duration>) {
        match self {
            TlsTransport::Tcp(t) => { let _ = t.set_read_timeout(dur); }
            TlsTransport::UnixBridge { sock, .. } => { let _ = sock.set_read_timeout(dur); }
        }
    }
    fn shutdown(&self) {
        match self {
            TlsTransport::Tcp(t) => { let _ = t.shutdown(std::net::Shutdown::Both); }
            TlsTransport::UnixBridge { sock, tcp_ref } => {
                let _ = sock.shutdown(std::net::Shutdown::Both);
                let _ = tcp_ref.shutdown(std::net::Shutdown::Both);
            }
        }
    }
    fn peer_addr(&self) -> Option<std::net::SocketAddr> {
        match self {
            TlsTransport::Tcp(t) => t.peer_addr().ok(),
            TlsTransport::UnixBridge { tcp_ref, .. } => tcp_ref.peer_addr().ok(),
        }
    }
    fn local_addr(&self) -> Option<std::net::SocketAddr> {
        match self {
            TlsTransport::Tcp(t) => t.local_addr().ok(),
            TlsTransport::UnixBridge { tcp_ref, .. } => tcp_ref.local_addr().ok(),
        }
    }
}

pub struct TlsServerStream {
    api: &'static OpenSslApi,
    ctx: *mut c_void,
    ssl: *mut c_void,
    transport: TlsTransport,
}

unsafe impl Send for TlsServerStream {}

impl TlsServerStream {
    pub fn handshake(
        tcp: TcpStream,
        cert_path: &str,
        key_path: &str,
        pre_bytes: Vec<u8>,
        timeout_ms: Option<u64>,
    ) -> Result<Self, String> {
        let api = load_openssl()?;
        let transport = if pre_bytes.is_empty() {
            let _ = tcp.set_read_timeout(timeout_ms.map(Duration::from_millis));
            let _ = tcp.set_write_timeout(timeout_ms.map(Duration::from_millis));
            TlsTransport::Tcp(tcp)
        } else {
            let (local_end, bridge_end) = std::os::unix::net::UnixStream::pair()
                .map_err(|e| format!("tls: socketpair failed: {}", e))?;
            let _ = local_end.set_read_timeout(timeout_ms.map(Duration::from_millis));
            let _ = local_end.set_write_timeout(timeout_ms.map(Duration::from_millis));
            let tcp_ref = tcp.try_clone().map_err(|e| format!("tls: clone tcp: {}", e))?;
            let mut tcp_r = tcp.try_clone().map_err(|e| format!("tls: clone tcp r: {}", e))?;
            let mut tcp_w = tcp;
            let _ = tcp_r.set_read_timeout(None);
            let _ = tcp_w.set_write_timeout(None);
            let mut br_w = bridge_end.try_clone().map_err(|e| format!("tls: clone pair: {}", e))?;
            let mut br_r = bridge_end;
            // Forward pre_bytes + tcp -> ssl
            std::thread::spawn(move || {
                if br_w.write_all(&pre_bytes).is_err() {
                    return;
                }
                let _ = br_w.flush();
                let mut buf = [0u8; 16384];
                loop {
                    match tcp_r.read(&mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if br_w.write_all(&buf[..n]).is_err() {
                                break;
                            }
                        }
                    }
                }
                let _ = br_w.shutdown(std::net::Shutdown::Write);
            });
            // Forward ssl -> tcp
            std::thread::spawn(move || {
                let mut buf = [0u8; 16384];
                loop {
                    match br_r.read(&mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if tcp_w.write_all(&buf[..n]).is_err() {
                                break;
                            }
                        }
                    }
                }
                let _ = tcp_w.shutdown(std::net::Shutdown::Write);
            });
            TlsTransport::UnixBridge { sock: local_end, tcp_ref }
        };

        unsafe {
            let method = (api.tls_server_method)();
            if method.is_null() {
                return Err("tls: TLS_server_method returned null".into());
            }
            let ctx = (api.ssl_ctx_new)(method);
            if ctx.is_null() {
                return Err("tls: SSL_CTX_new failed".into());
            }
            let cert_c = CString::new(cert_path).map_err(|_| "tls: invalid cert path")?;
            if (api.ssl_ctx_use_certificate_chain_file)(ctx, cert_c.as_ptr()) != 1 {
                let msg = openssl_last_error(api);
                (api.ssl_ctx_free)(ctx);
                return Err(format!("tls: cert load {}: {}", cert_path, msg));
            }
            let key_c = CString::new(key_path).map_err(|_| "tls: invalid key path")?;
            if (api.ssl_ctx_use_privatekey_file)(ctx, key_c.as_ptr(), SSL_FILETYPE_PEM) != 1 {
                let msg = openssl_last_error(api);
                (api.ssl_ctx_free)(ctx);
                return Err(format!("tls: key load {}: {}", key_path, msg));
            }
            let ssl = (api.ssl_new)(ctx);
            if ssl.is_null() {
                (api.ssl_ctx_free)(ctx);
                return Err("tls: SSL_new failed".into());
            }
            (api.ssl_ctrl)(ssl, SSL_CTRL_MODE, SSL_MODE_AUTO_RETRY, std::ptr::null_mut());
            if (api.ssl_set_fd)(ssl, transport.raw_fd()) != 1 {
                (api.ssl_free)(ssl);
                (api.ssl_ctx_free)(ctx);
                return Err("tls: SSL_set_fd failed".into());
            }
            if (api.ssl_accept)(ssl) != 1 {
                let msg = openssl_last_error(api);
                (api.ssl_free)(ssl);
                (api.ssl_ctx_free)(ctx);
                return Err(format!("tls: SSL_accept failed: {}", msg));
            }
            Ok(Self { api, ctx, ssl, transport })
        }
    }

    pub fn write_all(&mut self, mut buf: &[u8]) -> Result<(), String> {
        while !buf.is_empty() {
            let chunk = buf.len().min(16384) as c_int;
            let n = unsafe { (self.api.ssl_write)(self.ssl, buf.as_ptr() as *const c_void, chunk) };
            if n <= 0 {
                return Err(format!("tls: write failed: {}", openssl_last_error(self.api)));
            }
            buf = &buf[n as usize..];
        }
        Ok(())
    }

    pub fn read_chunk(&mut self, req_len: usize, timeout_ms: Option<u64>) -> Result<Option<Vec<u8>>, String> {
        self.transport.set_read_timeout(timeout_ms.map(Duration::from_millis));
        if req_len > 0 {
            let mut out = vec![0u8; req_len];
            let mut got = 0usize;
            while got < req_len {
                let n = unsafe {
                    (self.api.ssl_read)(
                        self.ssl,
                        out[got..].as_mut_ptr() as *mut c_void,
                        (req_len - got).min(16384) as c_int,
                    )
                };
                if n > 0 {
                    got += n as usize;
                } else {
                    if got == 0 {
                        return Ok(None);
                    }
                    out.truncate(got);
                    return Ok(Some(out));
                }
            }
            Ok(Some(out))
        } else {
            let mut buf = [0u8; 16384];
            let n = unsafe {
                (self.api.ssl_read)(self.ssl, buf.as_mut_ptr() as *mut c_void, buf.len() as c_int)
            };
            if n > 0 {
                Ok(Some(buf[..n as usize].to_vec()))
            } else {
                Ok(None)
            }
        }
    }

    pub fn shutdown(&mut self) {
        unsafe { (self.api.ssl_shutdown)(self.ssl); }
        self.transport.shutdown();
    }

    pub fn peer_addr(&self) -> Option<std::net::SocketAddr> {
        self.transport.peer_addr()
    }

    pub fn local_addr(&self) -> Option<std::net::SocketAddr> {
        self.transport.local_addr()
    }

    pub fn raw_fd(&self) -> c_int {
        self.transport.raw_fd()
    }
}

impl Drop for TlsServerStream {
    fn drop(&mut self) {
        unsafe {
            (self.api.ssl_shutdown)(self.ssl);
            (self.api.ssl_free)(self.ssl);
            (self.api.ssl_ctx_free)(self.ctx);
        }
    }
}

// ============================================================================
// Streaming HTTP/1.1 + HTTPS client (`ec.http/stream-start`, `ec.http/stream-cancel`)
// Delivers OTP `:httpc`-compatible stream messages directly to actor mailbox.
// ============================================================================

struct StreamRegistry {
    next_id: std::sync::atomic::AtomicU64,
    active: std::sync::Mutex<std::collections::HashMap<u64, std::sync::Arc<std::sync::atomic::AtomicBool>>>,
}

fn stream_registry() -> &'static StreamRegistry {
    static REG: OnceLock<StreamRegistry> = OnceLock::new();
    REG.get_or_init(|| StreamRegistry {
        next_id: std::sync::atomic::AtomicU64::new(1_000_000),
        active: std::sync::Mutex::new(std::collections::HashMap::new()),
    })
}

pub fn cancel_http_stream(rid: u64) {
    if let Some(flag) = stream_registry().active.lock().unwrap().remove(&rid) {
        flag.store(true, std::sync::atomic::Ordering::Release);
    }
}

enum ClientConn {
    Plain(TcpStream),
    Tls(TlsStream),
}

impl ClientConn {
    fn write_all_bytes(&mut self, data: &[u8]) -> Result<(), String> {
        match self {
            ClientConn::Plain(t) => t.write_all(data).map_err(|e| format!("http: write: {}", e)),
            ClientConn::Tls(tls) => tls.write_all_tls(data),
        }
    }

    fn read_bytes(&mut self, buf: &mut [u8]) -> Result<usize, String> {
        match self {
            ClientConn::Plain(t) => t.read(buf).map_err(|e| format!("http: read: {}", e)),
            ClientConn::Tls(tls) => {
                let n = unsafe {
                    (tls.api.ssl_read)(tls.ssl, buf.as_mut_ptr() as *mut c_void, buf.len().min(16384) as c_int)
                };
                if n > 0 {
                    Ok(n as usize)
                } else {
                    // SSL_ERROR_ZERO_RETURN indicates an authenticated close.
                    match unsafe { (tls.api.ssl_get_error)(tls.ssl, n) } {
                        6 => Ok(0),
                        _ => Err("TLS response interrupted".into()),
                    }
                }
            }
        }
    }
}

struct StreamReader<'a>(&'a mut ClientConn, &'a std::sync::atomic::AtomicBool);

impl Read for StreamReader<'_> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.1.load(std::sync::atomic::Ordering::Acquire) {
            return Err(std::io::Error::other("cancelled"));
        }
        self.0.read_bytes(buf).map_err(std::io::Error::other)
    }
}

// Both streamed successes and buffered errors must obey the same framing.
// A short read never completes a fixed-length or chunked response.
fn read_response_body(
    mut input: impl std::io::BufRead,
    length: Option<usize>,
    chunked: bool,
    mut budget: usize,
    mut emit: impl FnMut(&[u8]),
) -> Result<(), &'static str> {
    use std::io::BufRead;
    let mut line = Vec::new();
    loop {
        let mut left = if chunked {
            let mut metadata = 65536usize;
            line.clear();
            (&mut input).take(metadata as u64).read_until(b'\n', &mut line)
                .map_err(|_| "chunk read failed")?;
            metadata -= line.len();
            let size = line.strip_suffix(b"\r\n").ok_or("missing chunk size")?
                .split(|b| *b == b';').next().unwrap_or_default();
            if size.is_empty() || !size.iter().all(u8::is_ascii_hexdigit) {
                return Err("invalid chunk size");
            }
            let n = usize::from_str_radix(std::str::from_utf8(size).unwrap(), 16)
                .map_err(|_| "invalid chunk size")?;
            if n == 0 {
                loop {
                    line.clear();
                    (&mut input).take(metadata as u64).read_until(b'\n', &mut line)
                        .map_err(|_| "trailer read failed")?;
                    metadata -= line.len();
                    if line == b"\r\n" {
                        return Ok(());
                    }
                    if !line.ends_with(b"\r\n") || !line.contains(&b':') {
                        return Err("incomplete trailers");
                    }
                }
            }
            Some(n)
        } else {
            length
        };
        if left.is_some_and(|n| n > budget) {
            return Err("body_too_big");
        }
        while left != Some(0) {
            let bytes = input.fill_buf().map_err(|_| "body read failed")?;
            if bytes.is_empty() {
                return if left.is_none() { Ok(()) } else { Err("incomplete body") };
            }
            let n = bytes.len().min(left.unwrap_or(usize::MAX));
            budget = budget.checked_sub(n).ok_or("body_too_big")?;
            emit(&bytes[..n]);
            input.consume(n);
            left = left.map(|remaining| remaining - n);
        }
        if !chunked {
            return Ok(());
        }
        let mut end = [0; 2];
        input.read_exact(&mut end).map_err(|_| "missing chunk delimiter")?;
        if end != *b"\r\n" {
            return Err("invalid chunk delimiter");
        }
    }
}

fn bytes_to_value(b: &[u8]) -> crate::value::Value {
    match std::str::from_utf8(b) {
        Ok(s) => crate::value::Value::string(s),
        Err(_) => crate::value::Value::bytes(b),
    }
}

fn headers_to_httpc_list(hdrs: &[(String, String)]) -> crate::value::Value {
    use crate::value::Value;
    let items: Vec<Value> = hdrs
        .iter()
        .map(|(k, v)| Value::tuple(vec![Value::string(k), Value::string(v)]))
        .collect();
    Value::list_from_slice(&items)
}

pub fn http_request_stream(
    caller_pid: u64,
    method: String,
    url: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
    timeout_ms: u64,
    verify_peer: bool,
    once: bool,
    max_body: Option<usize>,
) -> u64 {
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;
    use crate::value::Value;

    let rid = stream_registry().next_id.fetch_add(1, Ordering::Relaxed);
    let cancel = Arc::new(AtomicBool::new(false));
    stream_registry().active.lock().unwrap().insert(rid, Arc::clone(&cancel));

    std::thread::spawn(move || {
        let send_msg = |inner: Value| {
            if !cancel.load(Ordering::Acquire) {
                crate::host_ec::procs().send(
                    &Value::pid(caller_pid),
                    Value::tuple(vec![Value::keyword("http"), inner]),
                );
            }
        };
        let send_err = |reason: &str| {
            send_msg(Value::tuple(vec![
                Value::reference(rid),
                Value::tuple(vec![Value::keyword("error"), Value::string(reason)]),
            ]));
        };

        let parsed = match parse_url(&url) {
            Ok(p) => p,
            Err(e) => {
                send_err(&e);
                stream_registry().active.lock().unwrap().remove(&rid);
                return;
            }
        };
        let addr_str = format!("{}:{}", parsed.host, parsed.port);
        let sock_addr = match addr_str.to_socket_addrs().ok().and_then(|mut it| it.next()) {
            Some(a) => a,
            None => {
                send_err(&format!("resolve failed: {}", addr_str));
                stream_registry().active.lock().unwrap().remove(&rid);
                return;
            }
        };
        let timeout = Duration::from_millis(timeout_ms.max(100));
        let tcp = match TcpStream::connect_timeout(&sock_addr, timeout) {
            Ok(t) => t,
            Err(e) => {
                send_err(&format!("connect failed: {}", e));
                stream_registry().active.lock().unwrap().remove(&rid);
                return;
            }
        };
        let _ = tcp.set_read_timeout(Some(timeout));
        let _ = tcp.set_write_timeout(Some(timeout));

        let mut conn = if parsed.https {
            match TlsStream::connect(tcp, &parsed.host, verify_peer) {
                Ok(t) => ClientConn::Tls(t),
                Err(e) => {
                    send_err(&e);
                    stream_registry().active.lock().unwrap().remove(&rid);
                    return;
                }
            }
        } else {
            ClientConn::Plain(tcp)
        };

        let mut req = Vec::with_capacity(256 + body.len());
        req.extend_from_slice(format!("{} {} HTTP/1.1\r\n", method.to_uppercase(), parsed.path).as_bytes());
        let has_hdr = |name: &str| headers.iter().any(|(k, _)| k.eq_ignore_ascii_case(name));
        if !has_hdr("host") {
            req.extend_from_slice(format!("Host: {}\r\n", parsed.host_header).as_bytes());
        }
        if !has_hdr("connection") {
            req.extend_from_slice(b"Connection: close\r\n");
        }
        if (!body.is_empty() || matches!(method.to_uppercase().as_str(), "POST" | "PUT" | "PATCH"))
            && !has_hdr("content-length")
        {
            req.extend_from_slice(format!("Content-Length: {}\r\n", body.len()).as_bytes());
        }
        for (k, v) in &headers {
            req.extend_from_slice(format!("{}: {}\r\n", k, v).as_bytes());
        }
        req.extend_from_slice(b"\r\n");
        req.extend_from_slice(&body);

        if let Err(e) = conn.write_all_bytes(&req) {
            send_err(&e);
            stream_registry().active.lock().unwrap().remove(&rid);
            return;
        }

        // Read until \r\n\r\n for status + headers
        let mut buf = Vec::new();
        let mut tmp = [0u8; 8192];
        let hdr_end = loop {
            if cancel.load(Ordering::Acquire) {
                stream_registry().active.lock().unwrap().remove(&rid);
                return;
            }
            if buf.len() > 65536 + tmp.len() {
                send_err("response headers too large");
                stream_registry().active.lock().unwrap().remove(&rid);
                return;
            }
            if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                break pos;
            }
            match conn.read_bytes(&mut tmp) {
                Ok(0) => {
                    send_err("closed before response headers");
                    stream_registry().active.lock().unwrap().remove(&rid);
                    return;
                }
                Ok(n) => buf.extend_from_slice(&tmp[..n]),
                Err(e) => {
                    send_err(&e);
                    stream_registry().active.lock().unwrap().remove(&rid);
                    return;
                }
            }
        };

        let head_str = String::from_utf8_lossy(&buf[..hdr_end]).into_owned();
        let mut lines = head_str.split("\r\n");
        let status_line = lines.next().unwrap_or("");
        let mut sp = status_line.splitn(3, ' ');
        let ver = sp.next().unwrap_or("HTTP/1.1").to_string();
        let status: u16 = match sp.next().and_then(|x| x.parse().ok()) {
            Some(c) => c,
            None => {
                send_err("invalid status line");
                stream_registry().active.lock().unwrap().remove(&rid);
                return;
            }
        };
        let reason = sp.next().unwrap_or("OK").to_string();

        let no_body = method.eq_ignore_ascii_case("HEAD") || matches!(status, 204 | 205 | 304);
        let mut resp_headers = Vec::new();
        let mut chunked = false;
        let mut content_length = None;
        let fail = |reason: &str| {
            send_err(reason);
            stream_registry().active.lock().unwrap().remove(&rid);
        };
        for line in lines {
            let Some((k, v)) = line.split_once(':') else {
                return fail("invalid header");
            };
            let key = k.trim().to_ascii_lowercase();
            let value = v.trim();
            match key.as_str() {
                "transfer-encoding" if !chunked && value.eq_ignore_ascii_case("chunked") => {
                    chunked = true;
                }
                "content-length" if content_length.is_none() && value.bytes().all(|b| b.is_ascii_digit()) => {
                    let Ok(n) = value.parse::<usize>() else {
                        return fail("invalid length");
                    };
                    content_length = Some(n);
                }
                "content-length" | "transfer-encoding" => return fail("invalid framing"),
                _ => {}
            }
            resp_headers.push((key, value.to_string()));
        }
        if chunked && content_length.is_some() {
            return fail("ambiguous framing");
        }

        // OTP stream messages carry no status. A 206 without Content-Range
        // would be reconstructed as 200, so deliver it with explicit status.
        let streaming = status == 200 || (status == 206
            && resp_headers.iter().any(|(key, _)| key == "content-range"));
        let headers = headers_to_httpc_list(&resp_headers);
        let send_start = || {
            let mut start = vec![Value::reference(rid), Value::keyword("stream_start"), headers.clone()];
            if once {
                start.push(Value::reference(rid));
            }
            send_msg(Value::tuple(start));
        };
        if streaming && max_body.is_none() {
            send_start();
        }
        let send_chunk = |bytes: &[u8]| {
            send_msg(Value::tuple(vec![
                Value::reference(rid), Value::keyword("stream"), bytes_to_value(bytes),
            ]));
        };
        let mut full = Vec::new();
        if !no_body {
            let reader = (&buf[hdr_end + 4..]).chain(StreamReader(&mut conn, &cancel));
            let result = read_response_body(
                std::io::BufReader::new(reader), content_length, chunked,
                // A raw stream may be long-lived. Its non-streaming errors
                // still need a bound before entering the actor mailbox.
                max_body.unwrap_or(if streaming { usize::MAX } else { 16 * 1024 * 1024 }),
                |bytes| {
                    // Bounded connector calls consume a complete response. Coalesce
                    // tiny chunks so they cannot amplify into millions of messages.
                    if streaming && max_body.is_none() {
                        send_chunk(bytes);
                    } else {
                        full.extend_from_slice(bytes);
                    }
                },
            );
            if let Err(reason) = result {
                return fail(reason);
            }
        }
        if streaming {
            if max_body.is_some() {
                send_start();
            }
            if !full.is_empty() {
                send_chunk(&full);
            }
            send_msg(Value::tuple(vec![
                Value::reference(rid), Value::keyword("stream_end"), Value::empty_list(),
            ]));
        } else {
            let status_tuple = Value::tuple(vec![
                Value::string(&ver), Value::int(status as i64), Value::string(&reason),
            ]);
            let resp_tuple = Value::tuple(vec![status_tuple, headers, bytes_to_value(&full)]);
            send_msg(Value::tuple(vec![Value::reference(rid), resp_tuple]));
        }

        stream_registry().active.lock().unwrap().remove(&rid);
    });

    rid
}

// ── AES-256-GCM through the host libcrypto (`ec.crypto/aes-256-gcm-*`) ──
//
// The same lazily-loaded OpenSSL 3 that serves HTTPS also owns the AEAD, so
// sealed credential stores get a constant-time, audited cipher without a new
// crate. `load_openssl` maps libcrypto RTLD_GLOBAL; the EVP symbols then
// resolve through the default namespace.

struct EvpApi {
    ctx_new: unsafe extern "C" fn() -> *mut c_void,
    ctx_free: unsafe extern "C" fn(*mut c_void),
    aes_256_gcm: unsafe extern "C" fn() -> *const c_void,
    cipher_init_ex: unsafe extern "C" fn(*mut c_void, *const c_void, *mut c_void, *const u8, *const u8, c_int) -> c_int,
    cipher_update: unsafe extern "C" fn(*mut c_void, *mut u8, *mut c_int, *const u8, c_int) -> c_int,
    cipher_final_ex: unsafe extern "C" fn(*mut c_void, *mut u8, *mut c_int) -> c_int,
    ctx_ctrl: unsafe extern "C" fn(*mut c_void, c_int, c_int, *mut c_void) -> c_int,
}

unsafe impl Send for EvpApi {}
unsafe impl Sync for EvpApi {}

static EVP_API: OnceLock<Result<EvpApi, String>> = OnceLock::new();

const EVP_CTRL_GCM_SET_IVLEN: c_int = 0x9;
const EVP_CTRL_GCM_GET_TAG: c_int = 0x10;
const EVP_CTRL_GCM_SET_TAG: c_int = 0x11;

fn load_evp() -> Result<&'static EvpApi, String> {
    EVP_API
        .get_or_init(|| unsafe {
            load_openssl()?;
            macro_rules! sym {
                ($name:literal) => {{
                    let cname = CString::new($name).unwrap();
                    let p = dlsym(RTLD_DEFAULT, cname.as_ptr());
                    if p.is_null() {
                        return Err(format!("crypto: missing libcrypto symbol {}", $name));
                    }
                    std::mem::transmute(p)
                }};
            }
            Ok(EvpApi {
                ctx_new: sym!("EVP_CIPHER_CTX_new"),
                ctx_free: sym!("EVP_CIPHER_CTX_free"),
                aes_256_gcm: sym!("EVP_aes_256_gcm"),
                cipher_init_ex: sym!("EVP_CipherInit_ex"),
                cipher_update: sym!("EVP_CipherUpdate"),
                cipher_final_ex: sym!("EVP_CipherFinal_ex"),
                ctx_ctrl: sym!("EVP_CIPHER_CTX_ctrl"),
            })
        })
        .as_ref()
        .map_err(|e| e.clone())
}

/// AES-256-GCM. Encrypt → `Ok(Some((ciphertext, tag16)))`. Decrypt (with
/// `tag`) → `Ok(Some((plaintext, [])))`, or `Ok(None)` when authentication
/// fails; plaintext is never released before the tag verifies.
pub fn aes_256_gcm(
    encrypt: bool,
    key: &[u8],
    iv: &[u8],
    aad: &[u8],
    data: &[u8],
    tag: Option<&[u8]>,
) -> Result<Option<(Vec<u8>, Vec<u8>)>, String> {
    if key.len() != 32 {
        return Err("aes-256-gcm: key must be 32 bytes".into());
    }
    if iv.is_empty() || iv.len() > 64 {
        return Err("aes-256-gcm: iv must be 1..64 bytes".into());
    }
    if !encrypt && tag.map(|t| t.len() != 16).unwrap_or(true) {
        return Err("aes-256-gcm: decrypt needs a 16-byte tag".into());
    }
    if data.len() > i32::MAX as usize || aad.len() > i32::MAX as usize {
        return Err("aes-256-gcm: input too large".into());
    }
    let api = load_evp()?;
    unsafe {
        let ctx = (api.ctx_new)();
        if ctx.is_null() {
            return Err("aes-256-gcm: EVP_CIPHER_CTX_new failed".into());
        }
        struct Guard<'a>(&'a EvpApi, *mut c_void);
        impl Drop for Guard<'_> {
            fn drop(&mut self) {
                unsafe { (self.0.ctx_free)(self.1) }
            }
        }
        let _g = Guard(api, ctx);
        let enc = if encrypt { 1 } else { 0 };
        let null = std::ptr::null();
        if (api.cipher_init_ex)(ctx, (api.aes_256_gcm)(), std::ptr::null_mut(), null, null, enc) != 1
            || (api.ctx_ctrl)(ctx, EVP_CTRL_GCM_SET_IVLEN, iv.len() as c_int, std::ptr::null_mut()) != 1
            || (api.cipher_init_ex)(ctx, null as *const c_void, std::ptr::null_mut(), key.as_ptr(), iv.as_ptr(), enc) != 1
        {
            return Err("aes-256-gcm: init failed".into());
        }
        let mut outl: c_int = 0;
        if !aad.is_empty()
            && (api.cipher_update)(ctx, std::ptr::null_mut(), &mut outl, aad.as_ptr(), aad.len() as c_int) != 1
        {
            return Err("aes-256-gcm: aad failed".into());
        }
        let mut out = vec![0u8; data.len() + 16];
        let mut n: c_int = 0;
        if !data.is_empty()
            && (api.cipher_update)(ctx, out.as_mut_ptr(), &mut n, data.as_ptr(), data.len() as c_int) != 1
        {
            return Err("aes-256-gcm: update failed".into());
        }
        if let Some(t) = tag.filter(|_| !encrypt) {
            let mut tb = [0u8; 16];
            tb.copy_from_slice(t);
            if (api.ctx_ctrl)(ctx, EVP_CTRL_GCM_SET_TAG, 16, tb.as_mut_ptr() as *mut c_void) != 1 {
                return Err("aes-256-gcm: set tag failed".into());
            }
        }
        let mut fl: c_int = 0;
        if (api.cipher_final_ex)(ctx, out.as_mut_ptr().add(n as usize), &mut fl) != 1 {
            if encrypt {
                return Err("aes-256-gcm: final failed".into());
            }
            return Ok(None);
        }
        out.truncate((n + fl) as usize);
        if encrypt {
            let mut tb = vec![0u8; 16];
            if (api.ctx_ctrl)(ctx, EVP_CTRL_GCM_GET_TAG, 16, tb.as_mut_ptr() as *mut c_void) != 1 {
                return Err("aes-256-gcm: get tag failed".into());
            }
            Ok(Some((out, tb)))
        } else {
            Ok(Some((out, Vec::new())))
        }
    }
}
