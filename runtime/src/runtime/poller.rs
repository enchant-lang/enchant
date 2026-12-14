//! Cross-platform zero-dependency I/O event poller (`epoll` on Linux/Android, `kqueue` on macOS/iOS/BSD).
//!
//! Native rationale: OS-level readiness multiplexing (`epoll` / `kqueue`) is a kernel
//! boundary that cannot be expressed in pure Enchant without external crates.

use std::os::raw::c_int;

pub const READABLE: u32 = 0x001;
pub const WRITABLE: u32 = 0x004;
pub const ERROR: u32 = 0x008;
pub const HANGUP: u32 = 0x010;

#[derive(Clone, Copy, Debug, Default)]
pub struct PollEvent {
    pub fd: i32,
    pub events: u32,
}

// ── Linux / Android (`epoll`) ────────────────────────────────────────────────

#[cfg(any(target_os = "linux", target_os = "android"))]
mod sys {
    use super::*;

    const EPOLL_CLOEXEC: c_int = 0x80000;
    const EPOLL_CTL_ADD: c_int = 1;
    const EPOLL_CTL_DEL: c_int = 2;
    const EPOLL_CTL_MOD: c_int = 3;

    // Linux UAPI `EPOLL_PACKED` is only defined on x86_64 (12 bytes); on aarch64 and
    // other architectures `struct epoll_event` uses natural C alignment (16 bytes).
    #[cfg_attr(target_arch = "x86_64", repr(C, packed))]
    #[cfg_attr(not(target_arch = "x86_64"), repr(C))]
    #[derive(Clone, Copy)]
    struct EpollEvent {
        events: u32,
        u64_data: u64,
    }

    extern "C" {
        fn epoll_create1(flags: c_int) -> c_int;
        fn epoll_ctl(epfd: c_int, op: c_int, fd: c_int, event: *mut EpollEvent) -> c_int;
        fn epoll_wait(epfd: c_int, events: *mut EpollEvent, maxevents: c_int, timeout: c_int) -> c_int;
        fn close(fd: c_int) -> c_int;
    }

    pub struct Poller {
        fd: c_int,
    }

    impl Poller {
        pub fn new() -> Result<Self, String> {
            let fd = unsafe { epoll_create1(EPOLL_CLOEXEC) };
            if fd < 0 {
                return Err(format!("epoll_create1 failed: {}", std::io::Error::last_os_error()));
            }
            Ok(Self { fd })
        }

        pub fn backend_name() -> &'static str {
            "epoll"
        }

        pub fn add(&self, fd: i32, mask: u32) -> Result<(), String> {
            let mut ev = EpollEvent { events: mask, u64_data: fd as u64 };
            let rc = unsafe { epoll_ctl(self.fd, EPOLL_CTL_ADD, fd, &mut ev) };
            if rc < 0 {
                return Err(format!("epoll_ctl ADD fd={} failed", fd));
            }
            Ok(())
        }

        pub fn modify(&self, fd: i32, mask: u32) {
            let mut ev = EpollEvent { events: mask, u64_data: fd as u64 };
            unsafe {
                epoll_ctl(self.fd, EPOLL_CTL_MOD, fd, &mut ev);
            }
        }

        pub fn delete(&self, fd: i32) {
            unsafe {
                epoll_ctl(self.fd, EPOLL_CTL_DEL, fd, std::ptr::null_mut());
            }
        }

        pub fn wait(&self, out: &mut [PollEvent], timeout_ms: i32) -> i32 {
            let cap = out.len().min(128);
            if cap == 0 {
                return 0;
            }
            let mut raw = [EpollEvent { events: 0, u64_data: 0 }; 128];
            let n = unsafe { epoll_wait(self.fd, raw.as_mut_ptr(), cap as c_int, timeout_ms) };
            if n <= 0 {
                return n;
            }
            let count = (n as usize).min(cap);
            for i in 0..count {
                out[i] = PollEvent {
                    fd: raw[i].u64_data as i32,
                    events: raw[i].events,
                };
            }
            count as i32
        }
    }

    impl Drop for Poller {
        fn drop(&mut self) {
            if self.fd >= 0 {
                unsafe {
                    close(self.fd);
                }
            }
        }
    }
}

// ── macOS / iOS / BSD (`kqueue`) ─────────────────────────────────────────────

#[cfg(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
))]
mod sys {
    use super::*;
    use std::ffi::c_void;

    const F_SETFD: c_int = 2;
    const FD_CLOEXEC: c_int = 1;

    const EVFILT_READ: i16 = -1;
    const EVFILT_WRITE: i16 = -2;
    const EV_ADD: u16 = 0x0001;
    const EV_DELETE: u16 = 0x0002;
    const EV_ENABLE: u16 = 0x0004;
    const EV_ERROR: u16 = 0x4000;
    const EV_EOF: u16 = 0x8000;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct Kevent {
        ident: usize,
        filter: i16,
        flags: u16,
        fflags: u32,
        data: isize,
        udata: *mut c_void,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct Timespec {
        tv_sec: isize,
        tv_nsec: isize,
    }

    extern "C" {
        fn kqueue() -> c_int;
        fn kevent(
            kq: c_int,
            changelist: *const Kevent,
            nchanges: c_int,
            eventlist: *mut Kevent,
            nevents: c_int,
            timeout: *const Timespec,
        ) -> c_int;
        fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
        fn close(fd: c_int) -> c_int;
    }

    fn make_kev(fd: i32, filter: i16, flags: u16) -> Kevent {
        Kevent {
            ident: fd as usize,
            filter,
            flags,
            fflags: 0,
            data: 0,
            udata: std::ptr::null_mut(),
        }
    }

    pub struct Poller {
        fd: c_int,
    }

    impl Poller {
        pub fn new() -> Result<Self, String> {
            let fd = unsafe { kqueue() };
            if fd < 0 {
                return Err(format!("kqueue failed: {}", std::io::Error::last_os_error()));
            }
            unsafe {
                let _ = fcntl(fd, F_SETFD, FD_CLOEXEC);
            }
            Ok(Self { fd })
        }

        pub fn backend_name() -> &'static str {
            "kqueue"
        }

        pub fn add(&self, fd: i32, mask: u32) -> Result<(), String> {
            let mut changes = [make_kev(0, 0, 0); 2];
            let mut n = 0usize;
            if (mask & READABLE) != 0 {
                changes[n] = make_kev(fd, EVFILT_READ, EV_ADD | EV_ENABLE);
                n += 1;
            }
            if (mask & WRITABLE) != 0 {
                changes[n] = make_kev(fd, EVFILT_WRITE, EV_ADD | EV_ENABLE);
                n += 1;
            }
            if n == 0 {
                return Ok(());
            }
            let rc = unsafe {
                kevent(
                    self.fd,
                    changes.as_ptr(),
                    n as c_int,
                    std::ptr::null_mut(),
                    0,
                    std::ptr::null(),
                )
            };
            if rc < 0 {
                return Err(format!("kevent ADD fd={} failed: {}", fd, std::io::Error::last_os_error()));
            }
            Ok(())
        }

        pub fn modify(&self, fd: i32, mask: u32) {
            let r_flags = if (mask & READABLE) != 0 { EV_ADD | EV_ENABLE } else { EV_DELETE };
            let w_flags = if (mask & WRITABLE) != 0 { EV_ADD | EV_ENABLE } else { EV_DELETE };
            let r_ev = make_kev(fd, EVFILT_READ, r_flags);
            let w_ev = make_kev(fd, EVFILT_WRITE, w_flags);
            unsafe {
                // Submit individually so deleting an unregistered filter cannot abort the sibling change.
                let _ = kevent(self.fd, &r_ev, 1, std::ptr::null_mut(), 0, std::ptr::null());
                let _ = kevent(self.fd, &w_ev, 1, std::ptr::null_mut(), 0, std::ptr::null());
            }
        }

        pub fn delete(&self, fd: i32) {
            let r_ev = make_kev(fd, EVFILT_READ, EV_DELETE);
            let w_ev = make_kev(fd, EVFILT_WRITE, EV_DELETE);
            unsafe {
                let _ = kevent(self.fd, &r_ev, 1, std::ptr::null_mut(), 0, std::ptr::null());
                let _ = kevent(self.fd, &w_ev, 1, std::ptr::null_mut(), 0, std::ptr::null());
            }
        }

        pub fn wait(&self, out: &mut [PollEvent], timeout_ms: i32) -> i32 {
            let cap = out.len().min(128);
            if cap == 0 {
                return 0;
            }
            let mut raw = [make_kev(0, 0, 0); 128];
            let ts = if timeout_ms >= 0 {
                Some(Timespec {
                    tv_sec: (timeout_ms / 1000) as isize,
                    tv_nsec: ((timeout_ms % 1000) as isize) * 1_000_000,
                })
            } else {
                None
            };
            let ts_ptr = ts.as_ref().map_or(std::ptr::null(), |t| t as *const Timespec);
            let n = unsafe {
                kevent(
                    self.fd,
                    std::ptr::null(),
                    0,
                    raw.as_mut_ptr(),
                    cap as c_int,
                    ts_ptr,
                )
            };
            if n <= 0 {
                return n;
            }
            let count = (n as usize).min(cap);
            for i in 0..count {
                let ev = raw[i];
                let mut mask = 0u32;
                if ev.filter == EVFILT_READ {
                    mask |= READABLE;
                } else if ev.filter == EVFILT_WRITE {
                    mask |= WRITABLE;
                }
                if (ev.flags & EV_EOF) != 0 {
                    mask |= HANGUP;
                }
                if (ev.flags & EV_ERROR) != 0 {
                    mask |= ERROR;
                }
                out[i] = PollEvent {
                    fd: ev.ident as i32,
                    events: mask,
                };
            }
            count as i32
        }
    }

    impl Drop for Poller {
        fn drop(&mut self) {
            if self.fd >= 0 {
                unsafe {
                    close(self.fd);
                }
            }
        }
    }
}

pub use sys::Poller;

#[cfg(test)]
mod tests {
    use super::*;

    extern "C" {
        fn pipe(fds: *mut c_int) -> c_int;
        fn write(fd: c_int, buf: *const core::ffi::c_void, count: usize) -> isize;
        fn close(fd: c_int) -> c_int;
    }

    #[test]
    fn poller_reports_ready_pipe_fd_and_events() {
        let mut fds = [0 as c_int; 2];
        assert_eq!(unsafe { pipe(fds.as_mut_ptr()) }, 0);
        let (rfd, wfd) = (fds[0], fds[1]);

        let poller = Poller::new().expect("Poller::new");
        poller.add(rfd, READABLE).expect("Poller::add");

        let byte: u8 = 0x5a;
        assert_eq!(
            unsafe { write(wfd, (&byte as *const u8).cast(), 1) },
            1
        );

        let mut evs = [PollEvent::default(); 4];
        let n = poller.wait(&mut evs, 200);
        unsafe {
            close(rfd);
            close(wfd);
        }
        assert_eq!(n, 1, "expected 1 ready event");
        assert_eq!(evs[0].fd, rfd, "poller event fd must match registered fd");
        assert_ne!(evs[0].events & READABLE, 0, "expected READABLE flag");
    }
}
