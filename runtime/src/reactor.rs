//! Track 3A: Zero-Dependency Linux `epoll` Async I/O Reactor for Stackless Actors.
//!
//! Multiplexes arbitrary concurrent non-blocking TCP / HTTP/1.1 connections on ONE OS
//! thread without tokio/mio/libuv. Each connection is a compact stackless state-machine
//! actor (no per-connection OS thread or heap stack); `epoll_wait` wakes only the
//! ready connection actors and drives them until `WouldBlock`.

use std::collections::HashMap;
use std::io::{ErrorKind, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::io::{AsRawFd, RawFd};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Instant;

const EPOLL_CLOEXEC: i32 = 0x80000;
const EPOLL_CTL_ADD: i32 = 1;
const EPOLL_CTL_DEL: i32 = 2;
const EPOLL_CTL_MOD: i32 = 3;

const EPOLLIN: u32 = 0x001;
const EPOLLOUT: u32 = 0x004;
const EPOLLERR: u32 = 0x008;
const EPOLLHUP: u32 = 0x010;

#[repr(C, packed)]
#[derive(Clone, Copy)]
struct EpollEvent {
    events: u32,
    u64_data: u64,
}

extern "C" {
    fn epoll_create1(flags: i32) -> i32;
    fn epoll_ctl(epfd: i32, op: i32, fd: i32, event: *mut EpollEvent) -> i32;
    fn epoll_wait(epfd: i32, events: *mut EpollEvent, maxevents: i32, timeout: i32) -> i32;
    fn close(fd: i32) -> i32;
}

/// Compact stackless connection actor state machine (zero per-actor thread stack).
#[derive(Clone, Copy, PartialEq, Eq)]
enum ConnPhase {
    Reading,
    Writing,
    Closed,
}

pub struct ConnActor {
    pub actor_id: u64,
    stream: TcpStream,
    phase: ConnPhase,
    req_buf: [u8; 512],
    req_len: usize,
    resp_buf: &'static [u8],
    resp_off: usize,
}

static HTTP_OK_BODY: &[u8] =
    b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 15\r\nConnection: close\r\n\r\nenchant-reactor";

impl ConnActor {
    fn new(actor_id: u64, stream: TcpStream) -> Self {
        Self {
            actor_id,
            stream,
            phase: ConnPhase::Reading,
            req_buf: [0u8; 512],
            req_len: 0,
            resp_buf: HTTP_OK_BODY,
            resp_off: 0,
        }
    }

    /// Drive this stackless actor until it yields (`WouldBlock`) or completes (`Closed`).
    fn step(&mut self) -> ConnPhase {
        loop {
            match self.phase {
                ConnPhase::Reading => {
                    if self.req_len >= self.req_buf.len() {
                        self.phase = ConnPhase::Writing;
                        continue;
                    }
                    match self.stream.read(&mut self.req_buf[self.req_len..]) {
                        Ok(0) => {
                            self.phase = ConnPhase::Closed;
                            return self.phase;
                        }
                        Ok(n) => {
                            self.req_len += n;
                            // Detect end of HTTP headers `\r\n\r\n`
                            if self.req_buf[..self.req_len]
                                .windows(4)
                                .any(|w| w == b"\r\n\r\n")
                            {
                                self.phase = ConnPhase::Writing;
                                continue;
                            }
                        }
                        Err(ref e) if e.kind() == ErrorKind::WouldBlock => {
                            return ConnPhase::Reading;
                        }
                        Err(_) => {
                            self.phase = ConnPhase::Closed;
                            return self.phase;
                        }
                    }
                }
                ConnPhase::Writing => {
                    if self.resp_off >= self.resp_buf.len() {
                        self.phase = ConnPhase::Closed;
                        return self.phase;
                    }
                    match self.stream.write(&self.resp_buf[self.resp_off..]) {
                        Ok(0) => {
                            self.phase = ConnPhase::Closed;
                            return self.phase;
                        }
                        Ok(n) => {
                            self.resp_off += n;
                            if self.resp_off >= self.resp_buf.len() {
                                self.phase = ConnPhase::Closed;
                                return self.phase;
                            }
                        }
                        Err(ref e) if e.kind() == ErrorKind::WouldBlock => {
                            return ConnPhase::Writing;
                        }
                        Err(_) => {
                            self.phase = ConnPhase::Closed;
                            return self.phase;
                        }
                    }
                }
                ConnPhase::Closed => return ConnPhase::Closed,
            }
        }
    }
}

pub struct EpollHttpBenchResult {
    pub requests_served: usize,
    pub concurrency: usize,
    pub verified_ok: usize,
    pub elapsed_ms: f64,
    pub reqs_per_sec: f64,
    pub p50_us: f64,
    pub p99_us: f64,
    pub actor_struct_bytes: usize,
}

fn epoll_add(epfd: RawFd, fd: RawFd, events: u32) -> Result<(), String> {
    let mut ev = EpollEvent {
        events,
        u64_data: fd as u64,
    };
    let rc = unsafe { epoll_ctl(epfd, EPOLL_CTL_ADD, fd, &mut ev) };
    if rc < 0 {
        return Err(format!("epoll_ctl ADD fd={} failed", fd));
    }
    Ok(())
}

fn epoll_mod(epfd: RawFd, fd: RawFd, events: u32) {
    let mut ev = EpollEvent {
        events,
        u64_data: fd as u64,
    };
    unsafe {
        epoll_ctl(epfd, EPOLL_CTL_MOD, fd, &mut ev);
    }
}

fn epoll_del(epfd: RawFd, fd: RawFd) {
    unsafe {
        epoll_ctl(epfd, EPOLL_CTL_DEL, fd, std::ptr::null_mut());
    }
}

/// Live single-threaded Linux `epoll` Stackless Actor HTTP/1.1 benchmark over real TCP loopback.
pub fn run_epoll_http_bench(
    total_requests: usize,
    concurrency: usize,
) -> Result<EpollHttpBenchResult, String> {
    let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| format!("bind: {}", e))?;
    let addr = listener.local_addr().map_err(|e| format!("local_addr: {}", e))?;
    listener
        .set_nonblocking(true)
        .map_err(|e| format!("set_nonblocking: {}", e))?;

    let epfd = unsafe { epoll_create1(EPOLL_CLOEXEC) };
    if epfd < 0 {
        return Err("epoll_create1 failed".into());
    }
    let listen_fd = listener.as_raw_fd();
    epoll_add(epfd, listen_fd, EPOLLIN)?;

    let stop = Arc::new(AtomicBool::new(false));
    let served = Arc::new(AtomicUsize::new(0));
    let stop_srv = stop.clone();
    let served_srv = served.clone();

    // ONE single-threaded epoll reactor drives ALL concurrent connection actors!
    let server_handle = thread::spawn(move || {
        let mut actors: HashMap<RawFd, ConnActor> = HashMap::with_capacity(concurrency * 2);
        let mut events = [EpollEvent {
            events: 0,
            u64_data: 0,
        }; 128];
        let mut next_id: u64 = 1;

        while !stop_srv.load(Ordering::Relaxed) || !actors.is_empty() {
            let n = unsafe { epoll_wait(epfd, events.as_mut_ptr(), events.len() as i32, 10) };
            if n <= 0 {
                continue;
            }
            for i in 0..(n as usize) {
                let ev = events[i];
                let fd = ev.u64_data as RawFd;
                let mask = ev.events;
                if fd == listen_fd {
                    loop {
                        match listener.accept() {
                            Ok((stream, _)) => {
                                let _ = stream.set_nonblocking(true);
                                let _ = stream.set_nodelay(true);
                                let cfd = stream.as_raw_fd();
                                let mut actor = ConnActor::new(next_id, stream);
                                next_id += 1;
                                // Immediately step once (often completes read+write in 1 turn!)
                                match actor.step() {
                                    ConnPhase::Closed => {
                                        served_srv.fetch_add(1, Ordering::Relaxed);
                                    }
                                    ConnPhase::Reading => {
                                        let _ = epoll_add(epfd, cfd, EPOLLIN);
                                        actors.insert(cfd, actor);
                                    }
                                    ConnPhase::Writing => {
                                        let _ = epoll_add(epfd, cfd, EPOLLOUT);
                                        actors.insert(cfd, actor);
                                    }
                                }
                            }
                            Err(ref e) if e.kind() == ErrorKind::WouldBlock => break,
                            Err(_) => break,
                        }
                    }
                } else if let Some(actor) = actors.get_mut(&fd) {
                    if (mask & (EPOLLERR | EPOLLHUP)) != 0 {
                        epoll_del(epfd, fd);
                        actors.remove(&fd);
                        continue;
                    }
                    match actor.step() {
                        ConnPhase::Closed => {
                            epoll_del(epfd, fd);
                            actors.remove(&fd);
                            served_srv.fetch_add(1, Ordering::Relaxed);
                        }
                        ConnPhase::Reading => epoll_mod(epfd, fd, EPOLLIN),
                        ConnPhase::Writing => epoll_mod(epfd, fd, EPOLLOUT),
                    }
                }
            }
        }
        unsafe {
            close(epfd);
        }
    });

    // Launch real concurrent TCP/HTTP clients
    let t0 = Instant::now();
    let per_worker = total_requests / concurrency;
    let rem = total_requests % concurrency;
    let mut workers = Vec::with_capacity(concurrency);
    for w in 0..concurrency {
        let count = per_worker + if w < rem { 1 } else { 0 };
        workers.push(thread::spawn(move || -> (usize, Vec<u64>) {
            let mut ok = 0usize;
            let mut lats = Vec::with_capacity(count);
            let req = b"GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
            let mut buf = [0u8; 256];
            for _ in 0..count {
                let r0 = Instant::now();
                if let Ok(mut s) = TcpStream::connect(addr) {
                    let _ = s.set_nodelay(true);
                    if s.write_all(req).is_ok() {
                        let mut total = 0usize;
                        while total < buf.len() {
                            match s.read(&mut buf[total..]) {
                                Ok(0) => break,
                                Ok(n) => total += n,
                                Err(_) => break,
                            }
                        }
                        if buf[..total].ends_with(b"enchant-reactor") {
                            ok += 1;
                        }
                    }
                }
                lats.push(r0.elapsed().as_nanos() as u64);
            }
            (ok, lats)
        }));
    }

    let mut verified_ok = 0usize;
    let mut all_lats = Vec::with_capacity(total_requests);
    for w in workers {
        if let Ok((ok, lats)) = w.join() {
            verified_ok += ok;
            all_lats.extend(lats);
        }
    }
    let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
    stop.store(true, Ordering::Relaxed);
    let _ = server_handle.join();

    all_lats.sort_unstable();
    let p50_us = all_lats
        .get(all_lats.len() / 2)
        .copied()
        .unwrap_or(0) as f64
        / 1000.0;
    let p99_us = all_lats
        .get((all_lats.len() * 99) / 100)
        .copied()
        .unwrap_or(0) as f64
        / 1000.0;

    Ok(EpollHttpBenchResult {
        requests_served: served.load(Ordering::Relaxed),
        concurrency,
        verified_ok,
        elapsed_ms,
        reqs_per_sec: (verified_ok as f64) / (elapsed_ms / 1000.0).max(1e-6),
        p50_us,
        p99_us,
        actor_struct_bytes: std::mem::size_of::<ConnActor>(),
    })
}
