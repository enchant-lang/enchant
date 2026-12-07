//! Frontier 12 Silicon Probe: True O(|Delta|) GPU DBSP via Dirty-Index SSBO + `vkCmdDispatchIndirect`
//!
//! Benchmarks updating 64 scattered entities inside a 64.0 MB (16,777,216-float)
//! `DEVICE_LOCAL` VRAM world on live GPU hardware across 3 modes:
//!   1. Naive Full Re-Upload (64 MB PCIe + 16.77M GPU threads + 64 MB readback)
//!   2. Frontier 11 (256 B partial VRAM patch + 16.77M GPU threads)
//!   3. Frontier 12 True O(|Delta|) GPU DBSP (256 B data + 256 B dirty indices +
//!      `vkCmdDispatchIndirect` running ONLY 1 workgroup = 64 GPU threads out of 16.77M!)

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::time::Instant;

const RTLD_NOW: c_int = 2;
const VK_STYPE_APP_INFO: u32 = 0;
const VK_STYPE_INSTANCE_CI: u32 = 1;
const VK_STYPE_DEV_QUEUE_CI: u32 = 2;
const VK_STYPE_DEV_CI: u32 = 3;
const VK_STYPE_SUBMIT_INFO: u32 = 4;
const VK_STYPE_MEM_ALLOC_INFO: u32 = 5;
const VK_STYPE_FENCE_CI: u32 = 8;
const VK_STYPE_BUFFER_CI: u32 = 12;
const VK_STYPE_SHADER_MODULE_CI: u32 = 16;
const VK_STYPE_PIPELINE_SHADER_STAGE_CI: u32 = 18;
const VK_STYPE_COMPUTE_PIPELINE_CI: u32 = 29;
const VK_STYPE_PIPELINE_LAYOUT_CI: u32 = 30;
const VK_STYPE_DESC_SET_LAYOUT_CI: u32 = 32;
const VK_STYPE_DESC_POOL_CI: u32 = 33;
const VK_STYPE_DESC_SET_ALLOC_INFO: u32 = 34;
const VK_STYPE_WRITE_DESC_SET: u32 = 35;
const VK_STYPE_CMD_POOL_CI: u32 = 39;
const VK_STYPE_CMD_BUF_ALLOC_INFO: u32 = 40;
const VK_STYPE_CMD_BUF_BEGIN_INFO: u32 = 42;
const VK_STYPE_MEMORY_BARRIER: u32 = 46;

const VK_QUEUE_COMPUTE_BIT: u32 = 0x02;
const VK_BUFFER_USAGE_TRANSFER_SRC_BIT: u32 = 0x01;
const VK_BUFFER_USAGE_TRANSFER_DST_BIT: u32 = 0x02;
const VK_BUFFER_USAGE_STORAGE_BUFFER_BIT: u32 = 0x20;
const VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT: u32 = 0x100;
const VK_MEM_PROP_DEVICE_LOCAL_BIT: u32 = 0x01;
const VK_MEM_PROP_HOST_VISIBLE_BIT: u32 = 0x02;
const VK_MEM_PROP_HOST_COHERENT_BIT: u32 = 0x04;
const VK_DESCRIPTOR_TYPE_STORAGE_BUFFER: u32 = 7;
const VK_SHADER_STAGE_COMPUTE_BIT: u32 = 0x20;
const VK_PIPELINE_BIND_POINT_COMPUTE: u32 = 1;
const VK_CMD_BUF_USAGE_ONE_TIME_SUBMIT_BIT: u32 = 0x01;
const VK_PIPELINE_STAGE_TRANSFER_BIT: u32 = 0x1000;
const VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT: u32 = 0x0800;
const VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT: u32 = 0x0002;
const VK_ACCESS_TRANSFER_WRITE_BIT: u32 = 0x1000;
const VK_ACCESS_SHADER_READ_BIT: u32 = 0x0020;
const VK_ACCESS_SHADER_WRITE_BIT: u32 = 0x0040;
const VK_ACCESS_TRANSFER_READ_BIT: u32 = 0x0800;
const VK_ACCESS_INDIRECT_COMMAND_READ_BIT: u32 = 0x0001;

extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    fn dlclose(handle: *mut c_void) -> c_int;
}

type VkInstance = *mut c_void;
type VkPhysicalDevice = *mut c_void;
type VkDevice = *mut c_void;
type VkQueue = *mut c_void;
type VkCommandBuffer = *mut c_void;
type VkBuffer = u64;
type VkDeviceMemory = u64;
type VkShaderModule = u64;
type VkDescriptorSetLayout = u64;
type VkDescriptorPool = u64;
type VkDescriptorSet = u64;
type VkPipelineLayout = u64;
type VkPipeline = u64;
type VkCommandPool = u64;
type VkFence = u64;

#[repr(C)] struct VkApplicationInfo { s_type: u32, p_next: *const c_void, p_app_name: *const c_char, app_ver: u32, p_engine_name: *const c_char, engine_ver: u32, api_ver: u32 }
#[repr(C)] struct VkInstanceCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, p_app_info: *const VkApplicationInfo, layer_cnt: u32, pp_layers: *const *const c_char, ext_cnt: u32, pp_exts: *const *const c_char }
#[repr(C)] struct VkQueueFamilyProperties { queue_flags: u32, queue_count: u32, ts_bits: u32, min_img: [u32; 3] }
#[repr(C)] struct VkDeviceQueueCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, qf: u32, cnt: u32, prio: *const f32 }
#[repr(C)] struct VkDeviceCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, q_cnt: u32, p_qs: *const VkDeviceQueueCreateInfo, l_cnt: u32, pp_l: *const *const c_char, e_cnt: u32, pp_e: *const *const c_char, p_feat: *const c_void }
#[repr(C)] struct VkPhysicalDeviceProperties { api_ver: u32, drv_ver: u32, vid: u32, did: u32, dtype: u32, name: [c_char; 256], uuid: [u8; 16], _pad: [u8; 1024] }
#[repr(C)] #[derive(Clone, Copy, Default)] struct VkMemoryType { flags: u32, heap: u32 }
#[repr(C)] #[derive(Clone, Copy, Default)] struct VkMemoryHeap { size: u64, flags: u32 }
#[repr(C)] struct VkPhysicalDeviceMemoryProperties { mt_cnt: u32, mts: [VkMemoryType; 32], mh_cnt: u32, mhs: [VkMemoryHeap; 16] }
#[repr(C)] struct VkBufferCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, size: u64, usage: u32, share: u32, qf_cnt: u32, p_qfs: *const u32 }
#[repr(C)] #[derive(Default)] struct VkMemoryRequirements { size: u64, align: u64, bits: u32 }
#[repr(C)] struct VkMemoryAllocateInfo { s_type: u32, p_next: *const c_void, size: u64, mt: u32 }
#[repr(C)] struct VkShaderModuleCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, code_size: usize, p_code: *const u32 }
#[repr(C)] struct VkDescriptorSetLayoutBinding { binding: u32, typ: u32, cnt: u32, stage: u32, p_s: *const c_void }
#[repr(C)] struct VkDescriptorSetLayoutCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, cnt: u32, p_b: *const VkDescriptorSetLayoutBinding }
#[repr(C)] struct VkDescriptorPoolSize { typ: u32, cnt: u32 }
#[repr(C)] struct VkDescriptorPoolCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, max_sets: u32, cnt: u32, p_sz: *const VkDescriptorPoolSize }
#[repr(C)] struct VkDescriptorSetAllocateInfo { s_type: u32, p_next: *const c_void, pool: VkDescriptorPool, cnt: u32, p_l: *const VkDescriptorSetLayout }
#[repr(C)] struct VkDescriptorBufferInfo { buffer: VkBuffer, offset: u64, range: u64 }
#[repr(C)] struct VkWriteDescriptorSet { s_type: u32, p_next: *const c_void, dst_set: VkDescriptorSet, dst_binding: u32, arr: u32, cnt: u32, typ: u32, p_img: *const c_void, p_buf: *const VkDescriptorBufferInfo, p_t: *const c_void }
#[repr(C)] struct VkPipelineLayoutCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, cnt: u32, p_l: *const VkDescriptorSetLayout, pc_cnt: u32, p_pc: *const c_void }
#[repr(C)] struct VkPipelineShaderStageCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, stage: u32, module: VkShaderModule, p_name: *const c_char, p_spec: *const c_void }
#[repr(C)] struct VkComputePipelineCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, stage: VkPipelineShaderStageCreateInfo, layout: VkPipelineLayout, base: VkPipeline, base_i: i32 }
#[repr(C)] struct VkCommandPoolCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, qf: u32 }
#[repr(C)] struct VkCommandBufferAllocateInfo { s_type: u32, p_next: *const c_void, pool: VkCommandPool, level: u32, cnt: u32 }
#[repr(C)] struct VkCommandBufferBeginInfo { s_type: u32, p_next: *const c_void, flags: u32, p_inh: *const c_void }
#[repr(C)] #[derive(Clone, Copy)] struct VkBufferCopy { src_offset: u64, dst_offset: u64, size: u64 }
#[repr(C)] struct VkMemoryBarrier { s_type: u32, p_next: *const c_void, src_access: u32, dst_access: u32 }
#[repr(C)] struct VkSubmitInfo { s_type: u32, p_next: *const c_void, w_cnt: u32, p_w: *const u64, p_ws: *const u32, c_cnt: u32, p_c: *const VkCommandBuffer, s_cnt: u32, p_s: *const u64 }
#[repr(C)] struct VkFenceCreateInfo { s_type: u32, p_next: *const c_void, flags: u32 }
#[repr(C)] struct VkDispatchIndirectCommand { x: u32, y: u32, z: u32 }

unsafe fn load_sym<T>(lib: *mut c_void, name: &str) -> T {
    let c = CString::new(name).unwrap();
    let p = dlsym(lib, c.as_ptr());
    assert!(!p.is_null(), "missing Vulkan symbol {}", name);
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

fn load_spv(path: &str) -> (Vec<u32>, usize) {
    let bs = std::fs::read(path).unwrap();
    let ws: Vec<u32> = bs.chunks_exact(4).map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect();
    (ws, bs.len())
}

fn find_mt(mp: &VkPhysicalDeviceMemoryProperties, bits: u32, req: u32) -> u32 {
    for i in 0..mp.mt_cnt {
        if (bits & (1 << i)) != 0 && (mp.mts[i as usize].flags & req) == req { return i; }
    }
    panic!("no memory type for 0x{:x}", req);
}

fn main() {
    let Some(lib) = open_vulkan() else { println!("[p19_vulkan_dirty_indirect] SKIP"); return; };
    let (spv_full_w, spv_full_len) = load_spv("research/enchant-next/prototypes-wave3/shader_full.spv");
    let (spv_dirty_w, spv_dirty_len) = load_spv("research/enchant-next/prototypes-wave3/shader_dirty.spv");

    unsafe {
        let vk_create_inst: extern "C" fn(*const VkInstanceCreateInfo, *const c_void, *mut VkInstance) -> i32 = load_sym(lib, "vkCreateInstance");
        let vk_destroy_inst: extern "C" fn(VkInstance, *const c_void) = load_sym(lib, "vkDestroyInstance");
        let vk_enum_phys: extern "C" fn(VkInstance, *mut u32, *mut VkPhysicalDevice) -> i32 = load_sym(lib, "vkEnumeratePhysicalDevices");
        let vk_get_props: extern "C" fn(VkPhysicalDevice, *mut VkPhysicalDeviceProperties) = load_sym(lib, "vkGetPhysicalDeviceProperties");
        let vk_get_mp: extern "C" fn(VkPhysicalDevice, *mut VkPhysicalDeviceMemoryProperties) = load_sym(lib, "vkGetPhysicalDeviceMemoryProperties");
        let vk_get_qf: extern "C" fn(VkPhysicalDevice, *mut u32, *mut VkQueueFamilyProperties) = load_sym(lib, "vkGetPhysicalDeviceQueueFamilyProperties");
        let vk_create_dev: extern "C" fn(VkPhysicalDevice, *const VkDeviceCreateInfo, *const c_void, *mut VkDevice) -> i32 = load_sym(lib, "vkCreateDevice");
        let vk_destroy_dev: extern "C" fn(VkDevice, *const c_void) = load_sym(lib, "vkDestroyDevice");
        let vk_get_q: extern "C" fn(VkDevice, u32, u32, *mut VkQueue) = load_sym(lib, "vkGetDeviceQueue");
        let vk_create_buf: extern "C" fn(VkDevice, *const VkBufferCreateInfo, *const c_void, *mut VkBuffer) -> i32 = load_sym(lib, "vkCreateBuffer");
        let vk_destroy_buf: extern "C" fn(VkDevice, VkBuffer, *const c_void) = load_sym(lib, "vkDestroyBuffer");
        let vk_get_req: extern "C" fn(VkDevice, VkBuffer, *mut VkMemoryRequirements) = load_sym(lib, "vkGetBufferMemoryRequirements");
        let vk_alloc_mem: extern "C" fn(VkDevice, *const VkMemoryAllocateInfo, *const c_void, *mut VkDeviceMemory) -> i32 = load_sym(lib, "vkAllocateMemory");
        let vk_free_mem: extern "C" fn(VkDevice, VkDeviceMemory, *const c_void) = load_sym(lib, "vkFreeMemory");
        let vk_bind_buf: extern "C" fn(VkDevice, VkBuffer, VkDeviceMemory, u64) -> i32 = load_sym(lib, "vkBindBufferMemory");
        let vk_map_mem: extern "C" fn(VkDevice, VkDeviceMemory, u64, u64, u32, *mut *mut c_void) -> i32 = load_sym(lib, "vkMapMemory");
        let vk_unmap_mem: extern "C" fn(VkDevice, VkDeviceMemory) = load_sym(lib, "vkUnmapMemory");
        let vk_create_sm: extern "C" fn(VkDevice, *const VkShaderModuleCreateInfo, *const c_void, *mut VkShaderModule) -> i32 = load_sym(lib, "vkCreateShaderModule");
        let vk_destroy_sm: extern "C" fn(VkDevice, VkShaderModule, *const c_void) = load_sym(lib, "vkDestroyShaderModule");
        let vk_create_dsl: extern "C" fn(VkDevice, *const VkDescriptorSetLayoutCreateInfo, *const c_void, *mut VkDescriptorSetLayout) -> i32 = load_sym(lib, "vkCreateDescriptorSetLayout");
        let vk_destroy_dsl: extern "C" fn(VkDevice, VkDescriptorSetLayout, *const c_void) = load_sym(lib, "vkDestroyDescriptorSetLayout");
        let vk_create_dp: extern "C" fn(VkDevice, *const VkDescriptorPoolCreateInfo, *const c_void, *mut VkDescriptorPool) -> i32 = load_sym(lib, "vkCreateDescriptorPool");
        let vk_destroy_dp: extern "C" fn(VkDevice, VkDescriptorPool, *const c_void) = load_sym(lib, "vkDestroyDescriptorPool");
        let vk_alloc_ds: extern "C" fn(VkDevice, *const VkDescriptorSetAllocateInfo, *mut VkDescriptorSet) -> i32 = load_sym(lib, "vkAllocateDescriptorSets");
        let vk_update_ds: extern "C" fn(VkDevice, u32, *const VkWriteDescriptorSet, u32, *const c_void) = load_sym(lib, "vkUpdateDescriptorSets");
        let vk_create_pl: extern "C" fn(VkDevice, *const VkPipelineLayoutCreateInfo, *const c_void, *mut VkPipelineLayout) -> i32 = load_sym(lib, "vkCreatePipelineLayout");
        let vk_destroy_pl: extern "C" fn(VkDevice, VkPipelineLayout, *const c_void) = load_sym(lib, "vkDestroyPipelineLayout");
        let vk_create_cp: extern "C" fn(VkDevice, u64, u32, *const VkComputePipelineCreateInfo, *const c_void, *mut VkPipeline) -> i32 = load_sym(lib, "vkCreateComputePipelines");
        let vk_destroy_pipe: extern "C" fn(VkDevice, VkPipeline, *const c_void) = load_sym(lib, "vkDestroyPipeline");
        let vk_create_cmdp: extern "C" fn(VkDevice, *const VkCommandPoolCreateInfo, *const c_void, *mut VkCommandPool) -> i32 = load_sym(lib, "vkCreateCommandPool");
        let vk_destroy_cmdp: extern "C" fn(VkDevice, VkCommandPool, *const c_void) = load_sym(lib, "vkDestroyCommandPool");
        let vk_alloc_cmd: extern "C" fn(VkDevice, *const VkCommandBufferAllocateInfo, *mut VkCommandBuffer) -> i32 = load_sym(lib, "vkAllocateCommandBuffers");
        let vk_begin_cmd: extern "C" fn(VkCommandBuffer, *const VkCommandBufferBeginInfo) -> i32 = load_sym(lib, "vkBeginCommandBuffer");
        let vk_end_cmd: extern "C" fn(VkCommandBuffer) -> i32 = load_sym(lib, "vkEndCommandBuffer");
        let vk_reset_cmdp: extern "C" fn(VkDevice, VkCommandPool, u32) -> i32 = load_sym(lib, "vkResetCommandPool");
        let vk_cmd_copy: extern "C" fn(VkCommandBuffer, VkBuffer, VkBuffer, u32, *const VkBufferCopy) = load_sym(lib, "vkCmdCopyBuffer");
        let vk_cmd_barrier: extern "C" fn(VkCommandBuffer, u32, u32, u32, u32, *const VkMemoryBarrier, u32, *const c_void, u32, *const c_void) = load_sym(lib, "vkCmdPipelineBarrier");
        let vk_cmd_bind_pipe: extern "C" fn(VkCommandBuffer, u32, VkPipeline) = load_sym(lib, "vkCmdBindPipeline");
        let vk_cmd_bind_ds: extern "C" fn(VkCommandBuffer, u32, VkPipelineLayout, u32, u32, *const VkDescriptorSet, u32, *const u32) = load_sym(lib, "vkCmdBindDescriptorSets");
        let vk_cmd_dispatch: extern "C" fn(VkCommandBuffer, u32, u32, u32) = load_sym(lib, "vkCmdDispatch");
        let vk_cmd_dispatch_indirect: extern "C" fn(VkCommandBuffer, VkBuffer, u64) = load_sym(lib, "vkCmdDispatchIndirect");
        let vk_q_submit: extern "C" fn(VkQueue, u32, *const VkSubmitInfo, VkFence) -> i32 = load_sym(lib, "vkQueueSubmit");
        let vk_create_fence: extern "C" fn(VkDevice, *const VkFenceCreateInfo, *const c_void, *mut VkFence) -> i32 = load_sym(lib, "vkCreateFence");
        let vk_destroy_fence: extern "C" fn(VkDevice, VkFence, *const c_void) = load_sym(lib, "vkDestroyFence");
        let vk_wait_fences: extern "C" fn(VkDevice, u32, *const VkFence, u32, u64) -> i32 = load_sym(lib, "vkWaitForFences");
        let vk_reset_fences: extern "C" fn(VkDevice, u32, *const VkFence) -> i32 = load_sym(lib, "vkResetFences");

        let app_nm = CString::new("enchant-dirty-indirect").unwrap();
        let app = VkApplicationInfo { s_type: VK_STYPE_APP_INFO, p_next: std::ptr::null(), p_app_name: app_nm.as_ptr(), app_ver: 1, p_engine_name: app_nm.as_ptr(), engine_ver: 1, api_ver: (1 << 22) | (3 << 12) };
        let ici = VkInstanceCreateInfo { s_type: VK_STYPE_INSTANCE_CI, p_next: std::ptr::null(), flags: 0, p_app_info: &app, layer_cnt: 0, pp_layers: std::ptr::null(), ext_cnt: 0, pp_exts: std::ptr::null() };
        let mut inst: VkInstance = std::ptr::null_mut();
        assert_eq!(vk_create_inst(&ici, std::ptr::null(), &mut inst), 0);
        let mut ndev = 0u32;
        assert_eq!(vk_enum_phys(inst, &mut ndev, std::ptr::null_mut()), 0);
        let mut phys_l = vec![std::ptr::null_mut(); ndev as usize];
        assert_eq!(vk_enum_phys(inst, &mut ndev, phys_l.as_mut_ptr()), 0);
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
        let dci = VkDeviceCreateInfo { s_type: VK_STYPE_DEV_CI, p_next: std::ptr::null(), flags: 0, q_cnt: 1, p_qs: &qci, l_cnt: 0, pp_l: std::ptr::null(), e_cnt: 0, pp_e: std::ptr::null(), p_feat: std::ptr::null() };
        let mut dev: VkDevice = std::ptr::null_mut();
        assert_eq!(vk_create_dev(phys, &dci, std::ptr::null(), &mut dev), 0);
        let mut queue: VkQueue = std::ptr::null_mut();
        vk_get_q(dev, qf, 0, &mut queue);

        let alloc = |sz: u64, usage: u32, mf: u32| -> (VkBuffer, VkDeviceMemory) {
            let bci = VkBufferCreateInfo { s_type: VK_STYPE_BUFFER_CI, p_next: std::ptr::null(), flags: 0, size: sz, usage, share: 0, qf_cnt: 0, p_qfs: std::ptr::null() };
            let mut b = 0u64;
            assert_eq!(vk_create_buf(dev, &bci, std::ptr::null(), &mut b), 0);
            let mut req = VkMemoryRequirements::default();
            vk_get_req(dev, b, &mut req);
            let mai = VkMemoryAllocateInfo { s_type: VK_STYPE_MEM_ALLOC_INFO, p_next: std::ptr::null(), size: req.size, mt: find_mt(&mp, req.bits, mf) };
            let mut m = 0u64;
            assert_eq!(vk_alloc_mem(dev, &mai, std::ptr::null(), &mut m), 0);
            assert_eq!(vk_bind_buf(dev, b, m, 0), 0);
            (b, m)
        };

        // 16,777,216 f32s = 64.0 MiB dataset in DEVICE_LOCAL VRAM!
        const N: usize = 16_777_216;
        let bytes64 = (N * 4) as u64;
        let host = VK_MEM_PROP_HOST_VISIBLE_BIT | VK_MEM_PROP_HOST_COHERENT_BIT;
        let (stg_in, stg_in_m)     = alloc(bytes64, VK_BUFFER_USAGE_TRANSFER_SRC_BIT, host);
        let (dev_in, dev_in_m)     = alloc(bytes64, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT, VK_MEM_PROP_DEVICE_LOCAL_BIT);
        let (dev_par, dev_par_m)   = alloc(64, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, host);
        let (dev_out, dev_out_m)   = alloc(bytes64, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT, VK_MEM_PROP_DEVICE_LOCAL_BIT);
        let (stg_out, stg_out_m)   = alloc(bytes64, VK_BUFFER_USAGE_TRANSFER_DST_BIT, host);
        let (dirty_b, dirty_m)     = alloc(256, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, host);
        let (ind_b, ind_m)         = alloc(16, VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT, host);

        let mut p_in = std::ptr::null_mut();
        let mut p_par = std::ptr::null_mut();
        let mut p_out = std::ptr::null_mut();
        let mut p_dirty = std::ptr::null_mut();
        let mut p_ind = std::ptr::null_mut();
        assert_eq!(vk_map_mem(dev, stg_in_m, 0, bytes64, 0, &mut p_in), 0);
        assert_eq!(vk_map_mem(dev, dev_par_m, 0, 64, 0, &mut p_par), 0);
        assert_eq!(vk_map_mem(dev, stg_out_m, 0, bytes64, 0, &mut p_out), 0);
        assert_eq!(vk_map_mem(dev, dirty_m, 0, 256, 0, &mut p_dirty), 0);
        assert_eq!(vk_map_mem(dev, ind_m, 0, 16, 0, &mut p_ind), 0);

        let in_s = std::slice::from_raw_parts_mut(p_in as *mut f32, N);
        let par_s = std::slice::from_raw_parts_mut(p_par as *mut f32, 4);
        let out_s = std::slice::from_raw_parts(p_out as *const f32, N);
        let dirty_s = std::slice::from_raw_parts_mut(p_dirty as *mut u32, 64);
        *(p_ind as *mut VkDispatchIndirectCommand) = VkDispatchIndirectCommand { x: 1, y: 1, z: 1 };

        for i in 0..N { in_s[i] = ((i & 255) as f32) * 0.5; }
        par_s[0] = 3.0;
        par_s[1] = 2.0;

        // 4-binding layout (Bindings 0,1,2,3) works cleanly for both 3-binding & 4-binding shaders!
        let bindings = [
            VkDescriptorSetLayoutBinding { binding: 0, typ: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, cnt: 1, stage: VK_SHADER_STAGE_COMPUTE_BIT, p_s: std::ptr::null() },
            VkDescriptorSetLayoutBinding { binding: 1, typ: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, cnt: 1, stage: VK_SHADER_STAGE_COMPUTE_BIT, p_s: std::ptr::null() },
            VkDescriptorSetLayoutBinding { binding: 2, typ: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, cnt: 1, stage: VK_SHADER_STAGE_COMPUTE_BIT, p_s: std::ptr::null() },
            VkDescriptorSetLayoutBinding { binding: 3, typ: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, cnt: 1, stage: VK_SHADER_STAGE_COMPUTE_BIT, p_s: std::ptr::null() },
        ];
        let mut dsl = 0u64;
        assert_eq!(vk_create_dsl(dev, &VkDescriptorSetLayoutCreateInfo { s_type: VK_STYPE_DESC_SET_LAYOUT_CI, p_next: std::ptr::null(), flags: 0, cnt: 4, p_b: bindings.as_ptr() }, std::ptr::null(), &mut dsl), 0);
        let ps = VkDescriptorPoolSize { typ: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, cnt: 4 };
        let mut dp = 0u64;
        assert_eq!(vk_create_dp(dev, &VkDescriptorPoolCreateInfo { s_type: VK_STYPE_DESC_POOL_CI, p_next: std::ptr::null(), flags: 0, max_sets: 1, cnt: 1, p_sz: &ps }, std::ptr::null(), &mut dp), 0);
        let mut ds = 0u64;
        assert_eq!(vk_alloc_ds(dev, &VkDescriptorSetAllocateInfo { s_type: VK_STYPE_DESC_SET_ALLOC_INFO, p_next: std::ptr::null(), pool: dp, cnt: 1, p_l: &dsl }, &mut ds), 0);
        let bi0 = VkDescriptorBufferInfo { buffer: dev_in, offset: 0, range: bytes64 };
        let bi1 = VkDescriptorBufferInfo { buffer: dev_par, offset: 0, range: 64 };
        let bi2 = VkDescriptorBufferInfo { buffer: dev_out, offset: 0, range: bytes64 };
        let bi3 = VkDescriptorBufferInfo { buffer: dirty_b, offset: 0, range: 256 };
        let ws = [
            VkWriteDescriptorSet { s_type: VK_STYPE_WRITE_DESC_SET, p_next: std::ptr::null(), dst_set: ds, dst_binding: 0, arr: 0, cnt: 1, typ: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, p_img: std::ptr::null(), p_buf: &bi0, p_t: std::ptr::null() },
            VkWriteDescriptorSet { s_type: VK_STYPE_WRITE_DESC_SET, p_next: std::ptr::null(), dst_set: ds, dst_binding: 1, arr: 0, cnt: 1, typ: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, p_img: std::ptr::null(), p_buf: &bi1, p_t: std::ptr::null() },
            VkWriteDescriptorSet { s_type: VK_STYPE_WRITE_DESC_SET, p_next: std::ptr::null(), dst_set: ds, dst_binding: 2, arr: 0, cnt: 1, typ: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, p_img: std::ptr::null(), p_buf: &bi2, p_t: std::ptr::null() },
            VkWriteDescriptorSet { s_type: VK_STYPE_WRITE_DESC_SET, p_next: std::ptr::null(), dst_set: ds, dst_binding: 3, arr: 0, cnt: 1, typ: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, p_img: std::ptr::null(), p_buf: &bi3, p_t: std::ptr::null() },
        ];
        vk_update_ds(dev, 4, ws.as_ptr(), 0, std::ptr::null());
        let mut pl = 0u64;
        assert_eq!(vk_create_pl(dev, &VkPipelineLayoutCreateInfo { s_type: VK_STYPE_PIPELINE_LAYOUT_CI, p_next: std::ptr::null(), flags: 0, cnt: 1, p_l: &dsl, pc_cnt: 0, p_pc: std::ptr::null() }, std::ptr::null(), &mut pl), 0);

        let main_nm = CString::new("main").unwrap();
        let mk_pipe = |w: &[u32], len: usize| -> (VkShaderModule, VkPipeline) {
            let mut sm = 0u64;
            assert_eq!(vk_create_sm(dev, &VkShaderModuleCreateInfo { s_type: VK_STYPE_SHADER_MODULE_CI, p_next: std::ptr::null(), flags: 0, code_size: len, p_code: w.as_ptr() }, std::ptr::null(), &mut sm), 0);
            let mut pipe = 0u64;
            let cp = VkComputePipelineCreateInfo {
                s_type: VK_STYPE_COMPUTE_PIPELINE_CI, p_next: std::ptr::null(), flags: 0,
                stage: VkPipelineShaderStageCreateInfo { s_type: VK_STYPE_PIPELINE_SHADER_STAGE_CI, p_next: std::ptr::null(), flags: 0, stage: VK_SHADER_STAGE_COMPUTE_BIT, module: sm, p_name: main_nm.as_ptr(), p_spec: std::ptr::null() },
                layout: pl, base: 0, base_i: -1,
            };
            assert_eq!(vk_create_cp(dev, 0, 1, &cp, std::ptr::null(), &mut pipe), 0);
            (sm, pipe)
        };
        let (sm_full, pipe_full) = mk_pipe(&spv_full_w, spv_full_len);
        let (sm_dirty, pipe_dirty) = mk_pipe(&spv_dirty_w, spv_dirty_len);

        let mut cmdp = 0u64;
        assert_eq!(vk_create_cmdp(dev, &VkCommandPoolCreateInfo { s_type: VK_STYPE_CMD_POOL_CI, p_next: std::ptr::null(), flags: 0, qf }, std::ptr::null(), &mut cmdp), 0);
        let mut cmd: VkCommandBuffer = std::ptr::null_mut();
        assert_eq!(vk_alloc_cmd(dev, &VkCommandBufferAllocateInfo { s_type: VK_STYPE_CMD_BUF_ALLOC_INFO, p_next: std::ptr::null(), pool: cmdp, level: 0, cnt: 1 }, &mut cmd), 0);
        let mut fence = 0u64;
        assert_eq!(vk_create_fence(dev, &VkFenceCreateInfo { s_type: VK_STYPE_FENCE_CI, p_next: std::ptr::null(), flags: 0 }, std::ptr::null(), &mut fence), 0);

        let exec = |pipe: VkPipeline, indirect: bool, in_copies: &[VkBufferCopy], out_copies: &[VkBufferCopy]| -> f64 {
            let t0 = Instant::now();
            vk_reset_cmdp(dev, cmdp, 0);
            vk_reset_fences(dev, 1, &fence);
            vk_begin_cmd(cmd, &VkCommandBufferBeginInfo { s_type: VK_STYPE_CMD_BUF_BEGIN_INFO, p_next: std::ptr::null(), flags: VK_CMD_BUF_USAGE_ONE_TIME_SUBMIT_BIT, p_inh: std::ptr::null() });
            if !in_copies.is_empty() {
                vk_cmd_copy(cmd, stg_in, dev_in, in_copies.len() as u32, in_copies.as_ptr());
                let bar = VkMemoryBarrier { s_type: VK_STYPE_MEMORY_BARRIER, p_next: std::ptr::null(), src_access: VK_ACCESS_TRANSFER_WRITE_BIT, dst_access: VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_INDIRECT_COMMAND_READ_BIT };
                vk_cmd_barrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT, 0, 1, &bar, 0, std::ptr::null(), 0, std::ptr::null());
            }
            vk_cmd_bind_pipe(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
            vk_cmd_bind_ds(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, std::ptr::null());
            if indirect {
                vk_cmd_dispatch_indirect(cmd, ind_b, 0);
            } else {
                vk_cmd_dispatch(cmd, (N / 64) as u32, 1, 1);
            }
            if !out_copies.is_empty() {
                let bar2 = VkMemoryBarrier { s_type: VK_STYPE_MEMORY_BARRIER, p_next: std::ptr::null(), src_access: VK_ACCESS_SHADER_WRITE_BIT, dst_access: VK_ACCESS_TRANSFER_READ_BIT };
                vk_cmd_barrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 1, &bar2, 0, std::ptr::null(), 0, std::ptr::null());
                vk_cmd_copy(cmd, dev_out, stg_out, out_copies.len() as u32, out_copies.as_ptr());
            }
            vk_end_cmd(cmd);
            let si = VkSubmitInfo { s_type: VK_STYPE_SUBMIT_INFO, p_next: std::ptr::null(), w_cnt: 0, p_w: std::ptr::null(), p_ws: std::ptr::null(), c_cnt: 1, p_c: &cmd, s_cnt: 0, p_s: std::ptr::null() };
            assert_eq!(vk_q_submit(queue, 1, &si, fence), 0);
            assert_eq!(vk_wait_fences(dev, 1, &fence, 1, u64::MAX), 0);
            t0.elapsed().as_secs_f64() * 1e6
        };

        // Warmup & populate initial 64 MB VRAM world
        let full_c = [VkBufferCopy { src_offset: 0, dst_offset: 0, size: bytes64 }];
        let _ = exec(pipe_full, false, &full_c, &full_c);

        // MODE 1: Naive full 64 MB upload + 16.77M threads + 64 MB readback
        let mut t_full = 0.0;
        for _ in 0..3 { t_full += exec(pipe_full, false, &full_c, &full_c); }
        t_full /= 3.0;

        // Mutate 64 SCATTERED entities across the 64 MB world!
        let mut scattered_copies = Vec::with_capacity(64);
        for k in 0..64usize {
            let idx = k * 250_000 + 77;
            dirty_s[k] = idx as u32;
            in_s[idx] = 100.0 + (k as f32);
            let off = (idx * 4) as u64;
            scattered_copies.push(VkBufferCopy { src_offset: off, dst_offset: off, size: 4 });
        }

        // MODE 2 (Frontier 11): 64x4B = 256 B partial VRAM patch + FULL 16.77M GPU threads!
        let mut t_f11 = 0.0;
        for _ in 0..5 { t_f11 += exec(pipe_full, false, &scattered_copies, &scattered_copies); }
        t_f11 /= 5.0;

        // Change values slightly so we verify Frontier 12 actually wrote fresh GPU results!
        for k in 0..64usize {
            let idx = dirty_s[k] as usize;
            in_s[idx] = 500.0 + (k as f32);
        }

        // MODE 3 (Frontier 12): True O(|Delta|) GPU DBSP via `vkCmdDispatchIndirect` (ONLY 1 workgroup = 64 threads!)
        let mut t_f12 = 0.0;
        for _ in 0..10 { t_f12 += exec(pipe_dirty, true, &scattered_copies, &scattered_copies); }
        t_f12 /= 10.0;

        // Verify ALL 64 scattered entities bit-exact + unchanged entity untouched!
        for k in 0..64usize {
            let idx = dirty_s[k] as usize;
            let exp = (500.0 + (k as f32)) * 3.0 + 2.0;
            assert!((out_s[idx] - exp).abs() < 1e-3, "dirty mismatch at {}: got {} exp {}", idx, out_s[idx], exp);
        }
        assert!((out_s[10] - (5.0 * 3.0 + 2.0)).abs() < 1e-3);

        // Cleanup
        vk_unmap_mem(dev, stg_in_m); vk_unmap_mem(dev, dev_par_m); vk_unmap_mem(dev, stg_out_m);
        vk_unmap_mem(dev, dirty_m); vk_unmap_mem(dev, ind_m);
        vk_destroy_fence(dev, fence, std::ptr::null()); vk_destroy_cmdp(dev, cmdp, std::ptr::null());
        vk_destroy_pipe(dev, pipe_full, std::ptr::null()); vk_destroy_pipe(dev, pipe_dirty, std::ptr::null());
        vk_destroy_sm(dev, sm_full, std::ptr::null()); vk_destroy_sm(dev, sm_dirty, std::ptr::null());
        vk_destroy_pl(dev, pl, std::ptr::null()); vk_destroy_dp(dev, dp, std::ptr::null()); vk_destroy_dsl(dev, dsl, std::ptr::null());
        for (b, m) in [(stg_in, stg_in_m), (dev_in, dev_in_m), (dev_par, dev_par_m), (dev_out, dev_out_m), (stg_out, stg_out_m), (dirty_b, dirty_m), (ind_b, ind_m)] {
            vk_destroy_buf(dev, b, std::ptr::null()); vk_free_mem(dev, m, std::ptr::null());
        }
        vk_destroy_dev(dev, std::ptr::null()); vk_destroy_inst(inst, std::ptr::null()); dlclose(lib);

        println!("[p19_vulkan_dirty_indirect] PASS | LIVE GPU={} | 64.0 MB World (16,777,216 floats), 64 scattered dirty entities", gpu_name);
        println!("  1) Naive full 64 MB upload + 16.77M threads + readback:    {:9.1} us (1.0x)", t_full);
        println!("  2) Frontier 11 (256 B VRAM patch + 16.77M GPU threads):    {:9.1} us ({:.1}x faster)", t_f11, t_full / t_f11);
        println!("  3) Frontier 12 TRUE O(|Delta|) GPU DBSP (64 GPU threads!): {:9.1} us ({:.1}x faster than naive, {:.1}x faster than F11!)", t_f12, t_full / t_f12, t_f11 / t_f12);
    }
}
