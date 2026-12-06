//! Low-level OS memory inspection (/proc/self/status) and mmap/mprotect/madvise bindings.

use std::ffi::c_void;
use std::fs;
use std::os::unix::io::RawFd;

pub const PROT_READ: i32 = 1;
pub const PROT_WRITE: i32 = 2;
pub const PROT_EXEC: i32 = 4;

pub const MAP_PRIVATE: i32 = 0x02;
pub const MAP_ANONYMOUS: i32 = 0x20;
pub const MAP_FAILED: *mut c_void = !0usize as *mut c_void;

pub const MADV_DONTNEED: i32 = 4;

extern "C" {
    pub fn mmap(
        addr: *mut c_void,
        length: usize,
        prot: i32,
        flags: i32,
        fd: RawFd,
        offset: i64,
    ) -> *mut c_void;
    pub fn munmap(addr: *mut c_void, length: usize) -> i32;
    pub fn mprotect(addr: *mut c_void, length: usize, prot: i32) -> i32;
    pub fn madvise(addr: *mut c_void, length: usize, advice: i32) -> i32;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct MemStats {
    pub vm_rss_kb: u64,
    pub vm_hwm_kb: u64,
    pub rss_anon_kb: u64,
    pub rss_file_kb: u64,
    pub rss_shmem_kb: u64,
}

impl MemStats {
    pub fn read_self() -> Self {
        let mut s = Self::default();
        if let Ok(text) = fs::read_to_string("/proc/self/status") {
            for line in text.lines() {
                let parse_kb = |rest: &str| -> u64 {
                    rest.split_whitespace()
                        .next()
                        .and_then(|n| n.parse::<u64>().ok())
                        .unwrap_or(0)
                };
                if let Some(rest) = line.strip_prefix("VmRSS:") {
                    s.vm_rss_kb = parse_kb(rest);
                } else if let Some(rest) = line.strip_prefix("VmHWM:") {
                    s.vm_hwm_kb = parse_kb(rest);
                } else if let Some(rest) = line.strip_prefix("RssAnon:") {
                    s.rss_anon_kb = parse_kb(rest);
                } else if let Some(rest) = line.strip_prefix("RssFile:") {
                    s.rss_file_kb = parse_kb(rest);
                } else if let Some(rest) = line.strip_prefix("RssShmem:") {
                    s.rss_shmem_kb = parse_kb(rest);
                }
            }
        }
        s
    }

    pub fn hwm_mb(self) -> f64 {
        self.vm_hwm_kb as f64 / 1024.0
    }

    pub fn rss_mb(self) -> f64 {
        self.vm_rss_kb as f64 / 1024.0
    }

    pub fn anon_mb(self) -> f64 {
        self.rss_anon_kb as f64 / 1024.0
    }

    pub fn file_mb(self) -> f64 {
        self.rss_file_kb as f64 / 1024.0
    }
}

/// Allocate anonymous RW pages suitable for JIT code, then flip to RX.
pub struct ExecBuffer {
    ptr: *mut u8,
    len: usize,
}

unsafe impl Send for ExecBuffer {}
unsafe impl Sync for ExecBuffer {}

impl ExecBuffer {
    pub fn from_code(code: &[u8]) -> Result<Self, String> {
        let page = 4096usize;
        let len = (code.len().max(1) + page - 1) & !(page - 1);
        let ptr = unsafe {
            mmap(
                std::ptr::null_mut(),
                len,
                PROT_READ | PROT_WRITE,
                MAP_PRIVATE | MAP_ANONYMOUS,
                -1,
                0,
            )
        };
        if ptr == MAP_FAILED {
            return Err("mmap failed for JIT code buffer".to_string());
        }
        unsafe {
            std::ptr::copy_nonoverlapping(code.as_ptr(), ptr as *mut u8, code.len());
            if mprotect(ptr, len, PROT_READ | PROT_EXEC) != 0 {
                munmap(ptr, len);
                return Err("mprotect(PROT_READ|PROT_EXEC) failed".to_string());
            }
        }
        Ok(Self {
            ptr: ptr as *mut u8,
            len,
        })
    }

    pub fn as_ptr(&self) -> *const u8 {
        self.ptr
    }

    pub fn len(&self) -> usize {
        self.len
    }
}

impl Drop for ExecBuffer {
    fn drop(&mut self) {
        unsafe {
            munmap(self.ptr as *mut c_void, self.len);
        }
    }
}
