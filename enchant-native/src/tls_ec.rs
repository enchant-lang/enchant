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
const RTLD_GLOBAL: c_int = 0x100;
const SSL_VERIFY_PEER: c_int = 1;
const SSL_CTRL_SET_TLSEXT_HOSTNAME: c_int = 55;
const TLSEXT_NAMETYPE_HOST_NAME: c_long = 0;
const SSL_CTRL_MODE: c_int = 33;
const SSL_MODE_AUTO_RETRY: c_long = 0x0000_0004;

struct OpenSslApi {
    tls_client_method: unsafe extern "C" fn() -> *const c_void,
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
    paths.push("libssl.so.3".to_string());
    paths.push("/run/current-system/sw/lib/libssl.so.3".to_string());
    paths.push("/usr/lib/libssl.so.3".to_string());
    paths.push("/usr/lib/x86_64-linux-gnu/libssl.so.3".to_string());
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
            // Also try loading sibling libcrypto.so.3 first so symbols resolve cleanly
            if let Some(parent) = std::path::Path::new(&path).parent() {
                let crypto_p = parent.join("libcrypto.so.3");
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
        req.extend_from_slice(b"User-Agent: enchant-native/0.1\r\n");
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
