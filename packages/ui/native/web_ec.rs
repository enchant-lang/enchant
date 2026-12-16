//! Phase 3 — Enchant-Native HTTP/1.1 + RFC 6455 WebSocket + SSE + PubSub +
//! Multi-Tenant Realm Engine (`ec.http/*`, `ec.ws/*`, `ec.sse/*`, `ec.pubsub/*`).
//!
//! Zero external crates. Integrates directly with `EvalRuntime` + `ec.system.process` actors
//! so Enchant web handlers (`packages/ec/lib/web.ec`), LiveView apps (`packages/ui/lib/live/app.ec`),
//! WebSocket closures, and SSE streams run natively in-process.

use crate::host_ec::{b64_encode, json_decode, json_encode, procs, value_bytes, value_to_string_loose};
use crate::macro_eval::EvalRuntime;
use crate::runtime::poller::{PollEvent, Poller, READABLE};
use crate::value::{HeapPayload, atom_name, Value};
use std::collections::{HashMap, HashSet};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::io::AsRawFd;
use std::os::unix::net::UnixListener;

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
struct WebUCred {
    pid: i32,
    uid: u32,
    gid: u32,
}

#[repr(C)]
struct WsPollFd {
    fd: i32,
    events: i16,
    revents: i16,
}

const WS_POLLOUT: i16 = 0x0004;
const WS_WRITE_TIMEOUT: Duration = Duration::from_secs(15);

extern "C" {
    fn geteuid() -> u32;
    fn poll(fds: *mut WsPollFd, nfds: std::ffi::c_ulong, timeout: std::ffi::c_int) -> std::ffi::c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn getsockopt(sockfd: i32, level: i32, optname: i32, optval: *mut std::ffi::c_void, optlen: *mut u32) -> i32;
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd", target_os = "openbsd", target_os = "netbsd", target_os = "dragonfly"))]
    fn getpeereid(sockfd: i32, euid: *mut u32, egid: *mut u32) -> i32;
}

fn verify_peer_same_uid(fd: i32) -> bool {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        let mut cred = WebUCred { pid: 0, uid: u32::MAX, gid: u32::MAX };
        let mut len = std::mem::size_of::<WebUCred>() as u32;
        // SOL_SOCKET = 1, SO_PEERCRED = 17 on Linux x86_64/arm64
        let rc = unsafe {
            getsockopt(fd, 1, 17, &mut cred as *mut WebUCred as *mut std::ffi::c_void, &mut len)
        };
        if rc != 0 {
            return false;
        }
        cred.uid == unsafe { geteuid() }
    }
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd", target_os = "openbsd", target_os = "netbsd", target_os = "dragonfly"))]
    {
        let mut euid: u32 = u32::MAX;
        let mut egid: u32 = u32::MAX;
        let rc = unsafe { getpeereid(fd, &mut euid, &mut egid) };
        if rc != 0 {
            return false;
        }
        euid == unsafe { geteuid() }
    }
    #[cfg(not(any(
        target_os = "linux",
        target_os = "android",
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd",
        target_os = "dragonfly"
    )))]
    {
        let _ = fd;
        false
    }
}
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, RwLock};
use std::time::{Duration, Instant};

// ============================================================================
// 1. Pure-Rust SHA-1 (RFC 3174 — strictly for RFC 6455 WebSocket handshake)
// ============================================================================

fn sha1(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x67452301;
    let mut h1: u32 = 0xEFCDAB89;
    let mut h2: u32 = 0x98BADCFE;
    let mut h3: u32 = 0x10325476;
    let mut h4: u32 = 0xC3D2E1F0;

    let bit_len = (data.len() as u64) * 8;
    let mut msg = data.to_vec();
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }
        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for i in 0..80 {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A827999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1BBCDCu32),
                _ => (b ^ c ^ d, 0xCA62C1D6u32),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(w[i]);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }
    let mut out = [0u8; 20];
    out[0..4].copy_from_slice(&h0.to_be_bytes());
    out[4..8].copy_from_slice(&h1.to_be_bytes());
    out[8..12].copy_from_slice(&h2.to_be_bytes());
    out[12..16].copy_from_slice(&h3.to_be_bytes());
    out[16..20].copy_from_slice(&h4.to_be_bytes());
    out
}

pub fn ws_accept_key(client_key: &str) -> String {
    let mut combined = String::with_capacity(client_key.len() + 36);
    combined.push_str(client_key.trim());
    combined.push_str("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    b64_encode(&sha1(combined.as_bytes()))
}

// ============================================================================
// 2. RFC 6455 WebSocket Frame Codec
// ============================================================================

#[derive(Debug, Clone)]
pub enum WsFrame {
    Text(String),
    Binary(Vec<u8>),
    Ping(Vec<u8>),
    Pong(Vec<u8>),
    Close,
}

fn build_ws_header(opcode: u8, len: usize) -> Vec<u8> {
    let mut hdr = Vec::with_capacity(10);
    hdr.push(0x80 | (opcode & 0x0f)); // FIN=1
    if len < 126 {
        hdr.push(len as u8);
    } else if len <= 65535 {
        hdr.push(126);
        hdr.extend_from_slice(&(len as u16).to_be_bytes());
    } else {
        hdr.push(127);
        hdr.extend_from_slice(&(len as u64).to_be_bytes());
    }
    hdr
}

fn write_all_retry<W: Write>(w: &mut W, mut data: &[u8]) -> std::io::Result<()> {
    let deadline = Instant::now() + WS_WRITE_TIMEOUT;
    while !data.is_empty() {
        match w.write(data) {
            Ok(0) => {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::WriteZero,
                    "ws write zero",
                ));
            }
            Ok(n) => data = &data[n..],
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                if Instant::now() >= deadline {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::TimedOut,
                        "ws write timed out",
                    ));
                }
                std::thread::sleep(Duration::from_millis(1));
            }
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

/// Write all bytes to a `TcpStream` that may share `O_NONBLOCK` with the
/// epoll `WsReactor` reader fd (Linux `try_clone()`/`dup()` shares `O_NONBLOCK`
/// on the open file description). Uses `poll(POLLOUT)` on `WouldBlock` and
/// shuts down the socket on hard write failure so a half-written frame can
/// never corrupt subsequent frames on the wire.
fn write_all_tcp(stream: &mut TcpStream, mut data: &[u8]) -> std::io::Result<()> {
    let deadline = Instant::now() + WS_WRITE_TIMEOUT;
    let fd = stream.as_raw_fd();
    while !data.is_empty() {
        match stream.write(data) {
            Ok(0) => {
                let _ = stream.shutdown(std::net::Shutdown::Both);
                return Err(std::io::Error::new(
                    std::io::ErrorKind::WriteZero,
                    "ws tcp write zero",
                ));
            }
            Ok(n) => data = &data[n..],
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                let now = Instant::now();
                if now >= deadline {
                    let _ = stream.shutdown(std::net::Shutdown::Both);
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::TimedOut,
                        "ws tcp write timed out",
                    ));
                }
                let rem_ms = deadline.duration_since(now).as_millis().min(250) as i32;
                let mut pfd = WsPollFd {
                    fd,
                    events: WS_POLLOUT,
                    revents: 0,
                };
                let rc = unsafe { poll(&mut pfd as *mut WsPollFd, 1, rem_ms.max(1)) };
                if rc < 0 {
                    let err = std::io::Error::last_os_error();
                    if err.kind() == std::io::ErrorKind::Interrupted {
                        continue;
                    }
                    let _ = stream.shutdown(std::net::Shutdown::Both);
                    return Err(err);
                }
            }
            Err(e) => {
                let _ = stream.shutdown(std::net::Shutdown::Both);
                return Err(e);
            }
        }
    }
    Ok(())
}

pub fn write_ws_frame<W: Write>(w: &mut W, opcode: u8, payload: &[u8]) -> std::io::Result<()> {
    let hdr = build_ws_header(opcode, payload.len());
    write_all_retry(w, &hdr)?;
    write_all_retry(w, payload)?;
    w.flush()
}

fn write_ws_frame_tcp(stream: &mut TcpStream, opcode: u8, payload: &[u8]) -> std::io::Result<()> {
    let hdr = build_ws_header(opcode, payload.len());
    let mut frame = Vec::with_capacity(hdr.len() + payload.len());
    frame.extend_from_slice(&hdr);
    frame.extend_from_slice(payload);
    write_all_tcp(stream, &frame)?;
    match stream.flush() {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => Ok(()),
        Err(e) => Err(e),
    }
}

pub fn read_ws_frame<R: Read>(r: &mut R) -> std::io::Result<Option<WsFrame>> {
    let mut b2 = [0u8; 2];
    match r.read_exact(&mut b2) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let opcode = b2[0] & 0x0f;
    let masked = (b2[1] & 0x80) != 0;
    let mut len = (b2[1] & 0x7f) as u64;
    if len == 126 {
        let mut ext = [0u8; 2];
        r.read_exact(&mut ext)?;
        len = u16::from_be_bytes(ext) as u64;
    } else if len == 127 {
        let mut ext = [0u8; 8];
        r.read_exact(&mut ext)?;
        len = u64::from_be_bytes(ext);
    }
    if len > 16 * 1024 * 1024 {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "ws frame too large"));
    }
    let mut mask = [0u8; 4];
    if masked {
        r.read_exact(&mut mask)?;
    }
    let mut payload = vec![0u8; len as usize];
    r.read_exact(&mut payload)?;
    if masked {
        for (i, b) in payload.iter_mut().enumerate() {
            *b ^= mask[i & 3];
        }
    }
    Ok(Some(match opcode {
        0x1 => WsFrame::Text(String::from_utf8_lossy(&payload).into_owned()),
        0x2 => WsFrame::Binary(payload),
        0x8 => WsFrame::Close,
        0x9 => WsFrame::Ping(payload),
        0xA => WsFrame::Pong(payload),
        _ => WsFrame::Binary(payload),
    }))
}

// ============================================================================
// 3. In-Process PubSub (`ec.pubsub/*` -> Phoenix.PubSub)
// ============================================================================

struct PubSubHub {
    topics: RwLock<HashMap<(u64, String), HashSet<u64>>>,
}

impl PubSubHub {
    fn new() -> Self {
        Self {
            topics: RwLock::new(HashMap::new()),
        }
    }

    pub fn subscribe(&self, realm_id: u64, topic: &str, pid: u64) {
        self.topics
            .write()
            .unwrap()
            .entry((realm_id, topic.to_string()))
            .or_default()
            .insert(pid);
    }

    pub fn unsubscribe(&self, realm_id: u64, topic: &str, pid: u64) {
        let key = (realm_id, topic.to_string());
        let mut w = self.topics.write().unwrap();
        if let Some(set) = w.get_mut(&key) {
            set.remove(&pid);
            if set.is_empty() {
                w.remove(&key);
            }
        }
    }

    pub fn broadcast(&self, realm_id: u64, topic: &str, msg: Value) -> usize {
        let key = (realm_id, topic.to_string());
        let pids: Vec<u64> = self
            .topics
            .read()
            .unwrap()
            .get(&key)
            .map(|s| s.iter().copied().collect())
            .unwrap_or_default();
        let mut dead = Vec::new();
        let mut sent = 0usize;
        for pid in pids {
            if procs().is_alive(pid) {
                procs().send_in_realm(realm_id, &Value::pid(pid), msg.clone());
                sent += 1;
            } else {
                dead.push(pid);
            }
        }
        if !dead.is_empty() {
            let mut w = self.topics.write().unwrap();
            if let Some(set) = w.get_mut(&key) {
                for p in dead {
                    set.remove(&p);
                }
            }
        }
        sent
    }

    pub fn subscribers(&self, realm_id: u64, topic: &str) -> Vec<u64> {
        let key = (realm_id, topic.to_string());
        self.topics
            .read()
            .unwrap()
            .get(&key)
            .map(|s| s.iter().copied().filter(|&p| procs().is_alive(p)).collect())
            .unwrap_or_default()
    }

    pub fn reap_realm(&self, realm_id: u64) -> usize {
        if realm_id == 0 {
            return 0;
        }
        let mut w = self.topics.write().unwrap();
        let before = w.len();
        w.retain(|(rid, _), _| *rid != realm_id);
        before - w.len()
    }
}

static PUBSUB: OnceLock<PubSubHub> = OnceLock::new();
fn pubsub() -> &'static PubSubHub {
    PUBSUB.get_or_init(PubSubHub::new)
}

pub fn reap_pubsub_realm(realm_id: u64) -> usize {
    pubsub().reap_realm(realm_id)
}

static HTTP_WORKERS: OnceLock<crate::runtime::worker_pool::WorkerPool> = OnceLock::new();
static IO_URING_ACCEPTS: AtomicU64 = AtomicU64::new(0);
static ACTIVE_REACTOR_URING: AtomicBool = AtomicBool::new(false);

fn http_worker_pool() -> &'static crate::runtime::worker_pool::WorkerPool {
    HTTP_WORKERS.get_or_init(|| {
        let cpus = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4);
        let workers = (cpus * 2).max(16).min(64);
        crate::runtime::worker_pool::WorkerPool::new("ec-http-worker", workers, 4096, 8 * 1024 * 1024)
    })
}

// ============================================================================
// 4. HTTP/1.1 + SSE + WebSocket Server Registry
// ============================================================================

pub struct HttpServerHandle {
    pub id: u64,
    pub host: String,
    pub port: u16,
    pub stop_flag: Arc<AtomicBool>,
}

struct LiveStreamTable {
    next_server: AtomicU64,
    next_conn: AtomicU64,
    servers: RwLock<HashMap<u64, Arc<HttpServerHandle>>>,
    sse_streams: RwLock<HashMap<u64, Arc<Mutex<TcpStream>>>>,
    ws_writers: RwLock<HashMap<u64, Arc<Mutex<TcpStream>>>>,
    ws_clients: RwLock<HashMap<u64, Arc<Mutex<TcpStream>>>>,
}

impl LiveStreamTable {
    fn new() -> Self {
        Self {
            next_server: AtomicU64::new(1),
            next_conn: AtomicU64::new(1),
            servers: RwLock::new(HashMap::new()),
            sse_streams: RwLock::new(HashMap::new()),
            ws_writers: RwLock::new(HashMap::new()),
            ws_clients: RwLock::new(HashMap::new()),
        }
    }
}

static WEB_HUB: OnceLock<LiveStreamTable> = OnceLock::new();
fn web_hub() -> &'static LiveStreamTable {
    WEB_HUB.get_or_init(LiveStreamTable::new)
}

pub fn active_server_count() -> usize {
    web_hub()
        .servers
        .read()
        .unwrap()
        .values()
        .filter(|s| !s.stop_flag.load(Ordering::Acquire))
        .count()
}

pub fn wait_while_servers_active() {
    loop {
        std::thread::sleep(Duration::from_millis(250));
    }
}

fn status_reason(code: u16) -> &'static str {
    match code {
        101 => "Switching Protocols",
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        204 => "No Content",
        301 => "Moved Permanently",
        302 => "Found",
        303 => "See Other",
        304 => "Not Modified",
        307 => "Temporary Redirect",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        413 => "Payload Too Large",
        422 => "Unprocessable Entity",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        _ => "OK",
    }
}

pub fn url_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'+' {
            out.push(b' ');
            i += 1;
        } else if b[i] == b'%' && i + 2 < b.len() {
            if let Ok(hs) = std::str::from_utf8(&b[i + 1..i + 3]) {
                if let Ok(v) = u8::from_str_radix(hs, 16) {
                    out.push(v);
                    i += 3;
                    continue;
                }
            }
            out.push(b[i]);
            i += 1;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub fn url_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

fn parse_http_request(
    reader: &mut BufReader<TcpStream>,
) -> Result<Option<(String, String, String, HashMap<String, String>, Vec<u8>)>, String> {
    let mut req_line = String::new();
    match reader.read_line(&mut req_line) {
        Ok(0) => return Ok(None),
        Ok(_) => {}
        Err(e)
            if e.kind() == std::io::ErrorKind::WouldBlock
                || e.kind() == std::io::ErrorKind::TimedOut
                || e.kind() == std::io::ErrorKind::ConnectionReset =>
        {
            return Ok(None);
        }
        Err(e) => return Err(e.to_string()),
    }
    let parts: Vec<&str> = req_line.trim().split_whitespace().collect();
    if parts.len() < 2 {
        return Ok(None);
    }
    let method = parts[0].to_uppercase();
    let target = parts[1];
    let (path, query) = match target.split_once('?') {
        Some((p, q)) => (p.to_string(), q.to_string()),
        None => (target.to_string(), String::new()),
    };

    let mut headers = HashMap::new();
    loop {
        let mut line = String::new();
        let n = reader.read_line(&mut line).map_err(|e| e.to_string())?;
        if n == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }

    let mut body = Vec::new();
    if headers
        .get("transfer-encoding")
        .map(|v| v.to_ascii_lowercase().contains("chunked"))
        .unwrap_or(false)
    {
        loop {
            let mut size_line = String::new();
            if reader.read_line(&mut size_line).map_err(|e| e.to_string())? == 0 {
                break;
            }
            let sz_hex = size_line.trim().split(';').next().unwrap_or("0").trim();
            let sz = usize::from_str_radix(sz_hex, 16).unwrap_or(0);
            if sz == 0 {
                let mut crlf = String::new();
                let _ = reader.read_line(&mut crlf);
                break;
            }
            let mut chunk = vec![0u8; sz];
            reader.read_exact(&mut chunk).map_err(|e| e.to_string())?;
            body.extend_from_slice(&chunk);
            let mut crlf = [0u8; 2];
            let _ = reader.read_exact(&mut crlf);
        }
    } else if let Some(cl) = headers
        .get("content-length")
        .and_then(|v| v.parse::<usize>().ok())
    {
        if cl > 0 && cl <= 32 * 1024 * 1024 {
            body.resize(cl, 0);
            reader.read_exact(&mut body).map_err(|e| e.to_string())?;
        }
    }

    Ok(Some((method, path, query, headers, body)))
}

fn sock_addr_to_ip_port(addr: Option<std::net::SocketAddr>) -> (Value, i64) {
    match addr {
        Some(std::net::SocketAddr::V4(v4)) => {
            let o = v4.ip().octets();
            (
                Value::tuple(vec![
                    Value::int(o[0] as i64),
                    Value::int(o[1] as i64),
                    Value::int(o[2] as i64),
                    Value::int(o[3] as i64),
                ]),
                v4.port() as i64,
            )
        }
        Some(std::net::SocketAddr::V6(v6)) => {
            let segs = v6.ip().segments();
            (
                Value::tuple(segs.iter().map(|&x| Value::int(x as i64)).collect()),
                v6.port() as i64,
            )
        }
        None => (
            Value::tuple(vec![Value::int(127), Value::int(0), Value::int(0), Value::int(1)]),
            0,
        ),
    }
}

fn build_conn_value(
    conn_id: u64,
    method: &str,
    path: &str,
    query: &str,
    headers: &HashMap<String, String>,
    body: &[u8],
    peer_addr: Option<std::net::SocketAddr>,
) -> Value {
    let mut hmap = Value::empty_map();
    let mut req_headers_list = Vec::with_capacity(headers.len());
    for (k, v) in headers {
        hmap = hmap.map_assoc(Value::string(k), Value::string(v));
        req_headers_list.push(Value::tuple(vec![Value::string(k), Value::string(v)]));
    }
    let mut cmap = Value::empty_map();
    if let Some(cookie_hdr) = headers.get("cookie") {
        for pair in cookie_hdr.split(';') {
            if let Some((k, v)) = pair.trim().split_once('=') {
                cmap = cmap.map_assoc(Value::string(k.trim()), Value::string(v.trim()));
            }
        }
    }
    let mut qmap = Value::empty_map();
    if !query.is_empty() {
        for pair in query.split('&') {
            if let Some((k, v)) = pair.split_once('=') {
                qmap = qmap.map_assoc(Value::string(&url_decode(k)), Value::string(&url_decode(v)));
            } else if !pair.is_empty() {
                qmap = qmap.map_assoc(Value::string(&url_decode(pair)), Value::string(""));
            }
        }
    }
    let body_val = match std::str::from_utf8(body) {
        Ok(s) => Value::string(s),
        Err(_) => Value::bytes(body),
    };
    let mut conn = Value::empty_map();
    conn = conn.map_assoc(Value::keyword("__type"), Value::keyword("ec.http/conn"));
    conn = conn.map_assoc(Value::keyword("__conn_id"), Value::int(conn_id as i64));
    conn = conn.map_assoc(Value::keyword("method"), Value::string(method));
    conn = conn.map_assoc(Value::keyword("path"), Value::string(path));
    conn = conn.map_assoc(Value::keyword("query-string"), Value::string(query));
    conn = conn.map_assoc(Value::keyword("query"), qmap);
    conn = conn.map_assoc(Value::keyword("headers"), hmap);
    conn = conn.map_assoc(Value::keyword("req_headers"), Value::list_from_slice(&req_headers_list));
    conn = conn.map_assoc(Value::keyword("cookies"), cmap);
    conn = conn.map_assoc(Value::keyword("body"), body_val);
    conn = conn.map_assoc(Value::keyword("private"), Value::empty_map());
    conn = conn.map_assoc(Value::keyword("status"), Value::int(200));
    let (remote_ip, remote_port) = sock_addr_to_ip_port(peer_addr);
    conn = conn.map_assoc(Value::keyword("remote-ip"), remote_ip);
    conn = conn.map_assoc(Value::keyword("remote-port"), Value::int(remote_port));
    conn = conn.map_assoc(Value::keyword("resp-headers"), Value::empty_map());
    conn = conn.map_assoc(Value::keyword("resp-body"), Value::string(""));
    conn
}

fn write_http_response(stream: &mut TcpStream, resp: &Value) -> std::io::Result<()> {
    let status = resp
        .map_get(&Value::keyword("status"))
        .as_int()
        .unwrap_or(200) as u16;
    let body_val = {
        let rb = resp.map_get(&Value::keyword("resp-body"));
        if !rb.is_nil() {
            rb
        } else {
            resp.map_get(&Value::keyword("body"))
        }
    };
    let body_bytes = if body_val.is_nil() {
        Vec::new()
    } else {
        value_bytes(&body_val)
    };
    let mut hdr_text = format!("HTTP/1.1 {} {}\r\n", status, status_reason(status));
    let mut has_ct = false;
    let mut has_cl = false;
    let hdr_map = {
        let rh = resp.map_get(&Value::keyword("resp-headers"));
        if !rh.is_nil() {
            rh
        } else {
            resp.map_get(&Value::keyword("headers"))
        }
    };
    for (k, v) in hdr_map.map_entries() {
        let ks = value_to_string_loose(&k);
        let vs = value_to_string_loose(&v);
        if ks.eq_ignore_ascii_case("content-type") {
            has_ct = true;
        }
        if ks.eq_ignore_ascii_case("content-length") {
            has_cl = true;
        }
        hdr_text.push_str(&format!("{}: {}\r\n", ks, vs));
    }
    if !has_ct {
        hdr_text.push_str("content-type: text/plain; charset=utf-8\r\n");
    }
    if !has_cl {
        hdr_text.push_str(&format!("content-length: {}\r\n", body_bytes.len()));
    }
    hdr_text.push_str("connection: close\r\n\r\n");
    stream.write_all(hdr_text.as_bytes())?;
    stream.write_all(&body_bytes)?;
    stream.flush()
}

fn send_ws_frames_list(frames: &Value, w: &Arc<Mutex<TcpStream>>) -> (bool, bool) {
    if let Some(h) = frames.as_heap() {
        if let crate::value::HeapPayload::Vec(items) = &h.payload {
            let mut sent_any = false;
            for item in items {
                if let Some(ih) = item.as_heap() {
                    if let crate::value::HeapPayload::Vec(pair) = &ih.payload {
                        if pair.len() >= 2 {
                            let op_name = pair[0].as_atom().map(atom_name).unwrap_or_else(|| "text".into());
                            let op = if op_name == "binary" { 0x2 } else { 0x1 };
                            let bytes = value_bytes(&pair[1]);
                            if write_ws_frame_tcp(&mut *w.lock().unwrap(), op, &bytes).is_err() {
                                return (true, true);
                            }
                            sent_any = true;
                        }
                    }
                }
            }
            if sent_any || items.is_empty() {
                return (true, false);
            }
        }
    }
    (false, false)
}

fn try_parse_ws_frame(buf: &mut Vec<u8>) -> Result<Option<WsFrame>, String> {
    if buf.len() < 2 {
        return Ok(None);
    }
    let opcode = buf[0] & 0x0f;
    let masked = (buf[1] & 0x80) != 0;
    let mut len = (buf[1] & 0x7f) as u64;
    let mut off = 2usize;
    if len == 126 {
        if buf.len() < off + 2 { return Ok(None); }
        len = u16::from_be_bytes([buf[off], buf[off + 1]]) as u64;
        off += 2;
    } else if len == 127 {
        if buf.len() < off + 8 { return Ok(None); }
        len = u64::from_be_bytes(buf[off..off + 8].try_into().unwrap());
        off += 8;
    }
    if len > 16 * 1024 * 1024 {
        return Err("ws frame too large".into());
    }
    let mask_len = if masked { 4 } else { 0 };
    let total = off + mask_len + (len as usize);
    if buf.len() < total {
        return Ok(None);
    }
    let mut mask = [0u8; 4];
    if masked {
        mask.copy_from_slice(&buf[off..off + 4]);
        off += 4;
    }
    let mut payload = buf[off..total].to_vec();
    buf.drain(0..total);
    if masked {
        for (i, b) in payload.iter_mut().enumerate() {
            *b ^= mask[i & 3];
        }
    }
    Ok(Some(match opcode {
        0x1 => WsFrame::Text(String::from_utf8_lossy(&payload).into_owned()),
        0x2 => WsFrame::Binary(payload),
        0x8 => WsFrame::Close,
        0x9 => WsFrame::Ping(payload),
        0xA => WsFrame::Pong(payload),
        _ => WsFrame::Binary(payload),
    }))
}

fn write_ws_frame_masked<W: Write>(w: &mut W, opcode: u8, payload: &[u8]) -> std::io::Result<()> {
    let mut hdr = Vec::with_capacity(14);
    hdr.push(0x80 | (opcode & 0x0f));
    let len = payload.len();
    if len < 126 {
        hdr.push(0x80 | (len as u8));
    } else if len <= 65535 {
        hdr.push(0x80 | 126);
        hdr.extend_from_slice(&(len as u16).to_be_bytes());
    } else {
        hdr.push(0x80 | 127);
        hdr.extend_from_slice(&(len as u64).to_be_bytes());
    }
    let mask: [u8; 4] = [0x37, 0xfa, 0x21, 0x3d];
    hdr.extend_from_slice(&mask);
    write_all_retry(w, &hdr)?;
    let mut masked_body = payload.to_vec();
    for (i, b) in masked_body.iter_mut().enumerate() {
        *b ^= mask[i & 3];
    }
    write_all_retry(w, &masked_body)?;
    w.flush()
}

struct WsConnEntry {
    stream: TcpStream,
    owner_pid: u64,
    buf: Vec<u8>,
}

struct WsReactor {
    poller: Arc<Poller>,
    conns: Arc<Mutex<HashMap<i32, WsConnEntry>>>,
    total_upgraded: AtomicU64,
    frames_in: Arc<AtomicU64>,
}

impl WsReactor {
    fn new() -> Self {
        let poller = Arc::new(Poller::new().expect("init ws poller"));
        let poller_bg = Arc::clone(&poller);
        let conns: Arc<Mutex<HashMap<i32, WsConnEntry>>> = Arc::new(Mutex::new(HashMap::new()));
        let frames_in = Arc::new(AtomicU64::new(0));
        let conns_bg = Arc::clone(&conns);
        let frames_bg = Arc::clone(&frames_in);
        std::thread::Builder::new()
            .name("ec-ws-reactor".into())
            .spawn(move || {
                let mut evs = [PollEvent::default(); 64];
                let mut tmp = [0u8; 8192];
                loop {
                    let n = poller_bg.wait(&mut evs, 50);
                    if n <= 0 {
                        continue;
                    }
                    for ev in &evs[..(n as usize)] {
                        let fd = ev.fd;
                        let mut closed = false;
                        let mut to_send: Vec<(u64, Value)> = Vec::new();
                        {
                            let mut map = conns_bg.lock().unwrap();
                            if let Some(entry) = map.get_mut(&fd) {
                                loop {
                                    match entry.stream.read(&mut tmp) {
                                        Ok(0) => {
                                            closed = true;
                                            break;
                                        }
                                        Ok(k) => {
                                            entry.buf.extend_from_slice(&tmp[..k]);
                                        }
                                        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                                        Err(_) => {
                                            closed = true;
                                            break;
                                        }
                                    }
                                }
                                loop {
                                    match try_parse_ws_frame(&mut entry.buf) {
                                        Ok(Some(WsFrame::Text(t))) => {
                                            frames_bg.fetch_add(1, Ordering::Relaxed);
                                            to_send.push((
                                                entry.owner_pid,
                                                Value::vec(vec![
                                                    Value::keyword("ec.ws/in"),
                                                    Value::keyword("text"),
                                                    Value::string(&t),
                                                ]),
                                            ));
                                        }
                                        Ok(Some(WsFrame::Binary(b))) => {
                                            frames_bg.fetch_add(1, Ordering::Relaxed);
                                            to_send.push((
                                                entry.owner_pid,
                                                Value::vec(vec![
                                                    Value::keyword("ec.ws/in"),
                                                    Value::keyword("binary"),
                                                    Value::bytes(&b),
                                                ]),
                                            ));
                                        }
                                        Ok(Some(WsFrame::Ping(p))) => {
                                            frames_bg.fetch_add(1, Ordering::Relaxed);
                                            to_send.push((
                                                entry.owner_pid,
                                                Value::vec(vec![
                                                    Value::keyword("ec.ws/ping"),
                                                    Value::bytes(&p),
                                                ]),
                                            ));
                                        }
                                        Ok(Some(WsFrame::Pong(_))) => {}
                                        Ok(Some(WsFrame::Close)) => {
                                            closed = true;
                                            break;
                                        }
                                        Ok(None) => break,
                                        Err(_) => {
                                            closed = true;
                                            break;
                                        }
                                    }
                                }
                                if closed {
                                    let pid = entry.owner_pid;
                                    map.remove(&fd);
                                    poller_bg.delete(fd);
                                    to_send.push((pid, Value::vec(vec![Value::keyword("ec.ws/closed")])));
                                }
                            }
                        }
                        for (pid, msg) in to_send {
                            procs().send(&Value::pid(pid), msg);
                        }
                    }
                }
            })
            .expect("spawn ec-ws-reactor");
        Self {
            poller,
            conns,
            total_upgraded: AtomicU64::new(0),
            frames_in,
        }
    }

    fn register(&self, stream: TcpStream, owner_pid: u64, leftover: Vec<u8>) -> i32 {
        let _ = stream.set_nonblocking(true);
        let fd = stream.as_raw_fd();
        let mut init_msgs: Vec<Value> = Vec::new();
        let mut buf = leftover;
        let mut closed = false;
        while !buf.is_empty() {
            match try_parse_ws_frame(&mut buf) {
                Ok(Some(WsFrame::Text(t))) => {
                    self.frames_in.fetch_add(1, Ordering::Relaxed);
                    init_msgs.push(Value::vec(vec![
                        Value::keyword("ec.ws/in"),
                        Value::keyword("text"),
                        Value::string(&t),
                    ]));
                }
                Ok(Some(WsFrame::Binary(b))) => {
                    self.frames_in.fetch_add(1, Ordering::Relaxed);
                    init_msgs.push(Value::vec(vec![
                        Value::keyword("ec.ws/in"),
                        Value::keyword("binary"),
                        Value::bytes(&b),
                    ]));
                }
                Ok(Some(WsFrame::Ping(p))) => {
                    init_msgs.push(Value::vec(vec![Value::keyword("ec.ws/ping"), Value::bytes(&p)]));
                }
                Ok(Some(WsFrame::Pong(_))) => {}
                Ok(Some(WsFrame::Close)) | Err(_) => {
                    closed = true;
                    break;
                }
                Ok(None) => break,
            }
        }
        self.total_upgraded.fetch_add(1, Ordering::Relaxed);
        if !closed {
            self.conns.lock().unwrap().insert(fd, WsConnEntry { stream, owner_pid, buf });
            let _ = self.poller.add(fd, READABLE);
        } else {
            init_msgs.push(Value::vec(vec![Value::keyword("ec.ws/closed")]));
        }
        for m in init_msgs {
            procs().send(&Value::pid(owner_pid), m);
        }
        fd
    }

    fn unregister(&self, fd: i32) {
        if self.conns.lock().unwrap().remove(&fd).is_some() {
            self.poller.delete(fd);
        }
    }

    fn active_count(&self) -> usize {
        self.conns.lock().unwrap().len()
    }
}

static WS_REACTOR: OnceLock<WsReactor> = OnceLock::new();
fn ws_reactor() -> &'static WsReactor {
    WS_REACTOR.get_or_init(WsReactor::new)
}

fn apply_ws_reply(res: Value, st: Value, w: &Arc<Mutex<TcpStream>>) -> (Value, bool) {
    if let Some(h) = res.as_heap() {
        if let crate::value::HeapPayload::Vec(xs) = &h.payload {
            if let Some(tag) = xs.first().and_then(|v| v.as_atom()) {
                let tn = atom_name(tag);
                if (tn == "push" || tn == "reply") && xs.len() >= 4 {
                    let op_name = xs[1].as_atom().map(atom_name).unwrap_or_else(|| "text".into());
                    let op = if op_name == "binary" { 0x2 } else { 0x1 };
                    let bytes = value_bytes(&xs[2]);
                    let failed = write_ws_frame_tcp(&mut *w.lock().unwrap(), op, &bytes).is_err();
                    return (xs[3].clone(), failed);
                }
                if tn == "push" && xs.len() == 3 {
                    let (handled_list, failed_list) = send_ws_frames_list(&xs[1], w);
                    if handled_list {
                        return (xs[2].clone(), failed_list);
                    }
                    let bytes = value_bytes(&xs[1]);
                    let failed = write_ws_frame_tcp(&mut *w.lock().unwrap(), 0x1, &bytes).is_err();
                    return (xs[2].clone(), failed);
                }
                if tn == "ok" && xs.len() >= 2 {
                    return (xs[1].clone(), false);
                }
                if tn == "stop" {
                    let _ = write_ws_frame_tcp(&mut *w.lock().unwrap(), 0x8, &[]);
                    return (xs.get(1).cloned().unwrap_or(st), true);
                }
            }
        }
    }
    (res, false)
}

/// Attach an upgraded RFC 6455 WebSocket directly onto the shared non-blocking
/// `epoll` `WsReactor` + a 160-byte stackless M:N `FiberScheduler` actor (0 OS threads/socket!).
fn attach_stackless_websocket_session(
    mut rt: EvalRuntime,
    ws_id: u64,
    reader_stream: TcpStream,
    leftover: Vec<u8>,
    writer_arc: Arc<Mutex<TcpStream>>,
    handlers: Value,
    has_init: bool,
    init_state_arg: Value,
) {
    let self_pid = rt.self_pid;
    let realm_id = rt.realm_id;
    let init_fn = handlers.map_get(&Value::keyword("init"));
    let in_fn = handlers.map_get(&Value::keyword("handle-in"));
    let info_fn = handlers.map_get(&Value::keyword("handle-info"));
    let term_fn = handlers.map_get(&Value::keyword("terminate"));

    let init_arg = if has_init { init_state_arg } else { Value::reference(ws_id) };
    let init_state = if !init_fn.is_nil() {
        match rt.apply_value(&init_fn, &[init_arg]) {
            Ok(v) => {
                let (st, stop) = apply_ws_reply(v, Value::empty_map(), &writer_arc);
                if stop {
                    web_hub().ws_writers.write().unwrap().remove(&ws_id);
                    procs().finish_pid(self_pid, Value::keyword("normal"));
                    return;
                }
                st
            }
            Err(e) => {
                eprintln!("[ec.ws] init error: {}", e);
                Value::empty_map()
            }
        }
    } else {
        Value::empty_map()
    };

    let fd_slot = Arc::new(std::sync::atomic::AtomicI32::new(-1));
    let fd_for_handler = Arc::clone(&fd_slot);
    let writer_c = Arc::clone(&writer_arc);

    let fiber_fn: crate::runtime::fiber_sched::NativeFiberFn =
        Arc::new(move |frt: &mut EvalRuntime, msg: Value, state: Value| {
            let mut next_state = state;
            let mut should_stop = false;
            let mut handled = false;
            if let Some(h) = msg.as_heap() {
                if let crate::value::HeapPayload::Vec(xs) = &h.payload {
                    if let Some(tag) = xs.first().and_then(|v| v.as_atom()) {
                        match atom_name(tag).as_str() {
                            "ec.ws/closed" => {
                                should_stop = true;
                                handled = true;
                            }
                            "ec.ws/ping" => {
                                let p = xs.get(1).map(value_bytes).unwrap_or_default();
                                if write_ws_frame_tcp(&mut *writer_c.lock().unwrap(), 0xA, &p).is_err() {
                                    should_stop = true;
                                }
                                handled = true;
                            }
                            "ec.ws/send" => {
                                let op = xs.get(1).and_then(|v| v.as_atom()).map(atom_name).unwrap_or_else(|| "text".into());
                                let code = if op == "binary" { 0x2 } else { 0x1 };
                                let data = xs.get(2).map(value_bytes).unwrap_or_default();
                                if write_ws_frame_tcp(&mut *writer_c.lock().unwrap(), code, &data).is_err() {
                                    should_stop = true;
                                }
                                handled = true;
                            }
                            "ec.ws/in" if xs.len() >= 3 => {
                                handled = true;
                                if !in_fn.is_nil() {
                                    let frame_tuple = Value::vec(vec![xs[2].clone(), xs[1].clone()]);
                                    match frt.apply_value(&in_fn, &[frame_tuple, next_state.clone()]) {
                                        Ok(r) => {
                                            let (ns, stop) = apply_ws_reply(r, next_state, &writer_c);
                                            next_state = ns;
                                            should_stop = stop;
                                        }
                                        Err(e) => eprintln!("[ec.ws] handle-in error: {}", e),
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
            if !handled && !info_fn.is_nil() {
                match frt.apply_value(&info_fn, &[msg, next_state.clone()]) {
                    Ok(r) => {
                        let (ns, stop) = apply_ws_reply(r, next_state, &writer_c);
                        next_state = ns;
                        should_stop = stop;
                    }
                    Err(e) => eprintln!("[ec.ws] handle-info error: {}", e),
                }
            }
            if should_stop {
                if !term_fn.is_nil() {
                    let _ = frt.apply_value(&term_fn, &[Value::keyword("normal"), next_state]);
                }
                let fd = fd_for_handler.load(Ordering::Acquire);
                if fd >= 0 {
                    ws_reactor().unregister(fd);
                }
                web_hub().ws_writers.write().unwrap().remove(&ws_id);
                return Ok(Value::vec(vec![Value::keyword("stop"), Value::keyword("normal")]));
            }
            Ok(Value::vec(vec![Value::keyword("continue"), next_state]))
        });

    crate::runtime::fiber_sched::fiber_scheduler().register_native_actor(
        self_pid,
        realm_id,
        init_state,
        fiber_fn,
        Arc::clone(&rt.world),
        Arc::clone(&rt.world_ver),
        rt.current_ns.clone(),
        rt.silent,
    );
    crate::runtime::fiber_sched::fiber_scheduler().notify_mailbox(self_pid);
    let fd = ws_reactor().register(reader_stream, self_pid, leftover);
    fd_slot.store(fd, Ordering::Release);
}

pub fn start_http_server(
    rt_template: &EvalRuntime,
    host: &str,
    port: u16,
    handler: Value,
) -> Result<Value, String> {
    let listener = TcpListener::bind((host, port))
        .map_err(|e| format!("ec.http/serve! bind({}:{}): {}", host, port, e))?;
    let actual_port = listener.local_addr().map_err(|e| e.to_string())?.port();
    listener.set_nonblocking(true).map_err(|e| e.to_string())?;

    let id = web_hub().next_server.fetch_add(1, Ordering::Relaxed);
    let stop_flag = Arc::new(AtomicBool::new(false));
    let handle = Arc::new(HttpServerHandle {
        id,
        host: host.to_string(),
        port: actual_port,
        stop_flag: Arc::clone(&stop_flag),
    });
    web_hub().servers.write().unwrap().insert(id, Arc::clone(&handle));

    let world = Arc::clone(&rt_template.world);
    let world_ver = Arc::clone(&rt_template.world_ver);
    let def_ns = rt_template.current_ns.clone();
    let silent = rt_template.silent;

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    let mut uring_opt = crate::runtime::io_uring_reactor::linux_uring::IoUringRing::new(32).ok();
    #[cfg(not(all(target_os = "linux", target_arch = "x86_64")))]
    let uring_opt: Option<()> = None;

    let reactor_kw = if uring_opt.is_some() {
        ACTIVE_REACTOR_URING.store(true, Ordering::Release);
        "io-uring"
    } else {
        Poller::backend_name()
    };

    std::thread::spawn(move || {
        let lfd = listener.as_raw_fd();
        let poller = if uring_opt.is_none() {
            Poller::new().ok().inspect(|p| {
                let _ = p.add(lfd, READABLE);
            })
        } else {
            None
        };
        let mut evs = [PollEvent::default(); 4];
        while !stop_flag.load(Ordering::Acquire) {
            let accepted_stream: std::io::Result<TcpStream> = {
                #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
                {
                    if let Some(ref mut ring) = uring_opt {
                        match ring.accept_one_timeout_ms(lfd, 25) {
                            Ok(Some(cfd)) => {
                                IO_URING_ACCEPTS.fetch_add(1, Ordering::Relaxed);
                                Ok(unsafe { std::os::unix::io::FromRawFd::from_raw_fd(cfd) })
                            }
                            Ok(None) => continue,
                            Err(_) => {
                                // Cleanly fall back to nonblocking accept on unexpected kernel error
                                uring_opt = None;
                                listener.accept().map(|(s, _)| s)
                            }
                        }
                    } else {
                        listener.accept().map(|(s, _)| s)
                    }
                }
                #[cfg(not(all(target_os = "linux", target_arch = "x86_64")))]
                {
                    listener.accept().map(|(s, _)| s)
                }
            };
            match accepted_stream {
                Ok(stream) => {
                    let world_c = Arc::clone(&world);
                    let world_ver_c = Arc::clone(&world_ver);
                    let ns_c = def_ns.clone();
                    let handler_c = handler.clone();
                    let mut fallback_stream = stream.try_clone().ok();
                    let queued = http_worker_pool().try_execute(move || {
                        let _ = stream.set_nonblocking(false);
                        let _ = stream.set_read_timeout(Some(Duration::from_secs(15)));
                        let peer_addr = stream.peer_addr().ok();
                        let Ok(writer_stream) = stream.try_clone() else { return; };
                        let mut reader = BufReader::new(stream);
                        let Ok(Some((method, path, query, headers, body))) = parse_http_request(&mut reader) else {
                            return;
                        };
                        let realm_id = world_c.read().unwrap().realm_id;
                        let (child_pid, _) = procs().alloc_pid_in_realm(realm_id);
                        let mut rt = EvalRuntime::from_shared(world_c, world_ver_c, ns_c, child_pid, silent);
                        let conn_id = web_hub().next_conn.fetch_add(1, Ordering::Relaxed);
                        let writer_arc = Arc::new(Mutex::new(writer_stream));
                        web_hub().sse_streams.write().unwrap().insert(conn_id, Arc::clone(&writer_arc));

                        let conn_val = build_conn_value(conn_id, &method, &path, &query, &headers, &body, peer_addr);
                        crate::arena_ec::arena_reset();
                        let res = rt.apply_value(&handler_c, &[conn_val]);
                        crate::arena_ec::arena_reset();
                        web_hub().sse_streams.write().unwrap().remove(&conn_id);

                        let mut ws_detached = false;
                        match res {
                            Ok(resp) => {
                                if resp.map_get(&Value::keyword("__ec_sse_sent__")).is_truthy() {
                                    // SSE handler already wrote response & chunks
                                } else if resp.map_get(&Value::keyword("__ec_ws_upgrade__")).is_truthy() {
                                    if let Some(ws_key) = headers.get("sec-websocket-key") {
                                        let accept = ws_accept_key(ws_key);
                                        let hs = format!(
                                            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {}\r\n\r\n",
                                            accept
                                        );
                                        if writer_arc.lock().unwrap().write_all(hs.as_bytes()).is_ok() {
                                            let _ = writer_arc.lock().unwrap().flush();
                                            let ws_id = web_hub().next_conn.fetch_add(1, Ordering::Relaxed);
                                            web_hub().ws_writers.write().unwrap().insert(ws_id, Arc::clone(&writer_arc));
                                            let handlers = resp.map_get(&Value::keyword("handlers"));
                                            let has_init = resp.map_get(&Value::keyword("__ec_ws_has_init__")).is_truthy();
                                            let init_st = resp.map_get(&Value::keyword("init-state"));
                                            let leftover = reader.buffer().to_vec();
                                            let raw_reader = reader.into_inner();
                                            ws_detached = true;
                                            attach_stackless_websocket_session(rt, ws_id, raw_reader, leftover, writer_arc, handlers, has_init, init_st);
                                        }
                                    }
                                } else {
                                    let _ = write_http_response(&mut *writer_arc.lock().unwrap(), &resp);
                                }
                            }
                            Err(e) => {
                                let err_body = format!("Internal Server Error: {}", e);
                                let mut m = Value::empty_map();
                                m = m.map_assoc(Value::keyword("status"), Value::int(500));
                                m = m.map_assoc(Value::keyword("resp-body"), Value::string(&err_body));
                                let _ = write_http_response(&mut *writer_arc.lock().unwrap(), &m);
                            }
                        }
                        if !ws_detached {
                            procs().finish_pid(child_pid, Value::keyword("normal"));
                        }
                    });
                    if !queued {
                        if let Some(ref mut fs) = fallback_stream {
                            let _ = fs.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 16\r\nConnection: close\r\n\r\nserver busy (503)");
                        }
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    if let Some(ref p) = poller {
                        // Phase 1: Zero-sleep epoll/kqueue wait! Wakes in microseconds on incoming TCP SYN!
                        p.wait(&mut evs, 50);
                    } else {
                        std::thread::sleep(Duration::from_millis(1));
                    }
                }
                Err(_) => break,
            }
        }
        web_hub().servers.write().unwrap().remove(&id);
    });

    let mut info = Value::empty_map();
    info = info.map_assoc(Value::keyword("__type"), Value::keyword("ec.http/server"));
    info = info.map_assoc(Value::keyword("id"), Value::int(id as i64));
    info = info.map_assoc(Value::keyword("host"), Value::string(host));
    info = info.map_assoc(Value::keyword("port"), Value::int(actual_port as i64));
    info = info.map_assoc(Value::keyword("reactor"), Value::keyword(reactor_kw));
    Ok(info)
}

// ============================================================================
// 5. Native Dispatch (`ec.http/*`, `ec.ws/*`, `ec.pubsub/*`)
// ============================================================================


fn extract_multipart_boundary(content_type: &str) -> Option<String> {
    for part in content_type.split(';').skip(1) {
        let trimmed = part.trim();
        if trimmed.len() >= 9 && trimmed[..9].eq_ignore_ascii_case("boundary=") {
            let mut val = trimmed[9..].trim();
            if val.len() >= 2 && val.starts_with('"') && val.ends_with('"') {
                val = &val[1..val.len() - 1];
            }
            if !val.is_empty() {
                return Some(val.to_string());
            }
        }
    }
    None
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || needle.len() > haystack.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn extract_quoted_param(header_val: &str, key: &str) -> Option<String> {
    let needle = format!("{}=\"", key);
    let lower = header_val.to_ascii_lowercase();
    let idx = lower.find(&needle)?;
    let rest = &header_val[idx + needle.len()..];
    let end = rest.find('"').unwrap_or(rest.len());
    Some(rest[..end].to_string())
}

fn parse_multipart(content_type: &str, body: &[u8]) -> Value {
    let Some(boundary) = extract_multipart_boundary(content_type) else {
        return Value::empty_map();
    };
    let delim = format!("--{}", boundary).into_bytes();
    let mut out = Value::empty_map();
    let Some(first) = find_bytes(body, &delim) else {
        return out;
    };
    let mut pos = first + delim.len();
    while pos < body.len() {
        if body[pos..].starts_with(b"--") {
            break;
        }
        if body[pos..].starts_with(b"\r\n") {
            pos += 2;
        } else if body[pos..].starts_with(b"\n") {
            pos += 1;
        }
        let next_rel = match find_bytes(&body[pos..], &delim) {
            Some(i) => i,
            None => break,
        };
        let mut part = &body[pos..pos + next_rel];
        if part.ends_with(b"\r\n") {
            part = &part[..part.len() - 2];
        } else if part.ends_with(b"\n") {
            part = &part[..part.len() - 1];
        }
        pos += next_rel + delim.len();

        let (hdr_bytes, payload) = if let Some(sep) = find_bytes(part, b"\r\n\r\n") {
            (&part[..sep], &part[sep + 4..])
        } else if let Some(sep) = find_bytes(part, b"\n\n") {
            (&part[..sep], &part[sep + 2..])
        } else {
            continue;
        };

        let hdr_str = String::from_utf8_lossy(hdr_bytes);
        let mut field_name: Option<String> = None;
        let mut filename: Option<String> = None;
        let mut part_ct: Option<String> = None;
        for line in hdr_str.lines() {
            if let Some((k, v)) = line.split_once(':') {
                let kl = k.trim().to_ascii_lowercase();
                let vt = v.trim();
                if kl == "content-disposition" {
                    field_name = extract_quoted_param(vt, "name");
                    filename = extract_quoted_param(vt, "filename");
                } else if kl == "content-type" {
                    part_ct = Some(vt.to_string());
                }
            }
        }
        if let Some(name) = field_name {
            let val_bytes = match std::str::from_utf8(payload) {
                Ok(s) => Value::string(s),
                Err(_) => Value::bytes(&payload),
            };
            let entry = if let Some(fname) = filename {
                let mut m = Value::empty_map();
                m = m.map_assoc(Value::keyword("filename"), Value::string(&fname));
                m = m.map_assoc(
                    Value::keyword("content-type"),
                    part_ct.as_deref().map(Value::string).unwrap_or_else(Value::nil),
                );
                m = m.map_assoc(Value::keyword("bytes"), val_bytes);
                m
            } else {
                val_bytes
            };
            out = out.map_assoc(Value::string(&name), entry);
        }
    }
    out
}


// ============================================================================
// Frontier 39: Native `io_uring` Keep-Alive Binary-Framed RPC Reactor (`ec.rpc/*`)
//   Zero HTTP headers, zero JSON, zero base64, zero fiber poll sleep, TCP_NODELAY!
// ============================================================================

struct BinRpcHub {
    next_id: AtomicU64,
    servers: RwLock<HashMap<u64, Arc<AtomicBool>>>,
    clients: RwLock<HashMap<u64, Arc<Mutex<TcpStream>>>>,
}

fn bin_rpc_hub() -> &'static BinRpcHub {
    static HUB: OnceLock<BinRpcHub> = OnceLock::new();
    HUB.get_or_init(|| BinRpcHub {
        next_id: AtomicU64::new(1),
        servers: RwLock::new(HashMap::new()),
        clients: RwLock::new(HashMap::new()),
    })
}

fn extract_bytes_arg(v: &Value) -> Result<Vec<u8>, String> {
    match v.as_heap().map(|h| &h.payload) {
        Some(crate::value::HeapPayload::Bytes { buf, start, len }) => {
            Ok(buf[(*start as usize)..((*start + *len) as usize)].to_vec())
        }
        _ => Err("ec.rpc binary frame expects a byte buffer".into()),
    }
}

fn start_bin_rpc_server(
    rt_template: &EvalRuntime,
    host: &str,
    port: u16,
    handler: Value,
) -> Result<Value, String> {
    let listener = TcpListener::bind((host, port))
        .map_err(|e| format!("ec.rpc/serve-bin! bind({}:{}): {}", host, port, e))?;
    let actual_port = listener.local_addr().map_err(|e| e.to_string())?.port();
    listener.set_nonblocking(true).map_err(|e| e.to_string())?;

    let id = bin_rpc_hub().next_id.fetch_add(1, Ordering::Relaxed);
    let stop_flag = Arc::new(AtomicBool::new(false));
    bin_rpc_hub().servers.write().unwrap().insert(id, Arc::clone(&stop_flag));

    let world = Arc::clone(&rt_template.world);
    let world_ver = Arc::clone(&rt_template.world_ver);
    let def_ns = rt_template.current_ns.clone();
    let silent = rt_template.silent;

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    let mut uring_opt = crate::runtime::io_uring_reactor::linux_uring::IoUringRing::new(32).ok();
    #[cfg(not(all(target_os = "linux", target_arch = "x86_64")))]
    let uring_opt: Option<()> = None;

    let reactor_kw = if uring_opt.is_some() { "io-uring" } else { "epoll" };

    std::thread::spawn(move || {
        #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
        let lfd = listener.as_raw_fd();
        while !stop_flag.load(Ordering::Acquire) {
            let accepted: std::io::Result<TcpStream> = {
                #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
                {
                    if let Some(ref mut ring) = uring_opt {
                        match ring.accept_one_timeout_ms(lfd, 20) {
                            Ok(Some(cfd)) => {
                                IO_URING_ACCEPTS.fetch_add(1, Ordering::Relaxed);
                                Ok(unsafe { std::os::unix::io::FromRawFd::from_raw_fd(cfd) })
                            }
                            Ok(None) => continue,
                            Err(_) => {
                                uring_opt = None;
                                listener.accept().map(|(s, _)| s)
                            }
                        }
                    } else {
                        listener.accept().map(|(s, _)| s)
                    }
                }
                #[cfg(not(all(target_os = "linux", target_arch = "x86_64")))]
                {
                    listener.accept().map(|(s, _)| s)
                }
            };
            match accepted {
                Ok(mut stream) => {
                    let world_c = Arc::clone(&world);
                    let world_ver_c = Arc::clone(&world_ver);
                    let ns_c = def_ns.clone();
                    let handler_c = handler.clone();
                    let stop_c = Arc::clone(&stop_flag);
                    let _ = std::thread::Builder::new().stack_size(8 * 1024 * 1024).spawn(move || {
                        let _ = stream.set_nonblocking(false);
                        let _ = stream.set_nodelay(true);
                        let _ = stream.set_read_timeout(Some(Duration::from_millis(500)));
                        let realm_id = world_c.read().unwrap().realm_id;
                        let (child_pid, _) = procs().alloc_pid_in_realm(realm_id);
                        let mut rt = EvalRuntime::from_shared(world_c, world_ver_c, ns_c, child_pid, silent);
                        let mut hdr = [0u8; 4];
                        while !stop_c.load(Ordering::Acquire) {
                            match stream.read_exact(&mut hdr) {
                                Ok(()) => {
                                    let len = u32::from_le_bytes(hdr) as usize;
                                    if len > 16 * 1024 * 1024 {
                                        break;
                                    }
                                    let mut payload = vec![0u8; len];
                                    if stream.read_exact(&mut payload).is_err() {
                                        break;
                                    }
                                    let req_v = Value::bytes(&payload);
                                    crate::arena_ec::arena_reset();
                                    let resp_bytes = match rt.apply_value(&handler_c, &[req_v]) {
                                        Ok(rv) => extract_bytes_arg(&rv).unwrap_or_default(),
                                        Err(_) => Vec::new(),
                                    };
                                    let rlen = (resp_bytes.len() as u32).to_le_bytes();
                                    if stream.write_all(&rlen).is_err() || stream.write_all(&resp_bytes).is_err() {
                                        break;
                                    }
                                }
                                Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock || e.kind() == std::io::ErrorKind::TimedOut => {
                                    continue;
                                }
                                Err(_) => break,
                            }
                        }
                        procs().finish_pid(child_pid, Value::keyword("normal"));
                    });
                }
                Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(2));
                }
                Err(_) => break,
            }
        }
    });

    let mut m = Value::empty_map();
    m = m.map_assoc(Value::keyword("id"), Value::int(id as i64));
    m = m.map_assoc(Value::keyword("port"), Value::int(actual_port as i64));
    m = m.map_assoc(Value::keyword("reactor"), Value::keyword(reactor_kw));
    Ok(m)
}

pub fn dispatch_ec_web(
    rt: &EvalRuntime,
    name: &str,
    args: &[Value],
) -> Result<Option<Value>, String> {
    if !name.starts_with("ec.http/") && !name.starts_with("ec.ws/") && !name.starts_with("ec.pubsub/") && !name.starts_with("ec.rpc/") {
        return Ok(None);
    }
    if matches!(name, "ec.http/serve!" | "ec.http/request" | "ec.http/stream-start") {
        if let Some(ref caps) = rt.world.read().unwrap().caps {
            caps.check_net(name)?;
        }
    }
    let val = match name {
        "ec.http/pool-stats" => {
            let st = http_worker_pool().stats();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("workers"), Value::int(st.workers as i64));
            m = m.map_assoc(Value::keyword("max-queue"), Value::int(st.max_queue as i64));
            m = m.map_assoc(Value::keyword("queued"), Value::int(st.queued as i64));
            m = m.map_assoc(Value::keyword("active"), Value::int(st.active as i64));
            m = m.map_assoc(Value::keyword("dispatched"), Value::int(st.dispatched as i64));
            m = m.map_assoc(Value::keyword("completed"), Value::int(st.completed as i64));
            m = m.map_assoc(Value::keyword("rejected"), Value::int(st.rejected as i64));
            m = m.map_assoc(
                Value::keyword("reactor"),
                Value::keyword(if ACTIVE_REACTOR_URING.load(Ordering::Acquire) { "io-uring" } else { "epoll" }),
            );
            m = m.map_assoc(
                Value::keyword("io-uring-accepts"),
                Value::int(IO_URING_ACCEPTS.load(Ordering::Relaxed) as i64),
            );
            m
        }
        "ec.rpc/serve-bin!" => {
            let host = value_to_string_loose(&args[0]);
            let port = args[1].as_int().unwrap_or(0) as u16;
            let handler = args[2].clone();
            start_bin_rpc_server(rt, &host, port, handler)?
        }
        "ec.rpc/connect-bin" => {
            let host = value_to_string_loose(&args[0]);
            let port = args[1].as_int().unwrap_or(0) as u16;
            let stream = TcpStream::connect((host.as_str(), port))
                .map_err(|e| format!("ec.rpc/connect-bin failed: {}", e))?;
            let _ = stream.set_nodelay(true);
            let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
            let cid = bin_rpc_hub().next_id.fetch_add(1, Ordering::Relaxed);
            bin_rpc_hub().clients.write().unwrap().insert(cid, Arc::new(Mutex::new(stream)));
            Value::int(cid as i64)
        }
        "ec.rpc/call-bin!" => {
            let cid = args[0].as_int().ok_or("ec.rpc/call-bin! expects client id")? as u64;
            let req_bytes = extract_bytes_arg(&args[1])?;
            let stream_arc = bin_rpc_hub().clients.read().unwrap().get(&cid).cloned()
                .ok_or_else(|| format!("ec.rpc/call-bin!: unknown client {}", cid))?;
            let mut stream = stream_arc.lock().unwrap();
            let len_b = (req_bytes.len() as u32).to_le_bytes();
            stream.write_all(&len_b).map_err(|e| format!("ec.rpc write len: {}", e))?;
            stream.write_all(&req_bytes).map_err(|e| format!("ec.rpc write body: {}", e))?;
            let mut rhdr = [0u8; 4];
            stream.read_exact(&mut rhdr).map_err(|e| format!("ec.rpc read len: {}", e))?;
            let rlen = u32::from_le_bytes(rhdr) as usize;
            let mut rbuf = vec![0u8; rlen];
            stream.read_exact(&mut rbuf).map_err(|e| format!("ec.rpc read body: {}", e))?;
            Value::bytes(&rbuf)
        }
        "ec.rpc/close-bin!" => {
            let cid = args[0].as_int().unwrap_or(0) as u64;
            bin_rpc_hub().clients.write().unwrap().remove(&cid);
            Value::keyword("ok")
        }
        "ec.rpc/stop-bin!" => {
            let sid = args[0].as_int().unwrap_or(0) as u64;
            if let Some(flag) = bin_rpc_hub().servers.write().unwrap().remove(&sid) {
                flag.store(true, Ordering::Release);
            }
            Value::keyword("stopped")
        }
                "ec.http/serve!" => {
            let host = value_to_string_loose(&args[0]);
            let port = args[1].as_int().unwrap_or(0) as u16;
            let handler = args[2].clone();
            start_http_server(rt, &host, port, handler)?
        }
        "ec.http/server-port" => {
            let hval = if let Some(h) = args[0].as_heap() {
                if let crate::value::HeapPayload::Tuple(xs) = &h.payload {
                    xs.get(1).cloned().unwrap_or_else(|| args[0].clone())
                } else {
                    args[0].clone()
                }
            } else {
                args[0].clone()
            };
            let id = hval.as_ref_id().ok_or("ec.http/server-port expects server handle")?;
            let port = web_hub()
                .servers
                .read()
                .unwrap()
                .get(&id)
                .map(|s| s.port as i64)
                .unwrap_or(0);
            Value::int(port)
        }
        "ec.http/server-alive?" => {
            let id = args[0]
                .as_int()
                .or_else(|| args[0].map_get(&Value::keyword("id")).as_int())
                .or_else(|| args[0].as_ref_id().map(|r| r as i64))
                .unwrap_or(0) as u64;
            let alive = web_hub()
                .servers
                .read()
                .unwrap()
                .get(&id)
                .map(|h| !h.stop_flag.load(Ordering::Acquire))
                .unwrap_or(false);
            Value::bool(alive)
        }
        "ec.http/stop!" => {
            let id = args[0]
                .as_int()
                .or_else(|| args[0].map_get(&Value::keyword("id")).as_int())
                .or_else(|| args[0].as_ref_id().map(|r| r as i64))
                .unwrap_or(0) as u64;
            if let Some(h) = web_hub().servers.write().unwrap().remove(&id) {
                h.stop_flag.store(true, Ordering::Release);
            }
            Value::keyword("ok")
        }
        "ec.http/port" => args[0].map_get(&Value::keyword("port")),
        "ec.http/request" => {
            let spec = &args[0];
            let method = spec
                .map_get(&Value::keyword("method"))
                .as_str_owned()
                .unwrap_or_else(|| "GET".to_string());
            let url = spec
                .map_get(&Value::keyword("url"))
                .as_str_owned()
                .ok_or("ec.http/request: missing :url")?;
            let timeout_ms = spec
                .map_get(&Value::keyword("timeout-ms"))
                .as_int()
                .unwrap_or(30_000)
                .max(100) as u64;
            let verify_peer = {
                let v = spec.map_get(&Value::keyword("verify-peer"));
                if v.is_nil() { true } else { v.is_truthy() }
            };
            let body_v = spec.map_get(&Value::keyword("body"));
            let body_bytes: Vec<u8> = if body_v.is_nil() {
                Vec::new()
            } else if let Some(s) = body_v.as_str_owned() {
                s.into_bytes()
            } else if let Some(h) = body_v.as_heap() {
                match &h.payload {
                    HeapPayload::Bytes { buf, start, len } | HeapPayload::Str { buf, start, len } => {
                        buf[*start as usize..(*start + *len) as usize].to_vec()
                    }
                    _ => Vec::new(),
                }
            } else {
                Vec::new()
            };
            let mut hdrs: Vec<(String, String)> = Vec::new();
            let hval = spec.map_get(&Value::keyword("headers"));
            if let Some(h) = hval.as_heap() {
                match &h.payload {
                    HeapPayload::ChampMap(m) => {
                        let mut ps = Vec::new();
                        m.collect_entries(&mut ps);
                        for (k, v) in ps {
                            hdrs.push((value_to_string_loose(&k), value_to_string_loose(&v)));
                        }
                    }
                    HeapPayload::ShapeMap { .. } => {
                        for (k, v) in hval.map_entries() {
                            hdrs.push((value_to_string_loose(&k), value_to_string_loose(&v)));
                        }
                    }
                    HeapPayload::Vec(xs) => {
                        for item in xs.iter() {
                            if let Some(ih) = item.as_heap() {
                                if let HeapPayload::Vec(pair) = &ih.payload {
                                    if pair.len() >= 2 {
                                        hdrs.push((value_to_string_loose(&pair[0]), value_to_string_loose(&pair[1])));
                                    }
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }
            let resp = crate::tls_ec::http_request(&method, &url, &hdrs, &body_bytes, timeout_ms, verify_peer)?;
            let mut rmap = Value::empty_map();
            rmap = rmap.map_assoc(Value::keyword("status"), Value::int(resp.status as i64));
            rmap = rmap.map_assoc(Value::keyword("reason"), Value::string(&resp.reason));
            let mut rhmap = Value::empty_map();
            for (k, v) in resp.headers {
                rhmap = rhmap.map_assoc(Value::string(&k), Value::string(&v));
            }
            rmap = rmap.map_assoc(Value::keyword("headers"), rhmap);
            let bval = match std::str::from_utf8(&resp.body) {
                Ok(s) => Value::string(s),
                Err(_) => Value::bytes(&resp.body),
            };
            rmap = rmap.map_assoc(Value::keyword("body"), bval);
            rmap
        }
        "ec.http/stream-start" => {
            let spec = &args[0];
            let method = spec
                .map_get(&Value::keyword("method"))
                .as_str_owned()
                .unwrap_or_else(|| "GET".to_string());
            let url = spec
                .map_get(&Value::keyword("url"))
                .as_str_owned()
                .ok_or("ec.http/stream-start: missing :url")?;
            let timeout_ms = spec
                .map_get(&Value::keyword("timeout-ms"))
                .as_int()
                .unwrap_or(600_000)
                .max(100) as u64;
            let verify_peer = {
                let v = spec.map_get(&Value::keyword("verify-peer"));
                if v.is_nil() { true } else { v.is_truthy() }
            };
            let body_v = spec.map_get(&Value::keyword("body"));
            let body_bytes: Vec<u8> = if body_v.is_nil() {
                Vec::new()
            } else if let Some(h) = body_v.as_heap() {
                match &h.payload {
                    HeapPayload::Bytes { buf, start, len } | HeapPayload::Str { buf, start, len } => {
                        buf[*start as usize..(*start + *len) as usize].to_vec()
                    }
                    _ => Vec::new(),
                }
            } else {
                Vec::new()
            };
            let mut hdrs: Vec<(String, String)> = Vec::new();
            let hval = spec.map_get(&Value::keyword("headers"));
            for (k, v) in hval.map_entries() {
                hdrs.push((value_to_string_loose(&k), value_to_string_loose(&v)));
            }
            let rid = crate::tls_ec::http_request_stream(
                rt.self_pid,
                method,
                url,
                hdrs,
                body_bytes,
                timeout_ms,
                verify_peer,
                spec.map_get(&Value::keyword("once")).is_truthy(),
                spec.map_get(&Value::keyword("max-body-size")).as_int()
                    .map(|n| n.max(0) as usize),
            );
            Value::tuple(vec![Value::keyword("ok"), Value::reference(rid)])
        }
        "ec.http/stream-cancel" => {
            if let Some(rid) = args[0].as_ref_id().or_else(|| args[0].as_int().map(|n| n as u64)) {
                crate::tls_ec::cancel_http_stream(rid);
            }
            Value::keyword("ok")
        }
        "ec.http/url-encode" => Value::string(&url_encode(&value_to_string_loose(&args[0]))),
        "ec.http/url-decode" => Value::string(&url_decode(&value_to_string_loose(&args[0]))),
        "ec.http/parse-multipart" => parse_multipart(&value_to_string_loose(&args[0]), &value_bytes(&args[1])),
        "ec.http/sse-open!" => {
            let conn = &args[0];
            let conn_id = conn.map_get(&Value::keyword("__conn_id")).as_int().unwrap_or(0) as u64;
            if let Some(w_arc) = web_hub().sse_streams.read().unwrap().get(&conn_id).cloned() {
                let mut hdr = String::from(
                    "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream; charset=utf-8\r\ncache-control: no-cache\r\nconnection: keep-alive\r\n",
                );
                let extra = conn.map_get(&Value::keyword("resp-headers"));
                for (k, v) in extra.map_entries() {
                    let ks = value_to_string_loose(&k);
                    if !ks.eq_ignore_ascii_case("content-type") && !ks.eq_ignore_ascii_case("cache-control") {
                        hdr.push_str(&format!("{}: {}\r\n", ks, value_to_string_loose(&v)));
                    }
                }
                hdr.push_str("\r\n");
                let mut g = w_arc.lock().unwrap();
                let _ = g.write_all(hdr.as_bytes());
                let _ = g.flush();
            }
            conn.clone().map_assoc(Value::keyword("__ec_sse_sent__"), Value::bool(true))
        }
        "ec.http/sse-write!" => {
            let conn = &args[0];
            let conn_id = conn.map_get(&Value::keyword("__conn_id")).as_int().unwrap_or(0) as u64;
            let chunk = value_to_string_loose(&args[1]);
            let ok = if let Some(w_arc) = web_hub().sse_streams.read().unwrap().get(&conn_id).cloned() {
                let mut g = w_arc.lock().unwrap();
                g.write_all(chunk.as_bytes()).is_ok() && g.flush().is_ok()
            } else {
                false
            };
            Value::bool(ok)
        }
        "ec.ws/upgrade" => {
            let conn = args[0].clone();
            let handlers = args[1].clone();
            let mut c = conn.map_assoc(Value::keyword("__ec_ws_upgrade__"), Value::bool(true));
            c = c.map_assoc(Value::keyword("handlers"), handlers);
            if let Some(init_st) = args.get(2) {
                c = c.map_assoc(Value::keyword("init-state"), init_st.clone());
                c = c.map_assoc(Value::keyword("__ec_ws_has_init__"), Value::bool(true));
            }
            c
        }
        "ec.ws/send!" => {
            let target = &args[0];
            let payload = &args[1];
            let op_kw = args.get(2).cloned().unwrap_or_else(|| Value::keyword("text"));
            if let Some(ws_id) = target.as_ref_id() {
                if let Some(w_arc) = web_hub().ws_writers.read().unwrap().get(&ws_id).cloned() {
                    let op = if op_kw.as_atom().map(atom_name).as_deref() == Some("binary") {
                        0x2
                    } else {
                        0x1
                    };
                    let ok = write_ws_frame_tcp(&mut *w_arc.lock().unwrap(), op, &value_bytes(payload)).is_ok();
                    return Ok(Some(Value::bool(ok)));
                }
            }
            // Otherwise route to WebSocket actor PID mailbox
            procs().send(
                target,
                Value::vec(vec![Value::keyword("ec.ws/send"), op_kw, payload.clone()]),
            );
            Value::bool(true)
        }
        "ec.ws/stats" => {
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("reactor"), Value::keyword("epoll-stackless-fiber"));
            m = m.map_assoc(Value::keyword("os-threads-per-socket"), Value::int(0));
            if let Some(r) = WS_REACTOR.get() {
                m = m.map_assoc(Value::keyword("active-sockets"), Value::int(r.active_count() as i64));
                m = m.map_assoc(Value::keyword("total-upgraded"), Value::int(r.total_upgraded.load(Ordering::Relaxed) as i64));
                m = m.map_assoc(Value::keyword("frames-in"), Value::int(r.frames_in.load(Ordering::Relaxed) as i64));
            } else {
                m = m.map_assoc(Value::keyword("active-sockets"), Value::int(0));
                m = m.map_assoc(Value::keyword("total-upgraded"), Value::int(0));
                m = m.map_assoc(Value::keyword("frames-in"), Value::int(0));
            }
            m
        }
        "ec.ws/connect" => {
            let host = value_to_string_loose(&args[0]);
            let port = args[1].as_int().ok_or("ec.ws/connect expects port int")? as u16;
            let path = args.get(2).map(value_to_string_loose).unwrap_or_else(|| "/".to_string());
            let mut stream = TcpStream::connect((host.as_str(), port))
                .map_err(|e| format!("ec.ws/connect({}:{}): {}", host, port, e))?;
            let _ = stream.set_nodelay(true);
            let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
            let req = format!(
                "GET {} HTTP/1.1\r\nHost: {}:{}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
                path, host, port
            );
            stream.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
            stream.flush().map_err(|e| e.to_string())?;
            let mut hdr_buf = Vec::with_capacity(256);
            let mut b = [0u8; 1];
            while hdr_buf.len() < 8192 {
                stream.read_exact(&mut b).map_err(|e| format!("ws handshake read: {}", e))?;
                hdr_buf.push(b[0]);
                if hdr_buf.ends_with(b"\r\n\r\n") {
                    break;
                }
            }
            let hs = String::from_utf8_lossy(&hdr_buf);
            if !hs.contains("101") {
                return Err(format!("ec.ws/connect rejected: {}", hs.lines().next().unwrap_or("")));
            }
            let cid = web_hub().next_conn.fetch_add(1, Ordering::Relaxed);
            web_hub().ws_clients.write().unwrap().insert(cid, Arc::new(Mutex::new(stream)));
            Value::int(cid as i64)
        }
        "ec.ws/client-send!" => {
            let cid = args[0].as_int().ok_or("ec.ws/client-send! expects client id")? as u64;
            let payload = value_bytes(&args[1]);
            let op_kw = args.get(2).and_then(|v| v.as_atom()).map(atom_name).unwrap_or_else(|| "binary".to_string());
            let code = if op_kw == "text" { 0x1 } else { 0x2 };
            let st_arc = web_hub().ws_clients.read().unwrap().get(&cid).cloned()
                .ok_or_else(|| format!("ec.ws/client-send!: unknown client {}", cid))?;
            write_ws_frame_masked(&mut *st_arc.lock().unwrap(), code, &payload).map_err(|e| e.to_string())?;
            Value::bool(true)
        }
        "ec.ws/client-recv" => {
            let cid = args[0].as_int().ok_or("ec.ws/client-recv expects client id")? as u64;
            let timeout_ms = args.get(1).and_then(|v| v.as_int()).unwrap_or(2000).max(1) as u64;
            let st_arc = web_hub().ws_clients.read().unwrap().get(&cid).cloned()
                .ok_or_else(|| format!("ec.ws/client-recv: unknown client {}", cid))?;
            let mut st = st_arc.lock().unwrap();
            let _ = st.set_read_timeout(Some(Duration::from_millis(timeout_ms)));
            match read_ws_frame(&mut *st) {
                Ok(Some(WsFrame::Text(t))) => Value::vec(vec![Value::keyword("text"), Value::string(&t)]),
                Ok(Some(WsFrame::Binary(b))) => Value::vec(vec![Value::keyword("binary"), Value::bytes(&b)]),
                Ok(Some(WsFrame::Close)) | Ok(None) => Value::keyword("closed"),
                Ok(Some(WsFrame::Ping(p))) => Value::vec(vec![Value::keyword("ping"), Value::bytes(&p)]),
                Ok(Some(WsFrame::Pong(p))) => Value::vec(vec![Value::keyword("pong"), Value::bytes(&p)]),
                Err(_) => Value::keyword("timeout"),
            }
        }
        "ec.ws/client-close!" => {
            let cid = args[0].as_int().ok_or("ec.ws/client-close! expects client id")? as u64;
            if let Some(st_arc) = web_hub().ws_clients.write().unwrap().remove(&cid) {
                let _ = write_ws_frame_masked(&mut *st_arc.lock().unwrap(), 0x8, &[]);
                let _ = st_arc.lock().unwrap().shutdown(std::net::Shutdown::Both);
            }
            Value::keyword("ok")
        }
        "ec.pubsub/subscribe" => {
            let topic = value_to_string_loose(&args[0]);
            let pid = args.get(1).and_then(|v| v.as_pid()).unwrap_or(rt.self_pid);
            pubsub().subscribe(rt.realm_id, &topic, pid);
            Value::keyword("ok")
        }
        "ec.pubsub/unsubscribe" => {
            let topic = value_to_string_loose(&args[0]);
            let pid = args.get(1).and_then(|v| v.as_pid()).unwrap_or(rt.self_pid);
            pubsub().unsubscribe(rt.realm_id, &topic, pid);
            Value::keyword("ok")
        }
        "ec.pubsub/broadcast" => {
            let topic = value_to_string_loose(&args[0]);
            let msg = args[1].clone();
            let n = pubsub().broadcast(rt.realm_id, &topic, msg);
            Value::int(n as i64)
        }
        "ec.pubsub/subscribers" => {
            let topic = value_to_string_loose(&args[0]);
            let pids: Vec<Value> = pubsub().subscribers(rt.realm_id, &topic).into_iter().map(Value::pid).collect();
            Value::vec(pids)
        }
        _ => return Ok(None),
    };
    Ok(Some(val))
}

// ============================================================================
// 6. Multi-Tenant `ec realm start` Control Plane Daemon
// ============================================================================

struct MountedTenant {
    name: String,
    root: PathBuf,
    entry: PathBuf,
    generation: u64,
    loaded_ms: f64,
    server_id: Option<u64>,
    realm_id: u64,
}

pub fn cmd_realm(args: &[String], core_path: &Path) -> Result<(), String> {
    if args.is_empty() || args[0] != "start" {
        return Err("usage: ec realm start [--root <dir>] [--socket <path>] [--entry <file.bl>] [--idle N]".into());
    }
    let mut root = PathBuf::from(".");
    let mut sock_path: Option<PathBuf> = None;
    let mut entry: Option<PathBuf> = None;
    let mut extra_paths: Vec<PathBuf> = Vec::new();
    let mut i = 1usize;
    while i < args.len() {
        match args[i].as_str() {
            "--root" if i + 1 < args.len() => {
                root = PathBuf::from(&args[i + 1]);
                i += 2;
            }
            "--socket" if i + 1 < args.len() => {
                sock_path = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--entry" if i + 1 < args.len() => {
                entry = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "-p" | "--path" if i + 1 < args.len() => {
                extra_paths.push(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--foreground" | "--no-ui" | "--commands-only" => {
                i += 1;
            }
            "--idle" | "--log" if i + 1 < args.len() => {
                i += 2;
            }
            _ => {
                i += 1;
            }
        }
    }

    let runtime_dir = std::env::var("XDG_RUNTIME_DIR").unwrap_or_else(|_| "/tmp".into());
    let sock = sock_path.unwrap_or_else(|| PathBuf::from(runtime_dir).join("enchant-realm.sock"));
    if let Some(parent) = sock.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let _ = std::fs::remove_file(&sock);
    let listener = UnixListener::bind(&sock)
        .map_err(|e| format!("ec realm bind({}): {}", sock.display(), e))?;
    let _ = std::fs::set_permissions(&sock, std::fs::Permissions::from_mode(0o600));

    let tenants: Arc<Mutex<HashMap<String, MountedTenant>>> = Arc::new(Mutex::new(HashMap::new()));
    let core_owned = core_path.to_path_buf();

    // Helper to mount/reload a tenant script into its own isolated EvalRuntime
    let mount_tenant = |name: &str, t_root: &Path, t_entry: &Path, gen: u64| -> Result<MountedTenant, String> {
        let t0 = Instant::now();
        let rid = procs().alloc_realm_id();
        crate::host_ec::set_realm_program(rid, name, t_entry);
        let mut rt = EvalRuntime::new(false);
        rt.realm_id = rid;
        {
            let mut w = rt.world.write().unwrap();
            w.realm_id = rid;
            w.cwd = Some(t_root.to_path_buf());
        }
        if let Some(priv_dir) = core_owned.parent().and_then(|p| p.parent()) {
            rt.add_builtin_paths(priv_dir, true);
            rt.add_load_path(priv_dir.join("bootstrap"));
        }
        rt.add_load_path(t_root.to_path_buf());
        if let Some(sp) = t_entry.parent() {
            rt.add_load_path(sp.to_path_buf());
        }
        for ep in extra_paths.iter().rev() {
            rt.add_load_path(ep.clone());
        }
        rt.boot_standard_env(&core_owned)?;
        let src = crate::literate::load_source_bytes(t_entry)?;
        let mut ra = crate::reader::ReaderArena::new();
        let forms = crate::reader::Reader::read_all(&src, &mut ra).map_err(|e| e.msg)?;
        let env = crate::macro_eval::EnvFrame::default();
        let mut last = Value::nil();
        for fid in &forms {
            let v = EvalRuntime::form_to_value(&src, &ra, *fid);
            last = rt.eval_val(&v, &env)?;
        }
        let server_id = last.map_get(&Value::keyword("id")).as_int().map(|n| n as u64);
        Ok(MountedTenant {
            name: name.to_string(),
            root: t_root.to_path_buf(),
            entry: t_entry.to_path_buf(),
            generation: gen,
            loaded_ms: t0.elapsed().as_secs_f64() * 1000.0,
            server_id,
            realm_id: rid,
        })
    };

    if let Some(ref epath) = entry {
        let t = mount_tenant("default", &root, epath, 1)?;
        tenants.lock().unwrap().insert("default".into(), t);
    }

    let mem = crate::mem::MemStats::read_self();
    eprintln!(
        "[ec realm] listening on {} | root={} | VmHWM={:.2} MB",
        sock.display(),
        root.display(),
        mem.hwm_mb()
    );

    for stream_res in listener.incoming() {
        let Ok(mut stream) = stream_res else { break; };
        if !verify_peer_same_uid(stream.as_raw_fd()) {
            let _ = writeln!(stream, "{{\"ok\":false,\"error\":\"unauthorized peer uid\"}}");
            continue;
        }
        let mut reader = BufReader::new(match stream.try_clone() {
            Ok(s) => s,
            Err(_) => continue,
        });
        let mut line = String::new();
        if reader.read_line(&mut line).unwrap_or(0) == 0 {
            continue;
        }
        let req = match json_decode(line.trim()) {
            Ok(v) => v,
            Err(e) => {
                let _ = writeln!(stream, "{{\"ok\":false,\"error\":{:?}}}", e);
                continue;
            }
        };
        let op = value_to_string_loose(&req.map_get(&Value::string("op")));
        match op.as_str() {
            "status" => {
                let ts = tenants.lock().unwrap();
                let mem = crate::mem::MemStats::read_self();
                let mut list = Vec::new();
                for t in ts.values() {
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::string("name"), Value::string(&t.name));
                    m = m.map_assoc(Value::string("generation"), Value::int(t.generation as i64));
                    m = m.map_assoc(Value::string("loaded_ms"), Value::float(t.loaded_ms));
                    list.push(m);
                }
                let mut resp = Value::empty_map();
                resp = resp.map_assoc(Value::string("ok"), Value::bool(true));
                resp = resp.map_assoc(Value::string("tenants"), Value::vec(list));
                resp = resp.map_assoc(Value::string("servers"), Value::int(active_server_count() as i64));
                resp = resp.map_assoc(Value::string("rss_mb"), Value::float((mem.rss_mb() * 100.0).round() / 100.0));
                let _ = writeln!(stream, "{}", json_encode(&resp).unwrap_or_default());
            }
            "mount" | "reload" => {
                let tname = value_to_string_loose(&req.map_get(&Value::string("name")));
                let tentry = PathBuf::from(value_to_string_loose(&req.map_get(&Value::string("entry"))));
                let troot = {
                    let r = req.map_get(&Value::string("root"));
                    if r.is_nil() { root.clone() } else { PathBuf::from(value_to_string_loose(&r)) }
                };
                let prev_gen = {
                    let mut ts = tenants.lock().unwrap();
                    if let Some(old) = ts.remove(&tname) {
                        if let Some(sid) = old.server_id {
                            if let Some(h) = web_hub().servers.read().unwrap().get(&sid).cloned() {
                                h.stop_flag.store(true, Ordering::Release);
                            }
                        }
                        let _ = procs().reap_realm(old.realm_id);
                        old.generation
                    } else {
                        0
                    }
                };
                match mount_tenant(&tname, &troot, &tentry, prev_gen + 1) {
                    Ok(mt) => {
                        let gen = mt.generation;
                        let ms = mt.loaded_ms;
                        tenants.lock().unwrap().insert(tname.clone(), mt);
                        let _ = writeln!(stream, "{{\"ok\":true,\"name\":{:?},\"generation\":{},\"loaded_ms\":{:.2}}}", tname, gen, ms);
                    }
                    Err(e) => {
                        let _ = writeln!(stream, "{{\"ok\":false,\"error\":{:?}}}", e);
                    }
                }
            }
            "stop" => {
                let _ = writeln!(stream, "{{\"ok\":true,\"stopping\":true}}");
                let _ = stream.flush();
                for h in web_hub().servers.read().unwrap().values() {
                    h.stop_flag.store(true, Ordering::Release);
                }
                let _ = std::fs::remove_file(&sock);
                break;
            }
            _ => {
                let _ = writeln!(stream, "{{\"ok\":false,\"error\":\"unknown op\"}}");
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn write_ws_frame_tcp_handles_nonblocking_large_utf8_payload() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().unwrap();
        let client_handle = std::thread::spawn(move || {
            let mut client = TcpStream::connect(addr).expect("connect");
            let mut received = Vec::new();
            for _ in 0..2 {
                // Deliberately read in small slow chunks so the server hits EAGAIN/WouldBlock
                let mut hdr2 = [0u8; 2];
                client.read_exact(&mut hdr2).expect("read hdr2");
                let op = hdr2[0] & 0x0f;
                assert_eq!(op, 0x1, "expected text opcode");
                let b1 = hdr2[1] & 0x7f;
                let len = if b1 == 126 {
                    let mut ext = [0u8; 2];
                    client.read_exact(&mut ext).unwrap();
                    u16::from_be_bytes(ext) as usize
                } else if b1 == 127 {
                    let mut ext = [0u8; 8];
                    client.read_exact(&mut ext).unwrap();
                    u64::from_be_bytes(ext) as usize
                } else {
                    b1 as usize
                };
                let mut payload = vec![0u8; len];
                let mut off = 0;
                while off < len {
                    let take = (len - off).min(4096);
                    let n = client.read(&mut payload[off..off + take]).expect("read chunk");
                    assert!(n > 0, "unexpected eof at {}/{}", off, len);
                    off += n;
                    if off % 32768 == 0 {
                        std::thread::sleep(Duration::from_millis(1));
                    }
                }
                let text = String::from_utf8(payload).expect("frame must be valid UTF-8");
                received.push(text);
            }
            received
        });

        let (reader_stream, _) = listener.accept().expect("accept");
        let mut writer_stream = reader_stream.try_clone().expect("try_clone");
        // Reproduce WsReactor::register setting O_NONBLOCK on the shared open file description
        reader_stream.set_nonblocking(true).expect("set_nonblocking");

        let big_payload = "✦ Workbench · ◀ Earlier · Later ▶ · ".repeat(16_000); // > 600 KB UTF-8
        assert!(big_payload.len() > 512 * 1024);
        write_ws_frame_tcp(&mut writer_stream, 0x1, big_payload.as_bytes())
            .expect("large nonblocking frame 1");
        let second_payload = "{\"rev\":42,\"ok\":true,\"badge\":\"✦\"}";
        write_ws_frame_tcp(&mut writer_stream, 0x1, second_payload.as_bytes())
            .expect("frame 2 after large frame");

        let got = client_handle.join().expect("client thread");
        assert_eq!(got.len(), 2);
        assert_eq!(got[0], big_payload);
        assert_eq!(got[1], second_payload);
    }
}
