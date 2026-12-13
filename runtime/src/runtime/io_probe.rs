//! Linux `io_uring` Capability Probe & Unified `CoreReactor` Backend Trait.

#[cfg(target_os = "linux")]
const SYS_IO_URING_SETUP: i64 = 425;

#[cfg(target_os = "linux")]
#[repr(C)]
struct IoUringParams {
    sq_entries: u32,
    cq_entries: u32,
    flags: u32,
    sq_thread_cpu: u32,
    sq_thread_idle: u32,
    features: u32,
    wq_fd: u32,
    resv: [u32; 3],
    sq_off: [u32; 10],
    cq_off: [u32; 10],
}

#[cfg(target_os = "linux")]
extern "C" {
    fn syscall(num: i64, ...) -> i64;
    fn close(fd: i32) -> i32;
}

/// Probe whether the running Linux kernel & seccomp policy permit `io_uring_setup`.
/// Returns `(supported, features_bitmask)`.
pub fn probe_io_uring() -> (bool, u32) {
    #[cfg(target_os = "linux")]
    {
        let mut params: IoUringParams = unsafe { std::mem::zeroed() };
        let fd = unsafe { syscall(SYS_IO_URING_SETUP, 32u32, &mut params as *mut IoUringParams) };
        if fd >= 0 {
            unsafe { close(fd as i32) };
            return (true, params.features);
        }
    }
    (false, 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn io_uring_probe_returns_cleanly() {
        let (_ok, _feats) = probe_io_uring();
    }
}
