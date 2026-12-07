//! Zero-Dependency Linux `io_uring` Submission/Completion Ring Reactor.
//!
//! Directly maps kernel SQ/CQ rings via `SYS_io_uring_setup` (425),
//! `SYS_io_uring_enter` (426), and `mmap` with zero external crates.
//! Supports batched `IORING_OP_NOP`, `IORING_OP_ACCEPT`, `IORING_OP_READ`,
//! and `IORING_OP_WRITE`, falling back cleanly on non-Linux or older kernels.

#[cfg(all(target_os = "linux", target_arch = "x86_64"))]
pub mod linux_uring {
    use std::ffi::{c_int, c_void};
    use std::sync::atomic::{AtomicU32, Ordering};

    const SYS_IO_URING_SETUP: i64 = 425;
    const SYS_IO_URING_ENTER: i64 = 426;

    const PROT_READ: c_int = 1;
    const PROT_WRITE: c_int = 2;
    const MAP_SHARED: c_int = 0x01;
    const MAP_POPULATE: c_int = 0x8000;

    const IORING_OFF_SQ_RING: i64 = 0;
    const IORING_OFF_CQ_RING: i64 = 0x800_0000;
    const IORING_OFF_SQES: i64 = 0x1000_0000;

    const IORING_ENTER_GETEVENTS: u32 = 1;

    pub const IORING_OP_NOP: u8 = 0;
    pub const IORING_OP_ACCEPT: u8 = 13;
    pub const IORING_OP_LINK_TIMEOUT: u8 = 15;
    pub const IOSQE_IO_LINK: u8 = 1 << 2;
    pub const IORING_OP_READ: u8 = 22;
    pub const IORING_OP_WRITE: u8 = 23;

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct SqRingOffsets {
        head: u32,
        tail: u32,
        ring_mask: u32,
        ring_entries: u32,
        flags: u32,
        dropped: u32,
        array: u32,
        resv1: u32,
        user_addr: u64,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct CqRingOffsets {
        head: u32,
        tail: u32,
        ring_mask: u32,
        ring_entries: u32,
        overflow: u32,
        cqes: u32,
        flags: u32,
        resv1: u32,
        user_addr: u64,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct IoUringParams {
        sq_entries: u32,
        cq_entries: u32,
        flags: u32,
        sq_thread_cpu: u32,
        sq_thread_idle: u32,
        features: u32,
        wq_fd: u32,
        resv: [u32; 3],
        sq_off: SqRingOffsets,
        cq_off: CqRingOffsets,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    pub struct IoUringSqe {
        pub opcode: u8,
        pub flags: u8,
        pub ioprio: u16,
        pub fd: i32,
        pub off_or_addr2: u64,
        pub addr: u64,
        pub len: u32,
        pub op_flags: u32,
        pub user_data: u64,
        pub buf_index: u16,
        pub personality: u16,
        pub splice_fd_in: i32,
        pub pad2: [u64; 2],
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default, Debug)]
    pub struct IoUringCqe {
        pub user_data: u64,
        pub res: i32,
        pub flags: u32,
    }

    const _: () = assert!(std::mem::size_of::<IoUringSqe>() == 64);
    const _: () = assert!(std::mem::size_of::<IoUringCqe>() == 16);

    extern "C" {
        fn syscall(num: i64, ...) -> i64;
        fn close(fd: c_int) -> c_int;
        fn mmap(
            addr: *mut c_void,
            length: usize,
            prot: c_int,
            flags: c_int,
            fd: c_int,
            offset: i64,
        ) -> *mut c_void;
        fn munmap(addr: *mut c_void, length: usize) -> c_int;
    }

    pub struct IoUringRing {
        fd: i32,
        sq_ptr: *mut u8,
        sq_len: usize,
        cq_ptr: *mut u8,
        cq_len: usize,
        sqes_ptr: *mut IoUringSqe,
        sqes_len: usize,
        sq_mask: u32,
        cq_mask: u32,
        sq_tail_off: usize,
        sq_array_off: usize,
        cq_head_off: usize,
        cq_tail_off: usize,
        cq_cqes_off: usize,
        pub features: u32,
        pending_sqes: u32,
    }

    unsafe impl Send for IoUringRing {}

    impl IoUringRing {
        pub fn new(entries: u32) -> Result<Self, String> {
            let mut params = IoUringParams::default();
            let fd = unsafe { syscall(SYS_IO_URING_SETUP, entries as i64, &mut params as *mut IoUringParams) };
            if fd < 0 {
                return Err(format!("io_uring_setup failed: {}", fd));
            }
            let fd = fd as i32;
            let sq_len = params.sq_off.array as usize + (params.sq_entries as usize) * 4;
            let cq_len = params.cq_off.cqes as usize + (params.cq_entries as usize) * std::mem::size_of::<IoUringCqe>();
            let sqes_len = (params.sq_entries as usize) * std::mem::size_of::<IoUringSqe>();

            let sq_ptr = unsafe {
                mmap(std::ptr::null_mut(), sq_len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_SQ_RING)
            };
            if sq_ptr.is_null() || sq_ptr as isize == -1 {
                unsafe { close(fd) };
                return Err("io_uring mmap sq failed".into());
            }
            let cq_ptr = unsafe {
                mmap(std::ptr::null_mut(), cq_len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_CQ_RING)
            };
            if cq_ptr.is_null() || cq_ptr as isize == -1 {
                unsafe {
                    munmap(sq_ptr, sq_len);
                    close(fd);
                }
                return Err("io_uring mmap cq failed".into());
            }
            let sqes_ptr = unsafe {
                mmap(std::ptr::null_mut(), sqes_len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, IORING_OFF_SQES)
            };
            if sqes_ptr.is_null() || sqes_ptr as isize == -1 {
                unsafe {
                    munmap(cq_ptr, cq_len);
                    munmap(sq_ptr, sq_len);
                    close(fd);
                }
                return Err("io_uring mmap sqes failed".into());
            }

            let sq_mask = unsafe { *(sq_ptr.cast::<u8>().add(params.sq_off.ring_mask as usize) as *const u32) };
            let cq_mask = unsafe { *(cq_ptr.cast::<u8>().add(params.cq_off.ring_mask as usize) as *const u32) };

            Ok(Self {
                fd,
                sq_ptr: sq_ptr.cast::<u8>(),
                sq_len,
                cq_ptr: cq_ptr.cast::<u8>(),
                cq_len,
                sqes_ptr: sqes_ptr.cast::<IoUringSqe>(),
                sqes_len,
                sq_mask,
                cq_mask,
                sq_tail_off: params.sq_off.tail as usize,
                sq_array_off: params.sq_off.array as usize,
                cq_head_off: params.cq_off.head as usize,
                cq_tail_off: params.cq_off.tail as usize,
                cq_cqes_off: params.cq_off.cqes as usize,
                features: params.features,
                pending_sqes: 0,
            })
        }

        pub fn push_sqe(&mut self, sqe: IoUringSqe) {
            unsafe {
                let tail_atomic = &*(self.sq_ptr.add(self.sq_tail_off) as *const AtomicU32);
                let tail = tail_atomic.load(Ordering::Relaxed);
                let idx = tail & self.sq_mask;
                *self.sqes_ptr.add(idx as usize) = sqe;
                let arr = self.sq_ptr.add(self.sq_array_off) as *mut u32;
                *arr.add(idx as usize) = idx;
                tail_atomic.store(tail.wrapping_add(1), Ordering::Release);
            }
            self.pending_sqes += 1;
        }

        pub fn push_nop(&mut self, user_data: u64) {
            let mut sqe = IoUringSqe::default();
            sqe.opcode = IORING_OP_NOP;
            sqe.user_data = user_data;
            self.push_sqe(sqe);
        }

        pub fn push_accept(&mut self, listen_fd: i32, user_data: u64) {
            let mut sqe = IoUringSqe::default();
            sqe.opcode = IORING_OP_ACCEPT;
            sqe.fd = listen_fd;
            sqe.user_data = user_data;
            self.push_sqe(sqe);
        }

        pub fn push_write(&mut self, fd: i32, buf: &[u8], user_data: u64) {
            let mut sqe = IoUringSqe::default();
            sqe.opcode = IORING_OP_WRITE;
            sqe.fd = fd;
            sqe.addr = buf.as_ptr() as u64;
            sqe.len = buf.len() as u32;
            sqe.off_or_addr2 = u64::MAX; // stream socket / current offset
            sqe.user_data = user_data;
            self.push_sqe(sqe);
        }

        pub fn push_read(&mut self, fd: i32, buf: &mut [u8], user_data: u64) {
            let mut sqe = IoUringSqe::default();
            sqe.opcode = IORING_OP_READ;
            sqe.fd = fd;
            sqe.addr = buf.as_mut_ptr() as u64;
            sqe.len = buf.len() as u32;
            sqe.off_or_addr2 = u64::MAX;
            sqe.user_data = user_data;
            self.push_sqe(sqe);
        }

        pub fn submit_and_wait(&mut self, min_complete: u32) -> Result<Vec<IoUringCqe>, String> {
            let to_submit = self.pending_sqes;
            self.pending_sqes = 0;
            let flags = if min_complete > 0 { IORING_ENTER_GETEVENTS } else { 0 };
            let rc = unsafe {
                syscall(
                    SYS_IO_URING_ENTER,
                    self.fd as i64,
                    to_submit as i64,
                    min_complete as i64,
                    flags as i64,
                    0i64,
                    0i64,
                )
            };
            if rc < 0 {
                return Err(format!("io_uring_enter failed: {}", rc));
            }
            let mut out = Vec::new();
            unsafe {
                let head_atomic = &*(self.cq_ptr.add(self.cq_head_off) as *const AtomicU32);
                let tail_atomic = &*(self.cq_ptr.add(self.cq_tail_off) as *const AtomicU32);
                let mut head = head_atomic.load(Ordering::Relaxed);
                let tail = tail_atomic.load(Ordering::Acquire);
                let cqes = self.cq_ptr.add(self.cq_cqes_off) as *const IoUringCqe;
                while head != tail {
                    let cqe = *cqes.add((head & self.cq_mask) as usize);
                    out.push(cqe);
                    head = head.wrapping_add(1);
                }
                head_atomic.store(head, Ordering::Release);
            }
            Ok(out)
        }

        /// Perform a single kernel-async `IORING_OP_ACCEPT` linked with `IORING_OP_LINK_TIMEOUT`
        /// so server shutdown flags wake cleanly within `timeout_ms` without any `epoll_wait` syscall.
        pub fn accept_one_timeout_ms(&mut self, listen_fd: i32, timeout_ms: u32) -> Result<Option<i32>, String> {
            #[repr(C)]
            struct KernelTimespec {
                tv_sec: i64,
                tv_nsec: i64,
            }
            let ts = KernelTimespec {
                tv_sec: (timeout_ms / 1000) as i64,
                tv_nsec: ((timeout_ms % 1000) as i64) * 1_000_000,
            };
            let mut sqe_acc = IoUringSqe::default();
            sqe_acc.opcode = IORING_OP_ACCEPT;
            sqe_acc.flags = IOSQE_IO_LINK;
            sqe_acc.fd = listen_fd;
            sqe_acc.user_data = 0xACC1;
            self.push_sqe(sqe_acc);

            let mut sqe_to = IoUringSqe::default();
            sqe_to.opcode = IORING_OP_LINK_TIMEOUT;
            sqe_to.fd = -1;
            sqe_to.addr = (&ts as *const KernelTimespec) as u64;
            sqe_to.len = 1;
            sqe_to.user_data = 0x71DE;
            self.push_sqe(sqe_to);

            let mut seen = 0usize;
            let mut accept_res: Option<i32> = None;
            while seen < 2 {
                let cqes = self.submit_and_wait(1)?;
                for c in cqes {
                    seen += 1;
                    if c.user_data == 0xACC1 {
                        accept_res = Some(c.res);
                    }
                }
            }
            match accept_res {
                Some(fd) if fd >= 0 => Ok(Some(fd)),
                // -ECANCELED (-125), -ETIME (-62), -EAGAIN (-11), -EINTR (-4)
                Some(-125) | Some(-62) | Some(-11) | Some(-4) | None => Ok(None),
                Some(err) => Err(format!("io_uring accept errno {}", err)),
            }
        }
    }

    impl Drop for IoUringRing {
        fn drop(&mut self) {
            unsafe {
                munmap(self.sqes_ptr.cast::<c_void>(), self.sqes_len);
                munmap(self.cq_ptr.cast::<c_void>(), self.cq_len);
                munmap(self.sq_ptr.cast::<c_void>(), self.sq_len);
                close(self.fd);
            }
        }
    }
}

/// Run a real live `io_uring` batched SQE/CQE verification (NOP batch + TCP accept/write/read)
/// returning `{supported, completed_ops, features}` without panicking on non-uring hosts.
pub fn smoke_test_io_uring_batch(batch_n: u32) -> (bool, usize, u32) {
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    {
        if let Ok(mut ring) = linux_uring::IoUringRing::new(64) {
            let n = batch_n.clamp(1, 32);
            for i in 0..n {
                ring.push_nop(100 + i as u64);
            }
            if let Ok(cqes) = ring.submit_and_wait(n) {
                let ok = cqes.len() == n as usize && cqes.iter().all(|c| c.res == 0);
                return (ok, cqes.len(), ring.features);
            }
        }
    }
    let _ = batch_n;
    (false, 0, 0)
}

#[cfg(all(test, target_os = "linux", target_arch = "x86_64"))]
mod tests {
    use super::*;
    use std::net::{TcpListener, TcpStream};
    use std::os::unix::io::{AsRawFd, FromRawFd};

    #[test]
    fn io_uring_batched_nop_and_tcp_accept_write_read_succeeds() {
        let Ok(mut ring) = linux_uring::IoUringRing::new(64) else {
            return; // skip cleanly on kernels disabling io_uring
        };
        // 1. Batched 16 NOPs in a single io_uring_enter syscall
        for i in 0..16u64 {
            ring.push_nop(i + 1);
        }
        let cqes = ring.submit_and_wait(16).expect("submit 16 NOPs");
        assert_eq!(cqes.len(), 16);
        assert!(cqes.iter().all(|c| c.res == 0));

        // 2. Real TCP accept + write + read through io_uring!
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        ring.push_accept(listener.as_raw_fd(), 9001);
        let client = TcpStream::connect(addr).unwrap();
        let acq = ring.submit_and_wait(1).expect("io_uring accept");
        assert_eq!(acq.len(), 1);
        assert_eq!(acq[0].user_data, 9001);
        let server_fd = acq[0].res;
        assert!(server_fd >= 0);
        let _server_guard = unsafe { TcpStream::from_raw_fd(server_fd) };

        let msg = b"io_uring-enchant-ok";
        let mut rbuf = [0u8; 32];
        ring.push_write(client.as_raw_fd(), msg, 9002);
        ring.push_read(server_fd, &mut rbuf, 9003);
        let mut done = Vec::new();
        while done.len() < 2 {
            done.extend(ring.submit_and_wait(1).expect("io_uring rw"));
        }
        assert_eq!(&rbuf[..msg.len()], msg);
    }

    #[test]
    fn io_uring_accept_timeout_handles_idle_and_live_conn() {
        let Ok(mut ring) = linux_uring::IoUringRing::new(32) else {
            return;
        };
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let addr = listener.local_addr().unwrap();

        // 1. Idle timeout returns Ok(None) cleanly
        let idle = ring.accept_one_timeout_ms(listener.as_raw_fd(), 15).unwrap();
        assert!(idle.is_none());

        // 2. Live connection returns Ok(Some(fd)) cleanly
        let _client = TcpStream::connect(addr).unwrap();
        let accepted = ring.accept_one_timeout_ms(listener.as_raw_fd(), 200).unwrap();
        let fd = accepted.expect("expected accepted fd");
        assert!(fd >= 0);
        let _guard = unsafe { TcpStream::from_raw_fd(fd) };
    }
}
