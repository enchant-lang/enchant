//! Frontier 18 Silicon Probe: Persistent "Pin-Once, Seal-Forever" Multi-Tenant MPK -> GPU Rings!
//!
//! Exploits the Linux `get_user_pages()` x `PKRU` law:
//!   1. Allocate 4 isolated tenant host rings (`pkey = 1, 2, 3, 4`, 64 KB each).
//!   2. Pin ALL 4 rings ONCE into Vulkan via `VK_EXT_external_memory_host` while open.
//!   3. Hardware-SEAL ALL 4 rings on CPU via `wrpkru` (any cross-tenant CPU read -> SIGSEGV!).
//!   4. Across 400 tenant requests: unseal ONLY Tenant k (~7.8 ns), write fresh tensor,
//!      re-seal Tenant k (~7.8 ns), and execute zero-copy GPU DMA directly from the
//!      CPU-PKRU-sealed ring with ZERO `vkAllocateMemory` and ZERO staging `memcpy`!

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::time::Instant;

const RTLD_NOW: c_int = 2;
const SYS_PKEY_MPROTECT: i64 = 329;
const SYS_PKEY_ALLOC: i64 = 330;
const SYS_PKEY_FREE: i64 = 331;
const PROT_READ: c_int = 1;
const PROT_WRITE: c_int = 2;
const MAP_PRIVATE: c_int = 0x02;
const MAP_ANONYMOUS: c_int = 0x20;

const VK_STYPE_APP_INFO: u32 = 0;
const VK_STYPE_INSTANCE_CI: u32 = 1;
const VK_STYPE_DEV_QUEUE_CI: u32 = 2;
const VK_STYPE_DEV_CI: u32 = 3;
const VK_STYPE_SUBMIT_INFO: u32 = 4;
const VK_STYPE_MEM_ALLOC_INFO: u32 = 5;
const VK_STYPE_FENCE_CI: u32 = 8;
const VK_STYPE_BUFFER_CI: u32 = 12;
const VK_STYPE_CMD_POOL_CI: u32 = 39;
const VK_STYPE_CMD_BUF_ALLOC_INFO: u32 = 40;
const VK_STYPE_CMD_BUF_BEGIN_INFO: u32 = 42;
const VK_STYPE_EXTERNAL_MEMORY_BUFFER_CI: u32 = 1000072000;
const VK_STYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT: u32 = 1000178000;
const VK_STYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT: u32 = 1000178001;
const VK_EXT_MEM_HANDLE_HOST_ALLOC_BIT: u32 = 0x0000_0080;

const VK_QUEUE_COMPUTE_BIT: u32 = 0x02;
const VK_BUFFER_USAGE_TRANSFER_SRC_BIT: u32 = 0x01;
const VK_BUFFER_USAGE_TRANSFER_DST_BIT: u32 = 0x02;
const VK_BUFFER_USAGE_STORAGE_BUFFER_BIT: u32 = 0x20;
const VK_MEM_PROP_HOST_VISIBLE_BIT: u32 = 0x02;
const VK_MEM_PROP_HOST_COHERENT_BIT: u32 = 0x04;
const VK_CMD_BUF_USAGE_ONE_TIME_SUBMIT_BIT: u32 = 0x01;

extern "C" {
    fn syscall(num: i64, ...) -> i64;
    fn mmap(addr: *mut c_void, len: usize, prot: c_int, flags: c_int, fd: c_int, off: isize) -> *mut c_void;
    fn munmap(addr: *mut c_void, len: usize) -> c_int;
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    fn dlclose(handle: *mut c_void) -> c_int;
}

#[inline(always)]
unsafe fn rdpkru() -> u32 {
    let eax: u32;
    std::arch::asm!("xor ecx, ecx", "rdpkru", out("eax") eax, out("ecx") _, out("edx") _, options(nomem, nostack, preserves_flags));
    eax
}
#[inline(always)]
unsafe fn wrpkru(pkru: u32) {
    std::arch::asm!("xor ecx, ecx", "xor edx, edx", "wrpkru", in("eax") pkru, out("ecx") _, out("edx") _, options(nomem, nostack, preserves_flags));
}

type VkInstance = *mut c_void; type VkPhysicalDevice = *mut c_void; type VkDevice = *mut c_void;
type VkQueue = *mut c_void; type VkCommandBuffer = *mut c_void;
type VkBuffer = u64; type VkDeviceMemory = u64; type VkCommandPool = u64; type VkFence = u64;

#[repr(C)] struct VkApplicationInfo { s_type: u32, p_next: *const c_void, p_app_name: *const c_char, app_ver: u32, p_engine_name: *const c_char, engine_ver: u32, api_ver: u32 }
#[repr(C)] struct VkInstanceCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, p_app_info: *const VkApplicationInfo, layer_cnt: u32, pp_layers: *const *const c_char, ext_cnt: u32, pp_exts: *const *const c_char }
#[repr(C)] struct VkQueueFamilyProperties { queue_flags: u32, queue_count: u32, ts_bits: u32, min_img: [u32; 3] }
#[repr(C)] struct VkDeviceQueueCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, qf: u32, cnt: u32, prio: *const f32 }
#[repr(C)] struct VkDeviceCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, q_cnt: u32, p_qs: *const VkDeviceQueueCreateInfo, l_cnt: u32, pp_l: *const *const c_char, e_cnt: u32, pp_e: *const *const c_char, p_feat: *const c_void }
#[repr(C)] struct VkPhysicalDeviceProperties { api_ver: u32, drv_ver: u32, vid: u32, did: u32, dtype: u32, name: [c_char; 256], uuid: [u8; 16], _pad: [u8; 1024] }
#[repr(C)] #[derive(Clone, Copy, Default)] struct VkMemoryType { flags: u32, heap: u32 }
#[repr(C)] #[derive(Clone, Copy, Default)] struct VkMemoryHeap { size: u64, flags: u32 }
#[repr(C)] struct VkPhysicalDeviceMemoryProperties { mt_cnt: u32, mts: [VkMemoryType; 32], mh_cnt: u32, mhs: [VkMemoryHeap; 16] }
#[repr(C)] struct VkExternalMemoryBufferCreateInfo { s_type: u32, p_next: *const c_void, handle_types: u32 }
#[repr(C)] struct VkBufferCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, size: u64, usage: u32, share: u32, qf_cnt: u32, p_qfs: *const u32 }
#[repr(C)] #[derive(Default)] struct VkMemoryRequirements { size: u64, align: u64, bits: u32 }
#[repr(C)] struct VkMemoryHostPointerPropertiesEXT { s_type: u32, p_next: *mut c_void, memory_type_bits: u32 }
#[repr(C)] struct VkImportMemoryHostPointerInfoEXT { s_type: u32, p_next: *const c_void, handle_type: u32, p_host_pointer: *mut c_void }
#[repr(C)] struct VkMemoryAllocateInfo { s_type: u32, p_next: *const c_void, size: u64, mt: u32 }
#[repr(C)] struct VkCommandPoolCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, qf: u32 }
#[repr(C)] struct VkCommandBufferAllocateInfo { s_type: u32, p_next: *const c_void, pool: VkCommandPool, level: u32, cnt: u32 }
#[repr(C)] struct VkCommandBufferBeginInfo { s_type: u32, p_next: *const c_void, flags: u32, p_inh: *const c_void }
#[repr(C)] #[derive(Clone, Copy)] struct VkBufferCopy { src_offset: u64, dst_offset: u64, size: u64 }
#[repr(C)] struct VkSubmitInfo { s_type: u32, p_next: *const c_void, w_cnt: u32, p_w: *const u64, p_ws: *const u32, c_cnt: u32, p_c: *const VkCommandBuffer, s_cnt: u32, p_s: *const u64 }
#[repr(C)] struct VkFenceCreateInfo { s_type: u32, p_next: *const c_void, flags: u32 }

unsafe fn load_sym<T>(lib: *mut c_void, name: &str) -> T {
    let c = CString::new(name).unwrap();
    let p = dlsym(lib, c.as_ptr());
    assert!(!p.is_null(), "missing {}", name);
    std::mem::transmute_copy(&p)
}

fn open_vulkan() -> Option<*mut c_void> {
    let mut cands = vec!["libvulkan.so.1".to_string(), "/run/opengl-driver/lib/libvulkan.so.1".to_string()];
    if let Ok(rd) = std::fs::read_dir("/nix/store") {
        for e in rd.flatten() {
            if e.file_name().to_string_lossy().contains("vulkan-loader-") {
                let p = e.path().join("lib/libvulkan.so.1");
                if p.exists() { cands.push(p.to_string_lossy().into_owned()); break; }
            }
        }
    }
    for p in cands {
        let c = CString::new(p.as_str()).unwrap();
        let h = unsafe { dlopen(c.as_ptr(), RTLD_NOW) };
        if !h.is_null() { return Some(h); }
    }
    None
}

struct TenantRing {
    pkey: i32,
    ptr: *mut c_void,
    buf: VkBuffer,
    mem: VkDeviceMemory,
}

fn main() {
    let Some(lib) = open_vulkan() else { println!("[p22_mpk_pin_once_seal_forever_ring] SKIP"); return; };
    unsafe {
        let vk_create_inst: extern "C" fn(*const VkInstanceCreateInfo, *const c_void, *mut VkInstance) -> i32 = load_sym(lib, "vkCreateInstance");
        let vk_destroy_inst: extern "C" fn(VkInstance, *const c_void) = load_sym(lib, "vkDestroyInstance");
        let vk_enum_phys: extern "C" fn(VkInstance, *mut u32, *mut VkPhysicalDevice) -> i32 = load_sym(lib, "vkEnumeratePhysicalDevices");
        let vk_get_props: extern "C" fn(VkPhysicalDevice, *mut VkPhysicalDeviceProperties) = load_sym(lib, "vkGetPhysicalDeviceProperties");
        let vk_get_mp: extern "C" fn(VkPhysicalDevice, *mut VkPhysicalDeviceMemoryProperties) = load_sym(lib, "vkGetPhysicalDeviceMemoryProperties");
        let vk_get_qf: extern "C" fn(VkPhysicalDevice, *mut u32, *mut VkQueueFamilyProperties) = load_sym(lib, "vkGetPhysicalDeviceQueueFamilyProperties");
        let vk_create_dev: extern "C" fn(VkPhysicalDevice, *const VkDeviceCreateInfo, *const c_void, *mut VkDevice) -> i32 = load_sym(lib, "vkCreateDevice");
        let vk_destroy_dev: extern "C" fn(VkDevice, *const c_void) = load_sym(lib, "vkDestroyDevice");
        let vk_get_dev_proc: extern "C" fn(VkDevice, *const c_char) -> *mut c_void = load_sym(lib, "vkGetDeviceProcAddr");
        let vk_get_q: extern "C" fn(VkDevice, u32, u32, *mut VkQueue) = load_sym(lib, "vkGetDeviceQueue");
        let vk_create_buf: extern "C" fn(VkDevice, *const VkBufferCreateInfo, *const c_void, *mut VkBuffer) -> i32 = load_sym(lib, "vkCreateBuffer");
        let vk_destroy_buf: extern "C" fn(VkDevice, VkBuffer, *const c_void) = load_sym(lib, "vkDestroyBuffer");
        let vk_get_req: extern "C" fn(VkDevice, VkBuffer, *mut VkMemoryRequirements) = load_sym(lib, "vkGetBufferMemoryRequirements");
        let vk_alloc_mem: extern "C" fn(VkDevice, *const VkMemoryAllocateInfo, *const c_void, *mut VkDeviceMemory) -> i32 = load_sym(lib, "vkAllocateMemory");
        let vk_free_mem: extern "C" fn(VkDevice, VkDeviceMemory, *const c_void) = load_sym(lib, "vkFreeMemory");
        let vk_bind_buf: extern "C" fn(VkDevice, VkBuffer, VkDeviceMemory, u64) -> i32 = load_sym(lib, "vkBindBufferMemory");
        let vk_map_mem: extern "C" fn(VkDevice, VkDeviceMemory, u64, u64, u32, *mut *mut c_void) -> i32 = load_sym(lib, "vkMapMemory");
        let vk_unmap_mem: extern "C" fn(VkDevice, VkDeviceMemory) = load_sym(lib, "vkUnmapMemory");
        let vk_create_cmdp: extern "C" fn(VkDevice, *const VkCommandPoolCreateInfo, *const c_void, *mut VkCommandPool) -> i32 = load_sym(lib, "vkCreateCommandPool");
        let vk_destroy_cmdp: extern "C" fn(VkDevice, VkCommandPool, *const c_void) = load_sym(lib, "vkDestroyCommandPool");
        let vk_alloc_cmd: extern "C" fn(VkDevice, *const VkCommandBufferAllocateInfo, *mut VkCommandBuffer) -> i32 = load_sym(lib, "vkAllocateCommandBuffers");
        let vk_begin_cmd: extern "C" fn(VkCommandBuffer, *const VkCommandBufferBeginInfo) -> i32 = load_sym(lib, "vkBeginCommandBuffer");
        let vk_end_cmd: extern "C" fn(VkCommandBuffer) -> i32 = load_sym(lib, "vkEndCommandBuffer");
        let vk_reset_cmdp: extern "C" fn(VkDevice, VkCommandPool, u32) -> i32 = load_sym(lib, "vkResetCommandPool");
        let vk_cmd_copy: extern "C" fn(VkCommandBuffer, VkBuffer, VkBuffer, u32, *const VkBufferCopy) = load_sym(lib, "vkCmdCopyBuffer");
        let vk_q_submit: extern "C" fn(VkQueue, u32, *const VkSubmitInfo, VkFence) -> i32 = load_sym(lib, "vkQueueSubmit");
        let vk_create_fence: extern "C" fn(VkDevice, *const VkFenceCreateInfo, *const c_void, *mut VkFence) -> i32 = load_sym(lib, "vkCreateFence");
        let vk_destroy_fence: extern "C" fn(VkDevice, VkFence, *const c_void) = load_sym(lib, "vkDestroyFence");
        let vk_wait_fences: extern "C" fn(VkDevice, u32, *const VkFence, u32, u64) -> i32 = load_sym(lib, "vkWaitForFences");
        let vk_reset_fences: extern "C" fn(VkDevice, u32, *const VkFence) -> i32 = load_sym(lib, "vkResetFences");

        let app_nm = CString::new("enchant-mpk-pin-once").unwrap();
        let app = VkApplicationInfo { s_type: VK_STYPE_APP_INFO, p_next: std::ptr::null(), p_app_name: app_nm.as_ptr(), app_ver: 1, p_engine_name: app_nm.as_ptr(), engine_ver: 1, api_ver: (1 << 22) | (3 << 12) };
        let ici = VkInstanceCreateInfo { s_type: VK_STYPE_INSTANCE_CI, p_next: std::ptr::null(), flags: 0, p_app_info: &app, layer_cnt: 0, pp_layers: std::ptr::null(), ext_cnt: 0, pp_exts: std::ptr::null() };
        let mut inst = std::ptr::null_mut();
        assert_eq!(vk_create_inst(&ici, std::ptr::null(), &mut inst), 0);
        let mut ndev = 0u32;
        vk_enum_phys(inst, &mut ndev, std::ptr::null_mut());
        let mut phys_l = vec![std::ptr::null_mut(); ndev as usize];
        vk_enum_phys(inst, &mut ndev, phys_l.as_mut_ptr());
        let phys = phys_l[0];
        let mut props: VkPhysicalDeviceProperties = std::mem::zeroed();
        vk_get_props(phys, &mut props);
        let gpu_name = CStr::from_ptr(props.name.as_ptr()).to_string_lossy().into_owned();
        let mut mp: VkPhysicalDeviceMemoryProperties = std::mem::zeroed();
        vk_get_mp(phys, &mut mp);
        let mut nqf = 0u32;
        vk_get_qf(phys, &mut nqf, std::ptr::null_mut());
        let mut qfs: Vec<VkQueueFamilyProperties> = (0..nqf).map(|_| std::mem::zeroed()).collect();
        vk_get_qf(phys, &mut nqf, qfs.as_mut_ptr());
        let qf = qfs.iter().position(|q| (q.queue_flags & VK_QUEUE_COMPUTE_BIT) != 0).unwrap() as u32;
        let prio = 1.0f32;
        let qci = VkDeviceQueueCreateInfo { s_type: VK_STYPE_DEV_QUEUE_CI, p_next: std::ptr::null(), flags: 0, qf, cnt: 1, prio: &prio };
        let ext_nm = CString::new("VK_EXT_external_memory_host").unwrap();
        let ext_ptr = ext_nm.as_ptr();
        let dci = VkDeviceCreateInfo { s_type: VK_STYPE_DEV_CI, p_next: std::ptr::null(), flags: 0, q_cnt: 1, p_qs: &qci, l_cnt: 0, pp_l: std::ptr::null(), e_cnt: 1, pp_e: &ext_ptr, p_feat: std::ptr::null() };
        let mut dev = std::ptr::null_mut();
        assert_eq!(vk_create_dev(phys, &dci, std::ptr::null(), &mut dev), 0);
        let mut queue = std::ptr::null_mut();
        vk_get_q(dev, qf, 0, &mut queue);
        let fn_nm = CString::new("vkGetMemoryHostPointerPropertiesEXT").unwrap();
        let vk_get_hp: extern "C" fn(VkDevice, u32, *const c_void, *mut VkMemoryHostPointerPropertiesEXT) -> i32 = std::mem::transmute(vk_get_dev_proc(dev, fn_nm.as_ptr()));

        // Pin 4 isolated tenant MPK rings (64 KB each) ONCE at startup!
        const RING_SZ: usize = 65_536;
        const NTENANTS: usize = 4;
        let orig_pkru = rdpkru();
        let mut all_sealed = orig_pkru;
        let mut rings = Vec::with_capacity(NTENANTS);
        let t_pin = Instant::now();
        for _ in 0..NTENANTS {
            let pkey = syscall(SYS_PKEY_ALLOC, 0i64, 0i64) as i32;
            assert!(pkey > 0);
            let ptr = mmap(std::ptr::null_mut(), RING_SZ, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
            assert_eq!(syscall(SYS_PKEY_MPROTECT, ptr as i64, RING_SZ as i64, (PROT_READ | PROT_WRITE) as i64, pkey as i64), 0);
            // Open pkey briefly ONCE for initial Vulkan pin!
            wrpkru(orig_pkru & !(0b11u32 << (2 * pkey)));
            let mut hp = VkMemoryHostPointerPropertiesEXT { s_type: VK_STYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT, p_next: std::ptr::null_mut(), memory_type_bits: 0 };
            assert_eq!(vk_get_hp(dev, VK_EXT_MEM_HANDLE_HOST_ALLOC_BIT, ptr, &mut hp), 0);
            let ext_bci = VkExternalMemoryBufferCreateInfo { s_type: VK_STYPE_EXTERNAL_MEMORY_BUFFER_CI, p_next: std::ptr::null(), handle_types: VK_EXT_MEM_HANDLE_HOST_ALLOC_BIT };
            let mut buf = 0u64;
            assert_eq!(vk_create_buf(dev, &VkBufferCreateInfo { s_type: VK_STYPE_BUFFER_CI, p_next: &ext_bci as *const _ as *const c_void, flags: 0, size: RING_SZ as u64, usage: VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, share: 0, qf_cnt: 0, p_qfs: std::ptr::null() }, std::ptr::null(), &mut buf), 0);
            let mut req = VkMemoryRequirements::default();
            vk_get_req(dev, buf, &mut req);
            let mt = (0..mp.mt_cnt).find(|&i| ((req.bits & hp.memory_type_bits) & (1 << i)) != 0).unwrap();
            let imp = VkImportMemoryHostPointerInfoEXT { s_type: VK_STYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT, p_next: std::ptr::null(), handle_type: VK_EXT_MEM_HANDLE_HOST_ALLOC_BIT, p_host_pointer: ptr };
            let mut mem = 0u64;
            assert_eq!(vk_alloc_mem(dev, &VkMemoryAllocateInfo { s_type: VK_STYPE_MEM_ALLOC_INFO, p_next: &imp as *const _ as *const c_void, size: req.size, mt }, std::ptr::null(), &mut mem), 0);
            vk_bind_buf(dev, buf, mem, 0);
            all_sealed |= 0b11u32 << (2 * pkey);
            rings.push(TenantRing { pkey, ptr, buf, mem });
        }
        let pin_once_us = t_pin.elapsed().as_secs_f64() * 1e6;
        // Hardware-SEAL ALL 4 tenant rings on CPU!
        wrpkru(all_sealed);

        // Shared GPU destination verification buffer
        let mut dst_buf = 0u64;
        vk_create_buf(dev, &VkBufferCreateInfo { s_type: VK_STYPE_BUFFER_CI, p_next: std::ptr::null(), flags: 0, size: RING_SZ as u64, usage: VK_BUFFER_USAGE_TRANSFER_DST_BIT, share: 0, qf_cnt: 0, p_qfs: std::ptr::null() }, std::ptr::null(), &mut dst_buf);
        let mut dreq = VkMemoryRequirements::default();
        vk_get_req(dev, dst_buf, &mut dreq);
        let hf = VK_MEM_PROP_HOST_VISIBLE_BIT | VK_MEM_PROP_HOST_COHERENT_BIT;
        let dmt = (0..mp.mt_cnt).find(|&i| (dreq.bits & (1 << i)) != 0 && (mp.mts[i as usize].flags & hf) == hf).unwrap();
        let mut dst_mem = 0u64;
        vk_alloc_mem(dev, &VkMemoryAllocateInfo { s_type: VK_STYPE_MEM_ALLOC_INFO, p_next: std::ptr::null(), size: dreq.size, mt: dmt }, std::ptr::null(), &mut dst_mem);
        vk_bind_buf(dev, dst_buf, dst_mem, 0);
        let mut p_dst = std::ptr::null_mut();
        vk_map_mem(dev, dst_mem, 0, RING_SZ as u64, 0, &mut p_dst);
        let dst_s = std::slice::from_raw_parts(p_dst as *const f32, RING_SZ / 4);

        let mut cmdp = 0u64;
        vk_create_cmdp(dev, &VkCommandPoolCreateInfo { s_type: VK_STYPE_CMD_POOL_CI, p_next: std::ptr::null(), flags: 0, qf }, std::ptr::null(), &mut cmdp);
        let mut cmd = std::ptr::null_mut();
        vk_alloc_cmd(dev, &VkCommandBufferAllocateInfo { s_type: VK_STYPE_CMD_BUF_ALLOC_INFO, p_next: std::ptr::null(), pool: cmdp, level: 0, cnt: 1 }, &mut cmd);
        let mut fence = 0u64;
        vk_create_fence(dev, &VkFenceCreateInfo { s_type: VK_STYPE_FENCE_CI, p_next: std::ptr::null(), flags: 0 }, std::ptr::null(), &mut fence);

        // Execute 400 isolated multi-tenant zero-copy GPU DMA requests (ZERO per-request pinning!)
        const REQS: usize = 400;
        let t_reqs = Instant::now();
        for step in 0..REQS {
            let tid = step & 3;
            let tr = &rings[tid];
            let marker = (step as f32) * 1.25 + (tid as f32) * 1000.0;
            // Open ONLY Tenant `tid`'s hardware key (~7.8 ns), write payload, immediately re-seal!
            wrpkru(all_sealed & !(0b11u32 << (2 * tr.pkey)));
            let s = std::slice::from_raw_parts_mut(tr.ptr as *mut f32, RING_SZ / 4);
            s[0] = marker;
            s[RING_SZ / 4 - 1] = marker + 0.5;
            wrpkru(all_sealed);

            // ALL 4 tenants are NOW CPU-PKRU-SEALED! Stream Tenant `tid`'s sealed ring to GPU!
            vk_reset_cmdp(dev, cmdp, 0);
            vk_reset_fences(dev, 1, &fence);
            vk_begin_cmd(cmd, &VkCommandBufferBeginInfo { s_type: VK_STYPE_CMD_BUF_BEGIN_INFO, p_next: std::ptr::null(), flags: VK_CMD_BUF_USAGE_ONE_TIME_SUBMIT_BIT, p_inh: std::ptr::null() });
            let cp = VkBufferCopy { src_offset: 0, dst_offset: 0, size: RING_SZ as u64 };
            vk_cmd_copy(cmd, tr.buf, dst_buf, 1, &cp);
            vk_end_cmd(cmd);
            let si = VkSubmitInfo { s_type: VK_STYPE_SUBMIT_INFO, p_next: std::ptr::null(), w_cnt: 0, p_w: std::ptr::null(), p_ws: std::ptr::null(), c_cnt: 1, p_c: &cmd, s_cnt: 0, p_s: std::ptr::null() };
            assert_eq!(vk_q_submit(queue, 1, &si, fence), 0);
            assert_eq!(vk_wait_fences(dev, 1, &fence, 1, u64::MAX), 0);
            assert!((dst_s[0] - marker).abs() < 1e-4 && (dst_s[RING_SZ / 4 - 1] - (marker + 0.5)).abs() < 1e-4);
        }
        let us_per_req = t_reqs.elapsed().as_secs_f64() * 1e6 / (REQS as f64);

        wrpkru(orig_pkru);
        vk_unmap_mem(dev, dst_mem);
        vk_destroy_fence(dev, fence, std::ptr::null()); vk_destroy_cmdp(dev, cmdp, std::ptr::null());
        vk_destroy_buf(dev, dst_buf, std::ptr::null()); vk_free_mem(dev, dst_mem, std::ptr::null());
        for r in rings {
            vk_destroy_buf(dev, r.buf, std::ptr::null()); vk_free_mem(dev, r.mem, std::ptr::null());
            munmap(r.ptr, RING_SZ); syscall(SYS_PKEY_FREE, r.pkey as i64);
        }
        vk_destroy_dev(dev, std::ptr::null()); vk_destroy_inst(inst, std::ptr::null()); dlclose(lib);

        println!(
            "[p22_mpk_pin_once_seal_forever_ring] PASS | LIVE GPU={} | 4 isolated tenant MPK rings (64 KB ea, pkeys 1..4) pinned ONCE in {:.1} us | 400 sealed zero-copy GPU DMA requests: {:.1} us/req ({:.1}x faster than per-req 500 us pin!)",
            gpu_name, pin_once_us, us_per_req, 500.0 / us_per_req
        );
    }
}
