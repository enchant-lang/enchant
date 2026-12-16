//! Zero-Dependency Lazy Vulkan 1.4 Compute Engine (`dlopen("libvulkan.so.1")`).
//!
//! Never loads Vulkan at process startup — preserving ~5 MB baseline RSS for CLI,
//! servers, LSP, and MCP workloads. When explicitly invoked via `compute.gpu/*`, lazily
//! initializes a persistent Vulkan compute context supporting:
//!   - `compile_spirv_shader`: verify & compile pure-Enchant SPIR-V 1.3 shaders
//!   - `alloc_ssbo` / `free_ssbo`: `DEVICE_LOCAL` VRAM storage buffers + staging
//!   - `patch_ssbo`: O(|Delta|) partial-range `vkCmdCopyBuffer` DMA into VRAM
//!   - `dispatch_compute`: cached compute pipelines + N-binding SSBO `vkCmdDispatch`
//!   - `read_ssbo`: partial or full GPU->CPU readback

#[derive(Debug, Clone)]
pub struct MpkGpuDmaReport {
    pub available: bool,
    pub hw_mpk: bool,
    pub pkey: i32,
    pub elem_count: usize,
    pub byte_len: usize,
    pub dma_us: f64,
    pub exact_match: bool,
    pub gpu_name: String,
    pub reason: String,
}

#[derive(Debug, Clone)]
pub struct VulkanCompileReport {
    pub available: bool,
    pub valid_spirv: bool,
    pub shader_ok: bool,
    pub byte_len: usize,
    pub word_count: usize,
    pub gpus: Vec<String>,
    pub compile_us: f64,
    pub rss_before_mb: f64,
    pub rss_after_mb: f64,
    pub lib_path: String,
    pub reason: String,
}

#[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
mod linux_vk {
    use super::{MpkGpuDmaReport, VulkanCompileReport};
    use std::collections::HashMap;
    use std::ffi::{c_char, c_int, c_void, CStr, CString};
    use std::sync::{Mutex, OnceLock};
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

    const VK_PHYSICAL_DEVICE_TYPE_CPU: u32 = 4;
    const VK_QUEUE_COMPUTE_BIT: u32 = 0x0000_0002;
    const VK_BUFFER_USAGE_TRANSFER_SRC_BIT: u32 = 0x0000_0001;
    const VK_BUFFER_USAGE_TRANSFER_DST_BIT: u32 = 0x0000_0002;
    const VK_BUFFER_USAGE_STORAGE_BUFFER_BIT: u32 = 0x0000_0020;
    const VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT: u32 = 0x0000_0100;
    const VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT: u32 = 0x0000_0002;
    const VK_ACCESS_INDIRECT_COMMAND_READ_BIT: u32 = 0x0000_0001;
    const VK_STYPE_EXTERNAL_MEMORY_BUFFER_CI: u32 = 1000072000;
    const VK_STYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT: u32 = 1000178000;
    const VK_STYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT: u32 = 1000178001;
    const VK_EXT_MEM_HANDLE_HOST_ALLOC_BIT: u32 = 0x0000_0080;
    const VK_MEM_PROP_DEVICE_LOCAL_BIT: u32 = 0x0000_0001;
    const VK_MEM_PROP_HOST_VISIBLE_BIT: u32 = 0x0000_0002;
    const VK_MEM_PROP_HOST_COHERENT_BIT: u32 = 0x0000_0004;
    const VK_MEM_PROP_HOST_CACHED_BIT: u32 = 0x0000_0008;
    const VK_DESCRIPTOR_TYPE_STORAGE_BUFFER: u32 = 7;
    const VK_SHADER_STAGE_COMPUTE_BIT: u32 = 0x0000_0020;
    const VK_PIPELINE_BIND_POINT_COMPUTE: u32 = 1;
    const VK_CMD_BUF_USAGE_ONE_TIME_SUBMIT_BIT: u32 = 0x0000_0001;
    const VK_PIPELINE_STAGE_TRANSFER_BIT: u32 = 0x0000_1000;
    const VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT: u32 = 0x0000_0800;
    const VK_ACCESS_TRANSFER_WRITE_BIT: u32 = 0x0000_1000;
    const VK_ACCESS_SHADER_READ_BIT: u32 = 0x0000_0020;
    const VK_ACCESS_SHADER_WRITE_BIT: u32 = 0x0000_0040;
    const VK_ACCESS_TRANSFER_READ_BIT: u32 = 0x0000_0800;
    const VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT: u32 = 0x0000_0001;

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

    #[repr(C)]
    struct VkApplicationInfo {
        s_type: u32, p_next: *const c_void, p_app_name: *const c_char, app_ver: u32,
        p_engine_name: *const c_char, engine_ver: u32, api_ver: u32,
    }
    #[repr(C)]
    struct VkInstanceCreateInfo {
        s_type: u32, p_next: *const c_void, flags: u32, p_app_info: *const VkApplicationInfo,
        layer_cnt: u32, pp_layers: *const *const c_char, ext_cnt: u32, pp_exts: *const *const c_char,
    }
    #[repr(C)]
    struct VkQueueFamilyProperties {
        queue_flags: u32, queue_count: u32, timestamp_valid_bits: u32, min_img_granularity: [u32; 3],
    }
    #[repr(C)]
    struct VkDeviceQueueCreateInfo {
        s_type: u32, p_next: *const c_void, flags: u32, queue_family_index: u32,
        queue_count: u32, p_priorities: *const f32,
    }
    #[repr(C)]
    struct VkDeviceCreateInfo {
        s_type: u32, p_next: *const c_void, flags: u32, q_cnt: u32, p_qs: *const VkDeviceQueueCreateInfo,
        l_cnt: u32, pp_l: *const *const c_char, e_cnt: u32, pp_e: *const *const c_char, p_feat: *const c_void,
    }
    #[repr(C)]
    struct VkPhysicalDeviceProperties {
        api_ver: u32, drv_ver: u32, vendor_id: u32, dev_id: u32, dev_type: u32,
        device_name: [c_char; 256], uuid: [u8; 16], _pad: [u8; 1024],
    }
    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct VkMemoryType { property_flags: u32, heap_index: u32 }
    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct VkMemoryHeap { size: u64, flags: u32 }
    #[repr(C)]
    struct VkPhysicalDeviceMemoryProperties {
        memory_type_count: u32, memory_types: [VkMemoryType; 32],
        memory_heap_count: u32, memory_heaps: [VkMemoryHeap; 16],
    }
    #[repr(C)]
    struct VkBufferCreateInfo {
        s_type: u32, p_next: *const c_void, flags: u32, size: u64, usage: u32,
        sharing_mode: u32, qf_cnt: u32, p_qfs: *const u32,
    }
    #[repr(C)]
    #[derive(Default)]
    struct VkMemoryRequirements { size: u64, alignment: u64, memory_type_bits: u32 }
    #[repr(C)]
    struct VkMemoryAllocateInfo {
        s_type: u32, p_next: *const c_void, allocation_size: u64, memory_type_index: u32,
    }
    #[repr(C)]
    struct VkShaderModuleCreateInfo {
        s_type: u32, p_next: *const c_void, flags: u32, code_size: usize, p_code: *const u32,
    }
    #[repr(C)]
    struct VkDescriptorSetLayoutBinding {
        binding: u32, descriptor_type: u32, descriptor_count: u32, stage_flags: u32, p_samplers: *const c_void,
    }
    #[repr(C)]
    struct VkDescriptorSetLayoutCreateInfo {
        s_type: u32, p_next: *const c_void, flags: u32, binding_count: u32, p_bindings: *const VkDescriptorSetLayoutBinding,
    }
    #[repr(C)]
    struct VkDescriptorPoolSize { typ: u32, descriptor_count: u32 }
    #[repr(C)]
    struct VkDescriptorPoolCreateInfo {
        s_type: u32, p_next: *const c_void, flags: u32, max_sets: u32,
        pool_size_count: u32, p_pool_sizes: *const VkDescriptorPoolSize,
    }
    #[repr(C)]
    struct VkDescriptorSetAllocateInfo {
        s_type: u32, p_next: *const c_void, pool: VkDescriptorPool,
        set_count: u32, p_set_layouts: *const VkDescriptorSetLayout,
    }
    #[repr(C)]
    struct VkDescriptorBufferInfo { buffer: VkBuffer, offset: u64, range: u64 }
    #[repr(C)]
    struct VkWriteDescriptorSet {
        s_type: u32, p_next: *const c_void, dst_set: VkDescriptorSet, dst_binding: u32,
        dst_array_elem: u32, desc_count: u32, desc_type: u32,
        p_img: *const c_void, p_buf: *const VkDescriptorBufferInfo, p_texel: *const c_void,
    }
    #[repr(C)]
    struct VkPipelineLayoutCreateInfo {
        s_type: u32, p_next: *const c_void, flags: u32, set_layout_count: u32,
        p_set_layouts: *const VkDescriptorSetLayout, push_cnt: u32, p_push: *const c_void,
    }
    #[repr(C)]
    struct VkPipelineShaderStageCreateInfo {
        s_type: u32, p_next: *const c_void, flags: u32, stage: u32,
        module: VkShaderModule, p_name: *const c_char, p_spec: *const c_void,
    }
    #[repr(C)]
    struct VkComputePipelineCreateInfo {
        s_type: u32, p_next: *const c_void, flags: u32, stage: VkPipelineShaderStageCreateInfo,
        layout: VkPipelineLayout, base_pipeline: VkPipeline, base_index: i32,
    }
    #[repr(C)]
    struct VkCommandPoolCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, qf_index: u32 }
    #[repr(C)]
    struct VkCommandBufferAllocateInfo { s_type: u32, p_next: *const c_void, pool: VkCommandPool, level: u32, count: u32 }
    #[repr(C)]
    struct VkCommandBufferBeginInfo { s_type: u32, p_next: *const c_void, flags: u32, p_inh: *const c_void }
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct VkBufferCopy { src_offset: u64, dst_offset: u64, size: u64 }
    #[repr(C)]
    struct VkMemoryBarrier { s_type: u32, p_next: *const c_void, src_access: u32, dst_access: u32 }
    #[repr(C)]
    struct VkSubmitInfo {
        s_type: u32, p_next: *const c_void, wait_cnt: u32, p_wait: *const u64, p_wait_stage: *const u32,
        cmd_cnt: u32, p_cmds: *const VkCommandBuffer, sig_cnt: u32, p_sig: *const u64,
    }
    #[repr(C)]
    struct VkFenceCreateInfo { s_type: u32, p_next: *const c_void, flags: u32 }
    #[repr(C)]
    struct VkDispatchIndirectCommand { x: u32, y: u32, z: u32 }
    #[repr(C)]
    struct VkExtensionProperties { ext_name: [c_char; 256], spec_ver: u32 }
    #[repr(C)]
    struct VkExternalMemoryBufferCreateInfo { s_type: u32, p_next: *const c_void, handle_types: u32 }
    #[repr(C)]
    struct VkMemoryHostPointerPropertiesEXT { s_type: u32, p_next: *mut c_void, memory_type_bits: u32 }
    #[repr(C)]
    struct VkImportMemoryHostPointerInfoEXT { s_type: u32, p_next: *const c_void, handle_type: u32, p_host_pointer: *mut c_void }

    fn read_vm_rss_mb() -> f64 {
        if let Ok(s) = std::fs::read_to_string("/proc/self/status") {
            for line in s.lines() {
                if let Some(rest) = line.strip_prefix("VmRSS:") {
                    if let Some(kb) = rest
                        .split_whitespace()
                        .next()
                        .and_then(|v| v.parse::<f64>().ok())
                    {
                        return kb / 1024.0;
                    }
                }
            }
        }
        0.0
    }

    unsafe fn load_sym<T>(handle: *mut c_void, name: &str) -> Option<T> {
        let c = CString::new(name).ok()?;
        let p = dlsym(handle, c.as_ptr());
        if p.is_null() {
            return None;
        }
        Some(std::mem::transmute_copy(&p))
    }

    fn open_vulkan_lib() -> Option<(*mut c_void, String)> {
        let mut candidates = Vec::new();
        if let Ok(extra) = std::env::var("VULKAN_LIB_PATH") {
            if !extra.is_empty() {
                candidates.push(extra);
            }
        }
        candidates.push("libvulkan.so.1".to_string());
        candidates.push("/run/opengl-driver/lib/libvulkan.so.1".to_string());
        candidates.push("/usr/lib/libvulkan.so.1".to_string());
        candidates.push("/usr/lib/x86_64-linux-gnu/libvulkan.so.1".to_string());
        candidates.push("/usr/lib/aarch64-linux-gnu/libvulkan.so.1".to_string());
        if let Ok(rd) = std::fs::read_dir("/nix/store") {
            for ent in rd.flatten() {
                let nm = ent.file_name();
                if nm.to_string_lossy().contains("vulkan-loader-") {
                    let cand = ent.path().join("lib/libvulkan.so.1");
                    if cand.exists() {
                        candidates.push(cand.to_string_lossy().into_owned());
                        break;
                    }
                }
            }
        }
        for path in candidates {
            if let Ok(c) = CString::new(path.as_str()) {
                let h = unsafe { dlopen(c.as_ptr(), RTLD_NOW) };
                if !h.is_null() {
                    return Some((h, path));
                }
            }
        }
        None
    }

    fn fnv64(bytes: &[u8]) -> u64 {
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for &b in bytes {
            h ^= b as u64;
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        h
    }

    struct VkFns {
        create_buf: extern "C" fn(VkDevice, *const VkBufferCreateInfo, *const c_void, *mut VkBuffer) -> i32,
        destroy_buf: extern "C" fn(VkDevice, VkBuffer, *const c_void),
        get_buf_req: extern "C" fn(VkDevice, VkBuffer, *mut VkMemoryRequirements),
        alloc_mem: extern "C" fn(VkDevice, *const VkMemoryAllocateInfo, *const c_void, *mut VkDeviceMemory) -> i32,
        free_mem: extern "C" fn(VkDevice, VkDeviceMemory, *const c_void),
        bind_buf: extern "C" fn(VkDevice, VkBuffer, VkDeviceMemory, u64) -> i32,
        map_mem: extern "C" fn(VkDevice, VkDeviceMemory, u64, u64, u32, *mut *mut c_void) -> i32,
        unmap_mem: extern "C" fn(VkDevice, VkDeviceMemory),
        create_sm: extern "C" fn(VkDevice, *const VkShaderModuleCreateInfo, *const c_void, *mut VkShaderModule) -> i32,
        destroy_sm: extern "C" fn(VkDevice, VkShaderModule, *const c_void),
        create_dsl: extern "C" fn(VkDevice, *const VkDescriptorSetLayoutCreateInfo, *const c_void, *mut VkDescriptorSetLayout) -> i32,
        create_dp: extern "C" fn(VkDevice, *const VkDescriptorPoolCreateInfo, *const c_void, *mut VkDescriptorPool) -> i32,
        destroy_dp: extern "C" fn(VkDevice, VkDescriptorPool, *const c_void),
        alloc_ds: extern "C" fn(VkDevice, *const VkDescriptorSetAllocateInfo, *mut VkDescriptorSet) -> i32,
        free_ds: extern "C" fn(VkDevice, VkDescriptorPool, u32, *const VkDescriptorSet) -> i32,
        update_ds: extern "C" fn(VkDevice, u32, *const VkWriteDescriptorSet, u32, *const c_void),
        create_pl: extern "C" fn(VkDevice, *const VkPipelineLayoutCreateInfo, *const c_void, *mut VkPipelineLayout) -> i32,
        create_cp: extern "C" fn(VkDevice, u64, u32, *const VkComputePipelineCreateInfo, *const c_void, *mut VkPipeline) -> i32,
        reset_cmdp: extern "C" fn(VkDevice, VkCommandPool, u32) -> i32,
        begin_cmd: extern "C" fn(VkCommandBuffer, *const VkCommandBufferBeginInfo) -> i32,
        end_cmd: extern "C" fn(VkCommandBuffer) -> i32,
        cmd_copy: extern "C" fn(VkCommandBuffer, VkBuffer, VkBuffer, u32, *const VkBufferCopy),
        cmd_barrier: extern "C" fn(VkCommandBuffer, u32, u32, u32, u32, *const VkMemoryBarrier, u32, *const c_void, u32, *const c_void),
        cmd_bind_pipe: extern "C" fn(VkCommandBuffer, u32, VkPipeline),
        cmd_bind_ds: extern "C" fn(VkCommandBuffer, u32, VkPipelineLayout, u32, u32, *const VkDescriptorSet, u32, *const u32),
        cmd_dispatch: extern "C" fn(VkCommandBuffer, u32, u32, u32),
        cmd_dispatch_indirect: extern "C" fn(VkCommandBuffer, VkBuffer, u64),
        q_submit: extern "C" fn(VkQueue, u32, *const VkSubmitInfo, VkFence) -> i32,
        wait_fences: extern "C" fn(VkDevice, u32, *const VkFence, u32, u64) -> i32,
        reset_fences: extern "C" fn(VkDevice, u32, *const VkFence) -> i32,
    }

    struct SsboEntry {
        dev_buf: VkBuffer,
        dev_mem: VkDeviceMemory,
        stg_buf: VkBuffer,
        stg_mem: VkDeviceMemory,
        stg_ptr: *mut c_void,
        byte_len: u64,
        elem_count: usize,
    }

    struct CachedPipeline {
        dsl: VkDescriptorSetLayout,
        layout: VkPipelineLayout,
        pipeline: VkPipeline,
    }

    // A set describes addresses, so the same set can serve several dispatches
    // even when a preceding dispatch has changed the contents of a buffer.
    #[derive(Default)]
    struct GraphBindings<'a> {
        slots: HashMap<(VkDescriptorSetLayout, &'a [u64]), usize>,
        layouts: Vec<VkDescriptorSetLayout>,
        buffers: Vec<&'a [u64]>,
        descriptors: u32,
    }

    impl<'a> GraphBindings<'a> {
        fn slot(&mut self, layout: VkDescriptorSetLayout, ids: &'a [u64]) -> Result<usize, String> {
            if let Some(&i) = self.slots.get(&(layout, ids)) {
                return Ok(i);
            }
            self.descriptors = u32::try_from(ids.len())
                .ok()
                .and_then(|n| self.descriptors.checked_add(n))
                .ok_or("too many graph buffer bindings")?;
            let i = self.layouts.len();
            self.slots.insert((layout, ids), i);
            self.layouts.push(layout);
            self.buffers.push(ids);
            Ok(i)
        }
    }

    const POOL_SETS: u32 = 64;
    const POOL_BUFFERS: u32 = 256;

    #[test]
    fn graph_bindings_reuse_only_an_identical_layout_and_ordered_tuple() {
        let mut plan = GraphBindings::default();
        let a = vec![4, 7];
        let copy = a.clone();
        for _ in 0..1000 {
            assert_eq!(plan.slot(11, &a).unwrap(), 0);
            assert_eq!(plan.slot(11, &copy).unwrap(), 0);
        }
        assert_eq!(plan.slot(11, &[7, 4]).unwrap(), 1);
        assert_eq!(plan.slot(12, &a).unwrap(), 2);
        assert_eq!(plan.layouts, [11, 11, 12]);
        assert_eq!(plan.descriptors, 6);
    }

    struct MpkPinnedRing {
        region: crate::runtime::mpk::MpkRealmRegion,
        imp_buf: VkBuffer,
        imp_mem: VkDeviceMemory,
        dst_buf: VkBuffer,
        dst_mem: VkDeviceMemory,
        dst_ptr: *mut c_void,
        page_len: usize,
        elem_cap: usize,
        pkey: i32,
        hw_mpk: bool,
    }

    struct VkEngine {
        _lib: *mut c_void,
        lib_path: String,
        gpus: Vec<String>,
        _inst: VkInstance,
        dev: VkDevice,
        queue: VkQueue,
        mem_props: VkPhysicalDeviceMemoryProperties,
        cmd_pool: VkCommandPool,
        cmd_buf: VkCommandBuffer,
        desc_pool: VkDescriptorPool,
        fence: VkFence,
        ind_buf: VkBuffer,
        ind_mem: VkDeviceMemory,
        ind_ptr: *mut c_void,
        supports_mpk_dma: bool,
        get_host_ptr_props: Option<extern "C" fn(VkDevice, u32, *const c_void, *mut VkMemoryHostPointerPropertiesEXT) -> i32>,
        fns: VkFns,
        next_buf_id: u64,
        buffers: HashMap<u64, SsboEntry>,
        pipelines: HashMap<(u64, usize), CachedPipeline>,
        next_ring_id: u64,
        mpk_rings: HashMap<u64, MpkPinnedRing>,
    }

    unsafe impl Send for VkEngine {}

    impl VkEngine {
        fn init() -> Result<Self, String> {
            let (lib, lib_path) = open_vulkan_lib().ok_or("libvulkan.so.1 not found")?;
            unsafe {
                let create_inst: extern "C" fn(*const VkInstanceCreateInfo, *const c_void, *mut VkInstance) -> i32 =
                    load_sym(lib, "vkCreateInstance").ok_or("missing vkCreateInstance")?;
                let enum_phys: extern "C" fn(VkInstance, *mut u32, *mut VkPhysicalDevice) -> i32 =
                    load_sym(lib, "vkEnumeratePhysicalDevices").ok_or("missing vkEnumeratePhysicalDevices")?;
                let get_props: extern "C" fn(VkPhysicalDevice, *mut VkPhysicalDeviceProperties) =
                    load_sym(lib, "vkGetPhysicalDeviceProperties").ok_or("missing vkGetPhysicalDeviceProperties")?;
                let get_mem_props: extern "C" fn(VkPhysicalDevice, *mut VkPhysicalDeviceMemoryProperties) =
                    load_sym(lib, "vkGetPhysicalDeviceMemoryProperties").ok_or("missing vkGetPhysicalDeviceMemoryProperties")?;
                let get_qf: extern "C" fn(VkPhysicalDevice, *mut u32, *mut VkQueueFamilyProperties) =
                    load_sym(lib, "vkGetPhysicalDeviceQueueFamilyProperties").ok_or("missing vkGetPhysicalDeviceQueueFamilyProperties")?;
                let create_dev: extern "C" fn(VkPhysicalDevice, *const VkDeviceCreateInfo, *const c_void, *mut VkDevice) -> i32 =
                    load_sym(lib, "vkCreateDevice").ok_or("missing vkCreateDevice")?;
                let get_queue: extern "C" fn(VkDevice, u32, u32, *mut VkQueue) =
                    load_sym(lib, "vkGetDeviceQueue").ok_or("missing vkGetDeviceQueue")?;
                let create_cmdp: extern "C" fn(VkDevice, *const VkCommandPoolCreateInfo, *const c_void, *mut VkCommandPool) -> i32 =
                    load_sym(lib, "vkCreateCommandPool").ok_or("missing vkCreateCommandPool")?;
                let alloc_cmd: extern "C" fn(VkDevice, *const VkCommandBufferAllocateInfo, *mut VkCommandBuffer) -> i32 =
                    load_sym(lib, "vkAllocateCommandBuffers").ok_or("missing vkAllocateCommandBuffers")?;
                let create_fence: extern "C" fn(VkDevice, *const VkFenceCreateInfo, *const c_void, *mut VkFence) -> i32 =
                    load_sym(lib, "vkCreateFence").ok_or("missing vkCreateFence")?;

                let fns = VkFns {
                    create_buf: load_sym(lib, "vkCreateBuffer").ok_or("missing vkCreateBuffer")?,
                    destroy_buf: load_sym(lib, "vkDestroyBuffer").ok_or("missing vkDestroyBuffer")?,
                    get_buf_req: load_sym(lib, "vkGetBufferMemoryRequirements").ok_or("missing vkGetBufferMemoryRequirements")?,
                    alloc_mem: load_sym(lib, "vkAllocateMemory").ok_or("missing vkAllocateMemory")?,
                    free_mem: load_sym(lib, "vkFreeMemory").ok_or("missing vkFreeMemory")?,
                    bind_buf: load_sym(lib, "vkBindBufferMemory").ok_or("missing vkBindBufferMemory")?,
                    map_mem: load_sym(lib, "vkMapMemory").ok_or("missing vkMapMemory")?,
                    unmap_mem: load_sym(lib, "vkUnmapMemory").ok_or("missing vkUnmapMemory")?,
                    create_sm: load_sym(lib, "vkCreateShaderModule").ok_or("missing vkCreateShaderModule")?,
                    destroy_sm: load_sym(lib, "vkDestroyShaderModule").ok_or("missing vkDestroyShaderModule")?,
                    create_dsl: load_sym(lib, "vkCreateDescriptorSetLayout").ok_or("missing vkCreateDescriptorSetLayout")?,
                    create_dp: load_sym(lib, "vkCreateDescriptorPool").ok_or("missing vkCreateDescriptorPool")?,
                    destroy_dp: load_sym(lib, "vkDestroyDescriptorPool").ok_or("missing vkDestroyDescriptorPool")?,
                    alloc_ds: load_sym(lib, "vkAllocateDescriptorSets").ok_or("missing vkAllocateDescriptorSets")?,
                    free_ds: load_sym(lib, "vkFreeDescriptorSets").ok_or("missing vkFreeDescriptorSets")?,
                    update_ds: load_sym(lib, "vkUpdateDescriptorSets").ok_or("missing vkUpdateDescriptorSets")?,
                    create_pl: load_sym(lib, "vkCreatePipelineLayout").ok_or("missing vkCreatePipelineLayout")?,
                    create_cp: load_sym(lib, "vkCreateComputePipelines").ok_or("missing vkCreateComputePipelines")?,
                    reset_cmdp: load_sym(lib, "vkResetCommandPool").ok_or("missing vkResetCommandPool")?,
                    begin_cmd: load_sym(lib, "vkBeginCommandBuffer").ok_or("missing vkBeginCommandBuffer")?,
                    end_cmd: load_sym(lib, "vkEndCommandBuffer").ok_or("missing vkEndCommandBuffer")?,
                    cmd_copy: load_sym(lib, "vkCmdCopyBuffer").ok_or("missing vkCmdCopyBuffer")?,
                    cmd_barrier: load_sym(lib, "vkCmdPipelineBarrier").ok_or("missing vkCmdPipelineBarrier")?,
                    cmd_bind_pipe: load_sym(lib, "vkCmdBindPipeline").ok_or("missing vkCmdBindPipeline")?,
                    cmd_bind_ds: load_sym(lib, "vkCmdBindDescriptorSets").ok_or("missing vkCmdBindDescriptorSets")?,
                    cmd_dispatch: load_sym(lib, "vkCmdDispatch").ok_or("missing vkCmdDispatch")?,
                    cmd_dispatch_indirect: load_sym(lib, "vkCmdDispatchIndirect").ok_or("missing vkCmdDispatchIndirect")?,
                    q_submit: load_sym(lib, "vkQueueSubmit").ok_or("missing vkQueueSubmit")?,
                    wait_fences: load_sym(lib, "vkWaitForFences").ok_or("missing vkWaitForFences")?,
                    reset_fences: load_sym(lib, "vkResetFences").ok_or("missing vkResetFences")?,
                };

                let app_nm = CString::new("enchant-vulkan-engine").unwrap();
                let app_info = VkApplicationInfo {
                    s_type: VK_STYPE_APP_INFO, p_next: std::ptr::null(),
                    p_app_name: app_nm.as_ptr(), app_ver: 1, p_engine_name: app_nm.as_ptr(), engine_ver: 1,
                    api_ver: (1 << 22) | (3 << 12),
                };
                let inst_ci = VkInstanceCreateInfo {
                    s_type: VK_STYPE_INSTANCE_CI, p_next: std::ptr::null(), flags: 0, p_app_info: &app_info,
                    layer_cnt: 0, pp_layers: std::ptr::null(), ext_cnt: 0, pp_exts: std::ptr::null(),
                };
                let mut inst: VkInstance = std::ptr::null_mut();
                if create_inst(&inst_ci, std::ptr::null(), &mut inst) != 0 || inst.is_null() {
                    dlclose(lib);
                    return Err("vkCreateInstance failed".into());
                }

                let mut ndev = 0u32;
                if enum_phys(inst, &mut ndev, std::ptr::null_mut()) != 0 || ndev == 0 {
                    return Err("no Vulkan physical devices".into());
                }
                let mut phys_list = vec![std::ptr::null_mut(); ndev as usize];
                let _ = enum_phys(inst, &mut ndev, phys_list.as_mut_ptr());
                let phys = phys_list[0];
                let mut cpu_device = false;
                let mut gpus = Vec::new();
                for &p in &phys_list {
                    let mut props: VkPhysicalDeviceProperties = std::mem::zeroed();
                    get_props(p, &mut props);
                    if p == phys { cpu_device = props.dev_type == VK_PHYSICAL_DEVICE_TYPE_CPU; }
                    gpus.push(CStr::from_ptr(props.device_name.as_ptr()).to_string_lossy().into_owned());
                }
                let mut mem_props: VkPhysicalDeviceMemoryProperties = std::mem::zeroed();
                get_mem_props(phys, &mut mem_props);

                let mut nqf = 0u32;
                get_qf(phys, &mut nqf, std::ptr::null_mut());
                let mut qfs: Vec<VkQueueFamilyProperties> = (0..nqf).map(|_| std::mem::zeroed()).collect();
                get_qf(phys, &mut nqf, qfs.as_mut_ptr());
                let qf_idx = qfs
                    .iter()
                    .position(|q| (q.queue_flags & VK_QUEUE_COMPUTE_BIT) != 0)
                    .ok_or("no Vulkan compute queue")? as u32;

                let prio = 1.0f32;
                let q_ci = VkDeviceQueueCreateInfo {
                    s_type: VK_STYPE_DEV_QUEUE_CI, p_next: std::ptr::null(), flags: 0,
                    queue_family_index: qf_idx, queue_count: 1, p_priorities: &prio,
                };
                let enum_exts: Option<extern "C" fn(VkPhysicalDevice, *const c_char, *mut u32, *mut VkExtensionProperties) -> i32> =
                    load_sym(lib, "vkEnumerateDeviceExtensionProperties");
                let mut has_ext_host = false;
                if let Some(f_ext) = enum_exts {
                    let mut next = 0u32;
                    if f_ext(phys, std::ptr::null(), &mut next, std::ptr::null_mut()) == 0 && next > 0 {
                        let mut exts: Vec<VkExtensionProperties> = (0..next).map(|_| std::mem::zeroed()).collect();
                        if f_ext(phys, std::ptr::null(), &mut next, exts.as_mut_ptr()) == 0 {
                            has_ext_host = exts.iter().any(|e| {
                                CStr::from_ptr(e.ext_name.as_ptr()).to_string_lossy() == "VK_EXT_external_memory_host"
                            });
                        }
                    }
                }
                let ext_host_c = CString::new("VK_EXT_external_memory_host").unwrap();
                let ext_host_ptr = ext_host_c.as_ptr();
                let dev_ci = VkDeviceCreateInfo {
                    s_type: VK_STYPE_DEV_CI, p_next: std::ptr::null(), flags: 0, q_cnt: 1, p_qs: &q_ci,
                    l_cnt: 0, pp_l: std::ptr::null(),
                    e_cnt: if has_ext_host { 1 } else { 0 },
                    pp_e: if has_ext_host { &ext_host_ptr } else { std::ptr::null() },
                    p_feat: std::ptr::null(),
                };
                let mut dev: VkDevice = std::ptr::null_mut();
                if create_dev(phys, &dev_ci, std::ptr::null(), &mut dev) != 0 || dev.is_null() {
                    return Err("vkCreateDevice failed".into());
                }
                let get_dev_proc: Option<extern "C" fn(VkDevice, *const c_char) -> *mut c_void> =
                    load_sym(lib, "vkGetDeviceProcAddr");
                let get_host_ptr_props = if has_ext_host {
                    get_dev_proc.and_then(|gdp| {
                        let fn_c = CString::new("vkGetMemoryHostPointerPropertiesEXT").unwrap();
                        let p = gdp(dev, fn_c.as_ptr());
                        if p.is_null() { None } else { Some(std::mem::transmute(p)) }
                    })
                } else {
                    None
                };
                let mut queue: VkQueue = std::ptr::null_mut();
                get_queue(dev, qf_idx, 0, &mut queue);

                let cmdp_ci = VkCommandPoolCreateInfo {
                    s_type: VK_STYPE_CMD_POOL_CI, p_next: std::ptr::null(), flags: 0, qf_index: qf_idx,
                };
                let mut cmd_pool: VkCommandPool = 0;
                if create_cmdp(dev, &cmdp_ci, std::ptr::null(), &mut cmd_pool) != 0 {
                    return Err("vkCreateCommandPool failed".into());
                }
                let cmda = VkCommandBufferAllocateInfo {
                    s_type: VK_STYPE_CMD_BUF_ALLOC_INFO, p_next: std::ptr::null(),
                    pool: cmd_pool, level: 0, count: 1,
                };
                let mut cmd_buf: VkCommandBuffer = std::ptr::null_mut();
                if alloc_cmd(dev, &cmda, &mut cmd_buf) != 0 {
                    return Err("vkAllocateCommandBuffers failed".into());
                }

                let ps = VkDescriptorPoolSize { typ: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, descriptor_count: POOL_BUFFERS };
                let dp_ci = VkDescriptorPoolCreateInfo {
                    s_type: VK_STYPE_DESC_POOL_CI, p_next: std::ptr::null(),
                    flags: VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT,
                    max_sets: POOL_SETS, pool_size_count: 1, p_pool_sizes: &ps,
                };
                let mut desc_pool: VkDescriptorPool = 0;
                if (fns.create_dp)(dev, &dp_ci, std::ptr::null(), &mut desc_pool) != 0 {
                    return Err("vkCreateDescriptorPool failed".into());
                }

                let fci = VkFenceCreateInfo { s_type: VK_STYPE_FENCE_CI, p_next: std::ptr::null(), flags: 0 };
                let mut fence: VkFence = 0;
                if create_fence(dev, &fci, std::ptr::null(), &mut fence) != 0 {
                    return Err("vkCreateFence failed".into());
                }

                // Allocate persistent 16-byte HOST_VISIBLE indirect dispatch command buffer
                let ind_bci = VkBufferCreateInfo {
                    s_type: VK_STYPE_BUFFER_CI, p_next: std::ptr::null(), flags: 0,
                    size: 16, usage: VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,
                    sharing_mode: 0, qf_cnt: 0, p_qfs: std::ptr::null(),
                };
                let mut ind_buf: VkBuffer = 0;
                if (fns.create_buf)(dev, &ind_bci, std::ptr::null(), &mut ind_buf) != 0 {
                    return Err("vkCreateBuffer indirect failed".into());
                }
                let mut ind_req = VkMemoryRequirements::default();
                (fns.get_buf_req)(dev, ind_buf, &mut ind_req);
                let host_flags = VK_MEM_PROP_HOST_VISIBLE_BIT | VK_MEM_PROP_HOST_COHERENT_BIT;
                let ind_mt = (0..mem_props.memory_type_count)
                    .find(|&i| (ind_req.memory_type_bits & (1 << i)) != 0
                        && (mem_props.memory_types[i as usize].property_flags & host_flags) == host_flags)
                    .ok_or("no host memory type for indirect buffer")?;
                let mut ind_mem: VkDeviceMemory = 0;
                if (fns.alloc_mem)(dev, &VkMemoryAllocateInfo {
                    s_type: VK_STYPE_MEM_ALLOC_INFO, p_next: std::ptr::null(),
                    allocation_size: ind_req.size, memory_type_index: ind_mt,
                }, std::ptr::null(), &mut ind_mem) != 0 {
                    return Err("vkAllocateMemory indirect failed".into());
                }
                if (fns.bind_buf)(dev, ind_buf, ind_mem, 0) != 0 {
                    return Err("vkBindBufferMemory indirect failed".into());
                }
                let mut ind_ptr: *mut c_void = std::ptr::null_mut();
                if (fns.map_mem)(dev, ind_mem, 0, 16, 0, &mut ind_ptr) != 0 {
                    return Err("vkMapMemory indirect failed".into());
                }

                Ok(Self {
                    _lib: lib,
                    lib_path,
                    gpus,
                    _inst: inst,
                    dev,
                    queue,
                    mem_props,
                    cmd_pool,
                    cmd_buf,
                    desc_pool,
                    fence,
                    ind_buf,
                    ind_mem,
                    ind_ptr,
                    // CPU Vulkan drivers execute copies on CPU threads, which cannot read PKRU-sealed pages.
                    supports_mpk_dma: !cpu_device && get_host_ptr_props.is_some()
                        && crate::runtime::mpk::is_mpk_supported(),
                    get_host_ptr_props,
                    fns,
                    next_buf_id: 1,
                    buffers: HashMap::new(),
                    pipelines: HashMap::new(),
                    next_ring_id: 1,
                    mpk_rings: HashMap::new(),
                })
            }
        }

        fn find_mem_type(&self, type_bits: u32, req: u32) -> Result<u32, String> {
            for i in 0..self.mem_props.memory_type_count {
                if (type_bits & (1 << i)) != 0
                    && (self.mem_props.memory_types[i as usize].property_flags & req) == req
                {
                    return Ok(i);
                }
            }
            Err(format!("no Vulkan memory type for flags 0x{:x}", req))
        }

        fn create_raw_buf(&self, size: u64, usage: u32, mem_flags: u32) -> Result<(VkBuffer, VkDeviceMemory), String> {
            let bci = VkBufferCreateInfo {
                s_type: VK_STYPE_BUFFER_CI, p_next: std::ptr::null(), flags: 0,
                size: size.max(16), usage, sharing_mode: 0, qf_cnt: 0, p_qfs: std::ptr::null(),
            };
            let mut buf: VkBuffer = 0;
            if (self.fns.create_buf)(self.dev, &bci, std::ptr::null(), &mut buf) != 0 {
                return Err("vkCreateBuffer failed".into());
            }
            let mut req = VkMemoryRequirements::default();
            (self.fns.get_buf_req)(self.dev, buf, &mut req);
            let mt = self.find_mem_type(req.memory_type_bits, mem_flags)?;
            let mai = VkMemoryAllocateInfo {
                s_type: VK_STYPE_MEM_ALLOC_INFO, p_next: std::ptr::null(),
                allocation_size: req.size, memory_type_index: mt,
            };
            let mut mem: VkDeviceMemory = 0;
            if (self.fns.alloc_mem)(self.dev, &mai, std::ptr::null(), &mut mem) != 0 {
                return Err("vkAllocateMemory failed".into());
            }
            if (self.fns.bind_buf)(self.dev, buf, mem, 0) != 0 {
                return Err("vkBindBufferMemory failed".into());
            }
            Ok((buf, mem))
        }

        fn submit_copy(&self, src: VkBuffer, dst: VkBuffer, copy: VkBufferCopy) -> Result<f64, String> {
            let t0 = Instant::now();
            (self.fns.reset_cmdp)(self.dev, self.cmd_pool, 0);
            (self.fns.reset_fences)(self.dev, 1, &self.fence);
            let bi = VkCommandBufferBeginInfo {
                s_type: VK_STYPE_CMD_BUF_BEGIN_INFO, p_next: std::ptr::null(),
                flags: VK_CMD_BUF_USAGE_ONE_TIME_SUBMIT_BIT, p_inh: std::ptr::null(),
            };
            (self.fns.begin_cmd)(self.cmd_buf, &bi);
            (self.fns.cmd_copy)(self.cmd_buf, src, dst, 1, &copy);
            (self.fns.end_cmd)(self.cmd_buf);
            let si = VkSubmitInfo {
                s_type: VK_STYPE_SUBMIT_INFO, p_next: std::ptr::null(),
                wait_cnt: 0, p_wait: std::ptr::null(), p_wait_stage: std::ptr::null(),
                cmd_cnt: 1, p_cmds: &self.cmd_buf, sig_cnt: 0, p_sig: std::ptr::null(),
            };
            if (self.fns.q_submit)(self.queue, 1, &si, self.fence) != 0 {
                return Err("vkQueueSubmit copy failed".into());
            }
            (self.fns.wait_fences)(self.dev, 1, &self.fence, 1, u64::MAX);
            Ok(t0.elapsed().as_secs_f64() * 1e6)
        }

        fn alloc_ssbo(&mut self, data: &[f32]) -> Result<u64, String> {
            let elem_count = data.len().max(1);
            let byte_len = (elem_count * 4) as u64;
            let host_cached = VK_MEM_PROP_HOST_VISIBLE_BIT | VK_MEM_PROP_HOST_COHERENT_BIT | VK_MEM_PROP_HOST_CACHED_BIT;
            let host_flags = VK_MEM_PROP_HOST_VISIBLE_BIT | VK_MEM_PROP_HOST_COHERENT_BIT;
            let (dev_buf, dev_mem) = self.create_raw_buf(
                byte_len,
                VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
                VK_MEM_PROP_DEVICE_LOCAL_BIT,
            )?;
            let (stg_buf, stg_mem) = self.create_raw_buf(
                byte_len,
                VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                host_cached,
            ).or_else(|_| self.create_raw_buf(
                byte_len,
                VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                host_flags,
            ))?;
            let mut stg_ptr: *mut c_void = std::ptr::null_mut();
            if (self.fns.map_mem)(self.dev, stg_mem, 0, byte_len, 0, &mut stg_ptr) != 0 {
                return Err("vkMapMemory failed".into());
            }
            if !data.is_empty() {
                unsafe {
                    std::ptr::copy_nonoverlapping(data.as_ptr(), stg_ptr as *mut f32, data.len());
                }
                self.submit_copy(stg_buf, dev_buf, VkBufferCopy { src_offset: 0, dst_offset: 0, size: byte_len })?;
            }
            let id = self.next_buf_id;
            self.next_buf_id += 1;
            self.buffers.insert(id, SsboEntry { dev_buf, dev_mem, stg_buf, stg_mem, stg_ptr, byte_len, elem_count });
            Ok(id)
        }

        fn patch_ssbo(&mut self, id: u64, offset_elems: usize, data: &[f32]) -> Result<f64, String> {
            let ent = self.buffers.get(&id).ok_or_else(|| format!("unknown SSBO handle {}", id))?;
            if offset_elems + data.len() > ent.elem_count {
                return Err("patch_ssbo out of bounds".into());
            }
            if data.is_empty() {
                return Ok(0.0);
            }
            let byte_off = (offset_elems * 4) as u64;
            let byte_sz = (data.len() * 4) as u64;
            unsafe {
                std::ptr::copy_nonoverlapping(
                    data.as_ptr(),
                    (ent.stg_ptr as *mut f32).add(offset_elems),
                    data.len(),
                );
            }
            self.submit_copy(
                ent.stg_buf,
                ent.dev_buf,
                VkBufferCopy { src_offset: byte_off, dst_offset: byte_off, size: byte_sz },
            )
        }


        fn read_ssbo_into_slice(&self, id: u64, offset_elems: usize, dst: &mut [f32]) -> Result<f64, String> {
            let ent = self.buffers.get(&id).ok_or_else(|| format!("unknown SSBO handle {}", id))?;
            let count = dst.len();
            if offset_elems + count > ent.elem_count {
                return Err("read_ssbo_into_slice out of bounds".into());
            }
            if count == 0 {
                return Ok(0.0);
            }
            let t0 = Instant::now();
            let byte_off = (offset_elems * 4) as u64;
            let byte_sz = (count * 4) as u64;
            self.submit_copy(
                ent.dev_buf,
                ent.stg_buf,
                VkBufferCopy { src_offset: byte_off, dst_offset: byte_off, size: byte_sz },
            )?;
            unsafe {
                std::ptr::copy_nonoverlapping(
                    (ent.stg_ptr as *const f32).add(offset_elems),
                    dst.as_mut_ptr(),
                    count,
                );
            }
            Ok(t0.elapsed().as_secs_f64() * 1e6)
        }

        fn read_u32_ssbo_into_slice(&self, id: u64, offset_elems: usize, dst: &mut [u32]) -> Result<f64, String> {
            let ent = self.buffers.get(&id).ok_or_else(|| format!("unknown SSBO handle {}", id))?;
            let count = dst.len();
            if offset_elems + count > ent.elem_count {
                return Err("read_u32_ssbo_into_slice out of bounds".into());
            }
            if count == 0 {
                return Ok(0.0);
            }
            let t0 = Instant::now();
            let byte_off = (offset_elems * 4) as u64;
            let byte_sz = (count * 4) as u64;
            self.submit_copy(
                ent.dev_buf,
                ent.stg_buf,
                VkBufferCopy { src_offset: byte_off, dst_offset: byte_off, size: byte_sz },
            )?;
            unsafe {
                std::ptr::copy_nonoverlapping(
                    (ent.stg_ptr as *const u32).add(offset_elems),
                    dst.as_mut_ptr(),
                    count,
                );
            }
            Ok(t0.elapsed().as_secs_f64() * 1e6)
        }

        fn read_ssbo(&self, id: u64, offset_elems: usize, count: usize) -> Result<Vec<f32>, String> {
            let ent = self.buffers.get(&id).ok_or_else(|| format!("unknown SSBO handle {}", id))?;
            if offset_elems + count > ent.elem_count {
                return Err("read_ssbo out of bounds".into());
            }
            if count == 0 {
                return Ok(Vec::new());
            }
            let byte_off = (offset_elems * 4) as u64;
            let byte_sz = (count * 4) as u64;
            self.submit_copy(
                ent.dev_buf,
                ent.stg_buf,
                VkBufferCopy { src_offset: byte_off, dst_offset: byte_off, size: byte_sz },
            )?;
            let mut out = vec![0.0f32; count];
            unsafe {
                std::ptr::copy_nonoverlapping(
                    (ent.stg_ptr as *const f32).add(offset_elems),
                    out.as_mut_ptr(),
                    count,
                );
            }
            Ok(out)
        }

        fn free_ssbo(&mut self, id: u64) -> Result<(), String> {
            if let Some(ent) = self.buffers.remove(&id) {
                (self.fns.unmap_mem)(self.dev, ent.stg_mem);
                (self.fns.destroy_buf)(self.dev, ent.dev_buf, std::ptr::null());
                (self.fns.free_mem)(self.dev, ent.dev_mem, std::ptr::null());
                (self.fns.destroy_buf)(self.dev, ent.stg_buf, std::ptr::null());
                (self.fns.free_mem)(self.dev, ent.stg_mem, std::ptr::null());
            }
            Ok(())
        }

        fn alloc_i32_ssbo(&mut self, data: &[i32]) -> Result<u64, String> {
            let u32_view: Vec<u32> = data.iter().map(|&v| v as u32).collect();
            self.alloc_u32_ssbo(&u32_view)
        }

        fn patch_i32_ssbo(&mut self, id: u64, offset_elems: usize, data: &[i32]) -> Result<f64, String> {
            let u32_view: Vec<u32> = data.iter().map(|&v| v as u32).collect();
            self.patch_u32_ssbo(id, offset_elems, &u32_view)
        }

        fn read_i32_ssbo(&self, id: u64, offset_elems: usize, count: usize) -> Result<Vec<i32>, String> {
            let ent = self.buffers.get(&id).ok_or_else(|| format!("unknown i32 SSBO {}", id))?;
            if offset_elems + count > ent.elem_count {
                return Err("read_i32_ssbo out of bounds".into());
            }
            if count == 0 {
                return Ok(Vec::new());
            }
            let byte_off = (offset_elems * 4) as u64;
            let byte_sz = (count * 4) as u64;
            self.submit_copy(ent.dev_buf, ent.stg_buf, VkBufferCopy { src_offset: byte_off, dst_offset: byte_off, size: byte_sz })?;
            let mut out = vec![0i32; count];
            unsafe {
                std::ptr::copy_nonoverlapping((ent.stg_ptr as *const i32).add(offset_elems), out.as_mut_ptr(), count);
            }
            Ok(out)
        }

        fn alloc_mpk_ring(&mut self, elem_cap: usize) -> Result<(u64, i32, bool), String> {
            if !self.supports_mpk_dma {
                return Err("device does not support MPK-sealed DMA".into());
            }
            let get_hp = self.get_host_ptr_props.unwrap();
            let raw_bytes = elem_cap.max(1) * 4;
            let page_len = ((raw_bytes + 4095) / 4096) * 4096;
            let mut region = crate::runtime::mpk::MpkRealmRegion::allocate(page_len)?;
            let pkey_opt = region.pkey_id();
            let hw_mpk = pkey_opt.is_some();
            let pkey = pkey_opt.unwrap_or(-1);

            // Pin ONCE into Vulkan while owning realm's PKRU key is open; seals via wrpkru on return!
            let (imp_buf, imp_mem) = region.with_access(|buf| -> Result<(VkBuffer, VkDeviceMemory), String> {
                let host_ptr = buf.as_mut_ptr() as *mut c_void;
                let mut hprops = VkMemoryHostPointerPropertiesEXT {
                    s_type: VK_STYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT,
                    p_next: std::ptr::null_mut(),
                    memory_type_bits: 0,
                };
                if get_hp(self.dev, VK_EXT_MEM_HANDLE_HOST_ALLOC_BIT, host_ptr, &mut hprops) != 0 {
                    return Err("vkGetMemoryHostPointerPropertiesEXT failed".into());
                }
                let ext_bci = VkExternalMemoryBufferCreateInfo {
                    s_type: VK_STYPE_EXTERNAL_MEMORY_BUFFER_CI,
                    p_next: std::ptr::null(),
                    handle_types: VK_EXT_MEM_HANDLE_HOST_ALLOC_BIT,
                };
                let mut imp_buf: VkBuffer = 0;
                if (self.fns.create_buf)(self.dev, &VkBufferCreateInfo {
                    s_type: VK_STYPE_BUFFER_CI,
                    p_next: &ext_bci as *const _ as *const c_void,
                    flags: 0,
                    size: page_len as u64,
                    usage: VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                    sharing_mode: 0, qf_cnt: 0, p_qfs: std::ptr::null(),
                }, std::ptr::null(), &mut imp_buf) != 0 {
                    return Err("vkCreateBuffer mpk ring failed".into());
                }
                let mut req = VkMemoryRequirements::default();
                (self.fns.get_buf_req)(self.dev, imp_buf, &mut req);
                let usable = req.memory_type_bits & hprops.memory_type_bits;
                let mt = (0..self.mem_props.memory_type_count)
                    .find(|&i| (usable & (1 << i)) != 0)
                    .ok_or("no matching mpk ring memory type")?;
                let imp_info = VkImportMemoryHostPointerInfoEXT {
                    s_type: VK_STYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT,
                    p_next: std::ptr::null(),
                    handle_type: VK_EXT_MEM_HANDLE_HOST_ALLOC_BIT,
                    p_host_pointer: host_ptr,
                };
                let mut imp_mem: VkDeviceMemory = 0;
                if (self.fns.alloc_mem)(self.dev, &VkMemoryAllocateInfo {
                    s_type: VK_STYPE_MEM_ALLOC_INFO,
                    p_next: &imp_info as *const _ as *const c_void,
                    allocation_size: req.size,
                    memory_type_index: mt,
                }, std::ptr::null(), &mut imp_mem) != 0 {
                    (self.fns.destroy_buf)(self.dev, imp_buf, std::ptr::null());
                    return Err("vkAllocateMemory mpk ring failed".into());
                }
                (self.fns.bind_buf)(self.dev, imp_buf, imp_mem, 0);
                Ok((imp_buf, imp_mem))
            })?;

            let host_flags = VK_MEM_PROP_HOST_VISIBLE_BIT | VK_MEM_PROP_HOST_COHERENT_BIT;
            let (dst_buf, dst_mem) = self.create_raw_buf(page_len as u64, VK_BUFFER_USAGE_TRANSFER_DST_BIT, host_flags)?;
            let mut dst_ptr: *mut c_void = std::ptr::null_mut();
            if (self.fns.map_mem)(self.dev, dst_mem, 0, page_len as u64, 0, &mut dst_ptr) != 0 {
                return Err("vkMapMemory mpk ring dst failed".into());
            }
            let id = self.next_ring_id;
            self.next_ring_id += 1;
            self.mpk_rings.insert(id, MpkPinnedRing {
                region, imp_buf, imp_mem, dst_buf, dst_mem, dst_ptr, page_len, elem_cap, pkey, hw_mpk,
            });
            Ok((id, pkey, hw_mpk))
        }

        fn write_and_dma_mpk_ring(&mut self, id: u64, data: &[f32]) -> Result<(f64, bool), String> {
            let (imp_buf, dst_buf, dst_ptr, copy_bytes) = {
                let r = self.mpk_rings.get_mut(&id).ok_or_else(|| format!("unknown mpk ring {}", id))?;
                if data.len() > r.elem_cap {
                    return Err("write_and_dma_mpk_ring out of bounds".into());
                }
                // Unseal ONLY this tenant ring (~7.8 ns), write payload, IMMEDIATELY re-seal!
                r.region.with_access(|buf| {
                    if !data.is_empty() {
                        unsafe {
                            std::ptr::copy_nonoverlapping(data.as_ptr() as *const u8, buf.as_mut_ptr(), data.len() * 4);
                        }
                    }
                });
                (r.imp_buf, r.dst_buf, r.dst_ptr, (data.len().max(1) * 4) as u64)
            };
            // Ring is NOW CPU-PKRU-SEALED! Zero-copy GPU DMA with ZERO vkAllocateMemory!
            let dma_us = self.submit_copy(imp_buf, dst_buf, VkBufferCopy { src_offset: 0, dst_offset: 0, size: copy_bytes })?;
            let exact = unsafe {
                let got = std::slice::from_raw_parts(dst_ptr as *const f32, data.len());
                got.iter().zip(data.iter()).all(|(a, b)| (a - b).abs() < 1e-5)
            };
            Ok((dma_us, exact))
        }

        fn free_mpk_ring(&mut self, id: u64) -> Result<(), String> {
            if let Some(r) = self.mpk_rings.remove(&id) {
                (self.fns.unmap_mem)(self.dev, r.dst_mem);
                (self.fns.destroy_buf)(self.dev, r.imp_buf, std::ptr::null());
                (self.fns.free_mem)(self.dev, r.imp_mem, std::ptr::null());
                (self.fns.destroy_buf)(self.dev, r.dst_buf, std::ptr::null());
                (self.fns.free_mem)(self.dev, r.dst_mem, std::ptr::null());
                let _ = r.page_len;
                let _ = r.pkey;
                let _ = r.hw_mpk;
                drop(r.region);
            }
            Ok(())
        }

        fn alloc_u32_ssbo(&mut self, data: &[u32]) -> Result<u64, String> {
            let elem_count = data.len().max(1);
            let byte_len = (elem_count * 4) as u64;
            let host_flags = VK_MEM_PROP_HOST_VISIBLE_BIT | VK_MEM_PROP_HOST_COHERENT_BIT;
            let (dev_buf, dev_mem) = self.create_raw_buf(
                byte_len,
                VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
                VK_MEM_PROP_DEVICE_LOCAL_BIT,
            )?;
            let (stg_buf, stg_mem) = self.create_raw_buf(
                byte_len,
                VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                host_flags,
            )?;
            let mut stg_ptr: *mut c_void = std::ptr::null_mut();
            if (self.fns.map_mem)(self.dev, stg_mem, 0, byte_len, 0, &mut stg_ptr) != 0 {
                return Err("vkMapMemory u32 failed".into());
            }
            if !data.is_empty() {
                unsafe {
                    std::ptr::copy_nonoverlapping(data.as_ptr(), stg_ptr as *mut u32, data.len());
                }
                self.submit_copy(stg_buf, dev_buf, VkBufferCopy { src_offset: 0, dst_offset: 0, size: byte_len })?;
            }
            let id = self.next_buf_id;
            self.next_buf_id += 1;
            self.buffers.insert(id, SsboEntry { dev_buf, dev_mem, stg_buf, stg_mem, stg_ptr, byte_len, elem_count });
            Ok(id)
        }

        fn patch_u32_ssbo(&mut self, id: u64, offset_elems: usize, data: &[u32]) -> Result<f64, String> {
            let ent = self.buffers.get(&id).ok_or_else(|| format!("unknown u32 SSBO {}", id))?;
            if offset_elems + data.len() > ent.elem_count {
                return Err("patch_u32_ssbo out of bounds".into());
            }
            if data.is_empty() {
                return Ok(0.0);
            }
            unsafe {
                std::ptr::copy_nonoverlapping(data.as_ptr(), (ent.stg_ptr as *mut u32).add(offset_elems), data.len());
            }
            let byte_off = (offset_elems * 4) as u64;
            let byte_sz = (data.len() * 4) as u64;
            self.submit_copy(ent.stg_buf, ent.dev_buf, VkBufferCopy { src_offset: byte_off, dst_offset: byte_off, size: byte_sz })
        }

        fn patch_scattered_ssbo(&mut self, id: u64, pairs: &[(usize, f32)]) -> Result<f64, String> {
            let ent = self.buffers.get(&id).ok_or_else(|| format!("unknown SSBO {}", id))?;
            if pairs.is_empty() {
                return Ok(0.0);
            }
            let mut copies = Vec::with_capacity(pairs.len());
            for &(idx, val) in pairs {
                if idx >= ent.elem_count {
                    return Err(format!("patch_scattered index {} out of bounds {}", idx, ent.elem_count));
                }
                unsafe {
                    *(ent.stg_ptr as *mut f32).add(idx) = val;
                }
                let off = (idx * 4) as u64;
                copies.push(VkBufferCopy { src_offset: off, dst_offset: off, size: 4 });
            }
            let t0 = Instant::now();
            (self.fns.reset_cmdp)(self.dev, self.cmd_pool, 0);
            (self.fns.reset_fences)(self.dev, 1, &self.fence);
            let bi = VkCommandBufferBeginInfo {
                s_type: VK_STYPE_CMD_BUF_BEGIN_INFO, p_next: std::ptr::null(),
                flags: VK_CMD_BUF_USAGE_ONE_TIME_SUBMIT_BIT, p_inh: std::ptr::null(),
            };
            (self.fns.begin_cmd)(self.cmd_buf, &bi);
            (self.fns.cmd_copy)(self.cmd_buf, ent.stg_buf, ent.dev_buf, copies.len() as u32, copies.as_ptr());
            (self.fns.end_cmd)(self.cmd_buf);
            let si = VkSubmitInfo {
                s_type: VK_STYPE_SUBMIT_INFO, p_next: std::ptr::null(),
                wait_cnt: 0, p_wait: std::ptr::null(), p_wait_stage: std::ptr::null(),
                cmd_cnt: 1, p_cmds: &self.cmd_buf, sig_cnt: 0, p_sig: std::ptr::null(),
            };
            if (self.fns.q_submit)(self.queue, 1, &si, self.fence) != 0 {
                return Err("vkQueueSubmit scattered copy failed".into());
            }
            (self.fns.wait_fences)(self.dev, 1, &self.fence, 1, u64::MAX);
            Ok(t0.elapsed().as_secs_f64() * 1e6)
        }

        fn mpk_zero_copy_gpu_dma(&mut self, data: &[f32]) -> Result<MpkGpuDmaReport, String> {
            let gpu_name = self.gpus.first().cloned().unwrap_or_default();
            if !self.supports_mpk_dma {
                return Ok(MpkGpuDmaReport {
                    available: false, hw_mpk: false, pkey: -1,
                    elem_count: data.len(), byte_len: data.len() * 4,
                    dma_us: 0.0, exact_match: false, gpu_name,
                    reason: "device does not support MPK-sealed DMA".into(),
                });
            }
            let get_hp = self.get_host_ptr_props.unwrap();
            let raw_bytes = (data.len().max(1) * 4) as usize;
            let page_len = ((raw_bytes + 4095) / 4096) * 4096;
            let mut mpk_region = crate::runtime::mpk::MpkRealmRegion::allocate(page_len)?;
            let pkey_opt = mpk_region.pkey_id();
            let hw_mpk = pkey_opt.is_some();
            let pkey = pkey_opt.unwrap_or(-1);

            // Populate & pin MPK host page into Vulkan while owning realm has its PKRU open
            // (Linux get_user_pages checks PKRU at pin time!). The moment `with_access` returns,
            // hardware `wrpkru` SEALS the page against ALL other CPU realms while GPU DMA runs!
            let (imp_buf, imp_mem): (VkBuffer, VkDeviceMemory) = mpk_region.with_access(|buf| -> Result<(VkBuffer, VkDeviceMemory), String> {
                if !data.is_empty() {
                    unsafe {
                        std::ptr::copy_nonoverlapping(data.as_ptr() as *const u8, buf.as_mut_ptr(), data.len() * 4);
                    }
                }
                let host_ptr = buf.as_mut_ptr() as *mut c_void;
                let mut hprops = VkMemoryHostPointerPropertiesEXT {
                    s_type: VK_STYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT,
                    p_next: std::ptr::null_mut(),
                    memory_type_bits: 0,
                };
                let rc_hp = get_hp(self.dev, VK_EXT_MEM_HANDLE_HOST_ALLOC_BIT, host_ptr, &mut hprops);
                if rc_hp != 0 {
                    return Err(format!("vkGetMemoryHostPointerPropertiesEXT rc={}", rc_hp));
                }
                let ext_bci = VkExternalMemoryBufferCreateInfo {
                    s_type: VK_STYPE_EXTERNAL_MEMORY_BUFFER_CI,
                    p_next: std::ptr::null(),
                    handle_types: VK_EXT_MEM_HANDLE_HOST_ALLOC_BIT,
                };
                let bci = VkBufferCreateInfo {
                    s_type: VK_STYPE_BUFFER_CI,
                    p_next: &ext_bci as *const _ as *const c_void,
                    flags: 0,
                    size: page_len as u64,
                    usage: VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                    sharing_mode: 0, qf_cnt: 0, p_qfs: std::ptr::null(),
                };
                let mut imp_buf: VkBuffer = 0;
                if (self.fns.create_buf)(self.dev, &bci, std::ptr::null(), &mut imp_buf) != 0 {
                    return Err("vkCreateBuffer imported MPK failed".into());
                }
                let mut req = VkMemoryRequirements::default();
                (self.fns.get_buf_req)(self.dev, imp_buf, &mut req);
                let usable = req.memory_type_bits & hprops.memory_type_bits;
                let mt = (0..self.mem_props.memory_type_count)
                    .find(|&i| (usable & (1 << i)) != 0)
                    .ok_or("no matching imported MPK host memory type")?;
                let imp_info = VkImportMemoryHostPointerInfoEXT {
                    s_type: VK_STYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT,
                    p_next: std::ptr::null(),
                    handle_type: VK_EXT_MEM_HANDLE_HOST_ALLOC_BIT,
                    p_host_pointer: host_ptr,
                };
                let mut imp_mem: VkDeviceMemory = 0;
                let rc_am = (self.fns.alloc_mem)(self.dev, &VkMemoryAllocateInfo {
                    s_type: VK_STYPE_MEM_ALLOC_INFO,
                    p_next: &imp_info as *const _ as *const c_void,
                    allocation_size: req.size,
                    memory_type_index: mt,
                }, std::ptr::null(), &mut imp_mem);
                if rc_am != 0 {
                    (self.fns.destroy_buf)(self.dev, imp_buf, std::ptr::null());
                    return Err(format!("vkAllocateMemory imported MPK rc={}", rc_am));
                }
                (self.fns.bind_buf)(self.dev, imp_buf, imp_mem, 0);
                Ok((imp_buf, imp_mem))
            })?;

            // Page is NOW CPU-PKRU-SEALED (`wrpkru` restored)!
            // Execute GPU DMA reading directly from the CPU-SEALED host page with ZERO staging memcpy!
            let host_flags = VK_MEM_PROP_HOST_VISIBLE_BIT | VK_MEM_PROP_HOST_COHERENT_BIT;
            let (dst_buf, dst_mem) = self.create_raw_buf(page_len as u64, VK_BUFFER_USAGE_TRANSFER_DST_BIT, host_flags)?;
            let dma_us = self.submit_copy(imp_buf, dst_buf, VkBufferCopy { src_offset: 0, dst_offset: 0, size: page_len as u64 })?;

            let mut p_dst: *mut c_void = std::ptr::null_mut();
            let exact_match = if (self.fns.map_mem)(self.dev, dst_mem, 0, page_len as u64, 0, &mut p_dst) == 0 {
                let got = unsafe { std::slice::from_raw_parts(p_dst as *const f32, data.len()) };
                let ok = got.iter().zip(data.iter()).all(|(a, b)| (a - b).abs() < 1e-5);
                (self.fns.unmap_mem)(self.dev, dst_mem);
                ok
            } else {
                false
            };

            (self.fns.destroy_buf)(self.dev, imp_buf, std::ptr::null());
            (self.fns.free_mem)(self.dev, imp_mem, std::ptr::null());
            (self.fns.destroy_buf)(self.dev, dst_buf, std::ptr::null());
            (self.fns.free_mem)(self.dev, dst_mem, std::ptr::null());
            drop(mpk_region);

            Ok(MpkGpuDmaReport {
                available: true,
                hw_mpk,
                pkey,
                elem_count: data.len(),
                byte_len: data.len() * 4,
                dma_us,
                exact_match,
                gpu_name,
                reason: "VK_SUCCESS".into(),
            })
        }

        fn dispatch_compute_inner(&mut self, spv_bytes: &[u8], bindings: &[u64], groups_x: u32, indirect: bool) -> Result<f64, String> {
            if spv_bytes.len() < 20 || spv_bytes.len() % 4 != 0 {
                return Err("invalid SPIR-V byte length".into());
            }
            let key = (fnv64(spv_bytes), bindings.len());
            if !self.pipelines.contains_key(&key) {
                let words: Vec<u32> = spv_bytes
                    .chunks_exact(4)
                    .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
                    .collect();
                if words[0] != 0x0723_0203 {
                    return Err("invalid SPIR-V magic".into());
                }
                let sm_ci = VkShaderModuleCreateInfo {
                    s_type: VK_STYPE_SHADER_MODULE_CI, p_next: std::ptr::null(), flags: 0,
                    code_size: spv_bytes.len(), p_code: words.as_ptr(),
                };
                let mut sm: VkShaderModule = 0;
                let rc = (self.fns.create_sm)(self.dev, &sm_ci, std::ptr::null(), &mut sm);
                if rc != 0 || sm == 0 {
                    return Err(format!("vkCreateShaderModule failed rc={}", rc));
                }

                let dsl_bindings: Vec<VkDescriptorSetLayoutBinding> = (0..bindings.len())
                    .map(|i| VkDescriptorSetLayoutBinding {
                        binding: i as u32,
                        descriptor_type: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                        descriptor_count: 1,
                        stage_flags: VK_SHADER_STAGE_COMPUTE_BIT,
                        p_samplers: std::ptr::null(),
                    })
                    .collect();
                let dsl_ci = VkDescriptorSetLayoutCreateInfo {
                    s_type: VK_STYPE_DESC_SET_LAYOUT_CI, p_next: std::ptr::null(), flags: 0,
                    binding_count: dsl_bindings.len() as u32, p_bindings: dsl_bindings.as_ptr(),
                };
                let mut dsl: VkDescriptorSetLayout = 0;
                if (self.fns.create_dsl)(self.dev, &dsl_ci, std::ptr::null(), &mut dsl) != 0 {
                    (self.fns.destroy_sm)(self.dev, sm, std::ptr::null());
                    return Err("vkCreateDescriptorSetLayout failed".into());
                }
                let pl_ci = VkPipelineLayoutCreateInfo {
                    s_type: VK_STYPE_PIPELINE_LAYOUT_CI, p_next: std::ptr::null(), flags: 0,
                    set_layout_count: 1, p_set_layouts: &dsl, push_cnt: 0, p_push: std::ptr::null(),
                };
                let mut layout: VkPipelineLayout = 0;
                if (self.fns.create_pl)(self.dev, &pl_ci, std::ptr::null(), &mut layout) != 0 {
                    (self.fns.destroy_sm)(self.dev, sm, std::ptr::null());
                    return Err("vkCreatePipelineLayout failed".into());
                }
                let main_nm = CString::new("main").unwrap();
                let cp_ci = VkComputePipelineCreateInfo {
                    s_type: VK_STYPE_COMPUTE_PIPELINE_CI, p_next: std::ptr::null(), flags: 0,
                    stage: VkPipelineShaderStageCreateInfo {
                        s_type: VK_STYPE_PIPELINE_SHADER_STAGE_CI, p_next: std::ptr::null(), flags: 0,
                        stage: VK_SHADER_STAGE_COMPUTE_BIT, module: sm, p_name: main_nm.as_ptr(), p_spec: std::ptr::null(),
                    },
                    layout, base_pipeline: 0, base_index: -1,
                };
                let mut pipeline: VkPipeline = 0;
                let rc_p = (self.fns.create_cp)(self.dev, 0, 1, &cp_ci, std::ptr::null(), &mut pipeline);
                (self.fns.destroy_sm)(self.dev, sm, std::ptr::null());
                if rc_p != 0 || pipeline == 0 {
                    return Err(format!("vkCreateComputePipelines failed rc={}", rc_p));
                }
                self.pipelines.insert(key, CachedPipeline { dsl, layout, pipeline });
            }

            let cp = self.pipelines.get(&key).unwrap();
            let mut buf_infos = Vec::with_capacity(bindings.len());
            for &bid in bindings {
                let ent = self.buffers.get(&bid).ok_or_else(|| format!("unknown SSBO handle {}", bid))?;
                buf_infos.push(VkDescriptorBufferInfo { buffer: ent.dev_buf, offset: 0, range: ent.byte_len });
            }

            let dsa = VkDescriptorSetAllocateInfo {
                s_type: VK_STYPE_DESC_SET_ALLOC_INFO, p_next: std::ptr::null(),
                pool: self.desc_pool, set_count: 1, p_set_layouts: &cp.dsl,
            };
            let mut ds: VkDescriptorSet = 0;
            if (self.fns.alloc_ds)(self.dev, &dsa, &mut ds) != 0 {
                return Err("vkAllocateDescriptorSets failed".into());
            }
            let writes: Vec<VkWriteDescriptorSet> = buf_infos
                .iter()
                .enumerate()
                .map(|(i, bi)| VkWriteDescriptorSet {
                    s_type: VK_STYPE_WRITE_DESC_SET, p_next: std::ptr::null(),
                    dst_set: ds, dst_binding: i as u32, dst_array_elem: 0, desc_count: 1,
                    desc_type: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                    p_img: std::ptr::null(), p_buf: bi as *const VkDescriptorBufferInfo, p_texel: std::ptr::null(),
                })
                .collect();
            (self.fns.update_ds)(self.dev, writes.len() as u32, writes.as_ptr(), 0, std::ptr::null());

            let t0 = Instant::now();
            (self.fns.reset_cmdp)(self.dev, self.cmd_pool, 0);
            (self.fns.reset_fences)(self.dev, 1, &self.fence);
            let bi = VkCommandBufferBeginInfo {
                s_type: VK_STYPE_CMD_BUF_BEGIN_INFO, p_next: std::ptr::null(),
                flags: VK_CMD_BUF_USAGE_ONE_TIME_SUBMIT_BIT, p_inh: std::ptr::null(),
            };
            (self.fns.begin_cmd)(self.cmd_buf, &bi);
            let bar = VkMemoryBarrier {
                s_type: VK_STYPE_MEMORY_BARRIER, p_next: std::ptr::null(),
                src_access: VK_ACCESS_TRANSFER_WRITE_BIT, dst_access: VK_ACCESS_SHADER_READ_BIT,
            };
            (self.fns.cmd_barrier)(
                self.cmd_buf,
                VK_PIPELINE_STAGE_TRANSFER_BIT,
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                0, 1, &bar, 0, std::ptr::null(), 0, std::ptr::null(),
            );
            (self.fns.cmd_bind_pipe)(self.cmd_buf, VK_PIPELINE_BIND_POINT_COMPUTE, cp.pipeline);
            (self.fns.cmd_bind_ds)(self.cmd_buf, VK_PIPELINE_BIND_POINT_COMPUTE, cp.layout, 0, 1, &ds, 0, std::ptr::null());
            if indirect {
                unsafe {
                    *(self.ind_ptr as *mut VkDispatchIndirectCommand) = VkDispatchIndirectCommand {
                        x: groups_x.max(1), y: 1, z: 1,
                    };
                }
                let bar_ind = VkMemoryBarrier {
                    s_type: VK_STYPE_MEMORY_BARRIER, p_next: std::ptr::null(),
                    src_access: VK_ACCESS_TRANSFER_WRITE_BIT,
                    dst_access: VK_ACCESS_INDIRECT_COMMAND_READ_BIT,
                };
                (self.fns.cmd_barrier)(
                    self.cmd_buf,
                    VK_PIPELINE_STAGE_TRANSFER_BIT,
                    VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT,
                    0, 1, &bar_ind, 0, std::ptr::null(), 0, std::ptr::null(),
                );
                (self.fns.cmd_dispatch_indirect)(self.cmd_buf, self.ind_buf, 0);
            } else {
                (self.fns.cmd_dispatch)(self.cmd_buf, groups_x.max(1), 1, 1);
            }
            let bar2 = VkMemoryBarrier {
                s_type: VK_STYPE_MEMORY_BARRIER, p_next: std::ptr::null(),
                src_access: VK_ACCESS_SHADER_WRITE_BIT, dst_access: VK_ACCESS_TRANSFER_READ_BIT,
            };
            (self.fns.cmd_barrier)(
                self.cmd_buf,
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                VK_PIPELINE_STAGE_TRANSFER_BIT,
                0, 1, &bar2, 0, std::ptr::null(), 0, std::ptr::null(),
            );
            (self.fns.end_cmd)(self.cmd_buf);
            let si = VkSubmitInfo {
                s_type: VK_STYPE_SUBMIT_INFO, p_next: std::ptr::null(),
                wait_cnt: 0, p_wait: std::ptr::null(), p_wait_stage: std::ptr::null(),
                cmd_cnt: 1, p_cmds: &self.cmd_buf, sig_cnt: 0, p_sig: std::ptr::null(),
            };
            let rc_q = (self.fns.q_submit)(self.queue, 1, &si, self.fence);
            if rc_q == 0 {
                (self.fns.wait_fences)(self.dev, 1, &self.fence, 1, u64::MAX);
            }
            let elapsed_us = t0.elapsed().as_secs_f64() * 1e6;
            (self.fns.free_ds)(self.dev, self.desc_pool, 1, &ds);
            if rc_q != 0 {
                return Err(format!("vkQueueSubmit compute failed rc={}", rc_q));
            }
            Ok(elapsed_us)
        }

        fn dispatch_compute(&mut self, spv_bytes: &[u8], bindings: &[u64], groups_x: u32) -> Result<f64, String> {
            self.dispatch_compute_inner(spv_bytes, bindings, groups_x, false)
        }

        fn dispatch_indirect(&mut self, spv_bytes: &[u8], bindings: &[u64], groups_x: u32) -> Result<f64, String> {
            self.dispatch_compute_inner(spv_bytes, bindings, groups_x, true)
        }
        fn ensure_pipeline(&mut self, spv_bytes: &[u8], n_bindings: usize) -> Result<(u64, usize), String> {
            if spv_bytes.len() < 20 || spv_bytes.len() % 4 != 0 {
                return Err("invalid SPIR-V byte length".into());
            }
            let key = (fnv64(spv_bytes), n_bindings);
            if !self.pipelines.contains_key(&key) {
                let words: Vec<u32> = spv_bytes
                    .chunks_exact(4)
                    .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
                    .collect();
                if words[0] != 0x0723_0203 {
                    return Err("invalid SPIR-V magic".into());
                }
                let sm_ci = VkShaderModuleCreateInfo {
                    s_type: VK_STYPE_SHADER_MODULE_CI, p_next: std::ptr::null(), flags: 0,
                    code_size: spv_bytes.len(), p_code: words.as_ptr(),
                };
                let mut sm: VkShaderModule = 0;
                let rc = (self.fns.create_sm)(self.dev, &sm_ci, std::ptr::null(), &mut sm);
                if rc != 0 || sm == 0 {
                    return Err(format!("vkCreateShaderModule failed rc={}", rc));
                }
                let dsl_bindings: Vec<VkDescriptorSetLayoutBinding> = (0..n_bindings)
                    .map(|i| VkDescriptorSetLayoutBinding {
                        binding: i as u32,
                        descriptor_type: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                        descriptor_count: 1,
                        stage_flags: VK_SHADER_STAGE_COMPUTE_BIT,
                        p_samplers: std::ptr::null(),
                    })
                    .collect();
                let dsl_ci = VkDescriptorSetLayoutCreateInfo {
                    s_type: VK_STYPE_DESC_SET_LAYOUT_CI, p_next: std::ptr::null(), flags: 0,
                    binding_count: dsl_bindings.len() as u32, p_bindings: dsl_bindings.as_ptr(),
                };
                let mut dsl: VkDescriptorSetLayout = 0;
                if (self.fns.create_dsl)(self.dev, &dsl_ci, std::ptr::null(), &mut dsl) != 0 {
                    (self.fns.destroy_sm)(self.dev, sm, std::ptr::null());
                    return Err("vkCreateDescriptorSetLayout failed".into());
                }
                let pl_ci = VkPipelineLayoutCreateInfo {
                    s_type: VK_STYPE_PIPELINE_LAYOUT_CI, p_next: std::ptr::null(), flags: 0,
                    set_layout_count: 1, p_set_layouts: &dsl, push_cnt: 0, p_push: std::ptr::null(),
                };
                let mut layout: VkPipelineLayout = 0;
                if (self.fns.create_pl)(self.dev, &pl_ci, std::ptr::null(), &mut layout) != 0 {
                    (self.fns.destroy_sm)(self.dev, sm, std::ptr::null());
                    return Err("vkCreatePipelineLayout failed".into());
                }
                let main_nm = CString::new("main").unwrap();
                let cp_ci = VkComputePipelineCreateInfo {
                    s_type: VK_STYPE_COMPUTE_PIPELINE_CI, p_next: std::ptr::null(), flags: 0,
                    stage: VkPipelineShaderStageCreateInfo {
                        s_type: VK_STYPE_PIPELINE_SHADER_STAGE_CI, p_next: std::ptr::null(), flags: 0,
                        stage: VK_SHADER_STAGE_COMPUTE_BIT, module: sm, p_name: main_nm.as_ptr(), p_spec: std::ptr::null(),
                    },
                    layout, base_pipeline: 0, base_index: -1,
                };
                let mut pipeline: VkPipeline = 0;
                let rc_p = (self.fns.create_cp)(self.dev, 0, 1, &cp_ci, std::ptr::null(), &mut pipeline);
                (self.fns.destroy_sm)(self.dev, sm, std::ptr::null());
                if rc_p != 0 || pipeline == 0 {
                    return Err(format!("vkCreateComputePipelines failed rc={}", rc_p));
                }
                self.pipelines.insert(key, CachedPipeline { dsl, layout, pipeline });
            }
            Ok(key)
        }

        /// Frontier 26: Record `repeats` iterations of a multi-shader compute DAG
        /// separated by `vkCmdPipelineBarrier` into ONE single VkCommandBuffer
        /// and submit ONCE with ONE single fence wait!
        fn dispatch_graph(&mut self, steps: &[(Vec<u8>, Vec<u64>, u32)], repeats: u32) -> Result<f64, String> {
            if steps.is_empty() || repeats == 0 {
                return Ok(0.0);
            }
            // Validate the entire graph before acquiring any descriptor sets.
            // A failure late in the graph must leave the shared pool usable.
            let mut prepared = Vec::with_capacity(steps.len());
            let mut plan = GraphBindings::default();
            for (spv_bytes, bindings, groups_x) in steps {
                let key = self.ensure_pipeline(spv_bytes, bindings.len())?;
                let cp = self.pipelines.get(&key).unwrap();
                let slot = plan.slot(cp.dsl, bindings)?;
                prepared.push((cp.pipeline, cp.layout, slot, (*groups_x).max(1)));
            }
            for ids in &plan.buffers {
                for id in *ids {
                    if !self.buffers.contains_key(id) {
                        return Err(format!("unknown SSBO handle {}", id));
                    }
                }
            }
            let count = u32::try_from(plan.layouts.len()).map_err(|_| "too many graph sets")?;
            let temporary = count > POOL_SETS || plan.descriptors > POOL_BUFFERS;
            let mut pool = self.desc_pool;
            if temporary {
                let size = VkDescriptorPoolSize {
                    typ: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                    descriptor_count: plan.descriptors.max(1),
                };
                let info = VkDescriptorPoolCreateInfo {
                    s_type: VK_STYPE_DESC_POOL_CI, p_next: std::ptr::null(), flags: 0,
                    max_sets: count, pool_size_count: 1, p_pool_sizes: &size,
                };
                let rc = (self.fns.create_dp)(self.dev, &info, std::ptr::null(), &mut pool);
                if rc != 0 {
                    return Err(format!("vkCreateDescriptorPool graph failed rc={}", rc));
                }
            }
            let dsa = VkDescriptorSetAllocateInfo {
                s_type: VK_STYPE_DESC_SET_ALLOC_INFO, p_next: std::ptr::null(),
                pool, set_count: count, p_set_layouts: plan.layouts.as_ptr(),
            };
            let mut alloc_sets = vec![0; plan.layouts.len()];
            let rc = (self.fns.alloc_ds)(self.dev, &dsa, alloc_sets.as_mut_ptr());
            if rc != 0 {
                if temporary {
                    (self.fns.destroy_dp)(self.dev, pool, std::ptr::null());
                }
                return Err(format!(
                    "vkAllocateDescriptorSets graph failed rc={} sets={} buffers={}",
                    rc, count, plan.descriptors
                ));
            }
            for (&ds, ids) in alloc_sets.iter().zip(plan.buffers) {
                let buf_infos: Vec<_> = ids.iter().map(|id| {
                    let ent = &self.buffers[id];
                    VkDescriptorBufferInfo { buffer: ent.dev_buf, offset: 0, range: ent.byte_len }
                }).collect();
                let writes: Vec<VkWriteDescriptorSet> = buf_infos
                    .iter()
                    .enumerate()
                    .map(|(i, bi)| VkWriteDescriptorSet {
                        s_type: VK_STYPE_WRITE_DESC_SET, p_next: std::ptr::null(),
                        dst_set: ds, dst_binding: i as u32, dst_array_elem: 0, desc_count: 1,
                        desc_type: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                        p_img: std::ptr::null(), p_buf: bi as *const VkDescriptorBufferInfo, p_texel: std::ptr::null(),
                    })
                    .collect();
                (self.fns.update_ds)(self.dev, writes.len() as u32, writes.as_ptr(), 0, std::ptr::null());
            }

            let t0 = Instant::now();
            (self.fns.reset_cmdp)(self.dev, self.cmd_pool, 0);
            (self.fns.reset_fences)(self.dev, 1, &self.fence);
            let bi = VkCommandBufferBeginInfo {
                s_type: VK_STYPE_CMD_BUF_BEGIN_INFO, p_next: std::ptr::null(),
                flags: VK_CMD_BUF_USAGE_ONE_TIME_SUBMIT_BIT, p_inh: std::ptr::null(),
            };
            (self.fns.begin_cmd)(self.cmd_buf, &bi);
            let bar_in = VkMemoryBarrier {
                s_type: VK_STYPE_MEMORY_BARRIER, p_next: std::ptr::null(),
                src_access: VK_ACCESS_TRANSFER_WRITE_BIT,
                dst_access: VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT,
            };
            (self.fns.cmd_barrier)(
                self.cmd_buf,
                VK_PIPELINE_STAGE_TRANSFER_BIT,
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                0, 1, &bar_in, 0, std::ptr::null(), 0, std::ptr::null(),
            );
            let bar_mid = VkMemoryBarrier {
                s_type: VK_STYPE_MEMORY_BARRIER, p_next: std::ptr::null(),
                src_access: VK_ACCESS_SHADER_WRITE_BIT,
                dst_access: VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT,
            };
            for _ in 0..repeats {
                for &(pipe, layout, slot, gx) in &prepared {
                    let ds = alloc_sets[slot];
                    (self.fns.cmd_bind_pipe)(self.cmd_buf, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
                    (self.fns.cmd_bind_ds)(self.cmd_buf, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &ds, 0, std::ptr::null());
                    (self.fns.cmd_dispatch)(self.cmd_buf, gx, 1, 1);
                    (self.fns.cmd_barrier)(
                        self.cmd_buf,
                        VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                        VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                        0, 1, &bar_mid, 0, std::ptr::null(), 0, std::ptr::null(),
                    );
                }
            }
            let bar_out = VkMemoryBarrier {
                s_type: VK_STYPE_MEMORY_BARRIER, p_next: std::ptr::null(),
                src_access: VK_ACCESS_SHADER_WRITE_BIT,
                dst_access: VK_ACCESS_TRANSFER_READ_BIT,
            };
            (self.fns.cmd_barrier)(
                self.cmd_buf,
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                VK_PIPELINE_STAGE_TRANSFER_BIT,
                0, 1, &bar_out, 0, std::ptr::null(), 0, std::ptr::null(),
            );
            (self.fns.end_cmd)(self.cmd_buf);
            let si = VkSubmitInfo {
                s_type: VK_STYPE_SUBMIT_INFO, p_next: std::ptr::null(),
                wait_cnt: 0, p_wait: std::ptr::null(), p_wait_stage: std::ptr::null(),
                cmd_cnt: 1, p_cmds: &self.cmd_buf, sig_cnt: 0, p_sig: std::ptr::null(),
            };
            let rc_q = (self.fns.q_submit)(self.queue, 1, &si, self.fence);
            if rc_q == 0 {
                (self.fns.wait_fences)(self.dev, 1, &self.fence, 1, u64::MAX);
            }
            let elapsed_us = t0.elapsed().as_secs_f64() * 1e6;
            if temporary {
                (self.fns.destroy_dp)(self.dev, pool, std::ptr::null());
            } else {
                (self.fns.free_ds)(self.dev, pool, count, alloc_sets.as_ptr());
            }
            if rc_q != 0 {
                return Err(format!("vkQueueSubmit graph failed rc={}", rc_q));
            }
            Ok(elapsed_us)
        }

    }

    static ENGINE: OnceLock<Mutex<Result<VkEngine, String>>> = OnceLock::new();

    fn with_engine<R, F: FnOnce(&mut VkEngine) -> Result<R, String>>(f: F) -> Result<R, String> {
        let cell = ENGINE.get_or_init(|| Mutex::new(VkEngine::init()));
        let mut guard = cell.lock().unwrap();
        match guard.as_mut() {
            Ok(eng) => f(eng),
            Err(e) => Err(e.clone()),
        }
    }

    pub fn compile_spirv_shader(spv_bytes: &[u8]) -> Result<VulkanCompileReport, String> {
        let rss_before = read_vm_rss_mb();
        if spv_bytes.len() < 20 || spv_bytes.len() % 4 != 0 {
            return Err(format!("invalid SPIR-V byte length {}", spv_bytes.len()));
        }
        let words: Vec<u32> = spv_bytes
            .chunks_exact(4)
            .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
            .collect();
        if words[0] != 0x0723_0203 {
            return Err(format!("invalid SPIR-V magic 0x{:08x}", words[0]));
        }
        match with_engine(|eng| {
            let t0 = Instant::now();
            let sm_ci = VkShaderModuleCreateInfo {
                s_type: VK_STYPE_SHADER_MODULE_CI, p_next: std::ptr::null(), flags: 0,
                code_size: spv_bytes.len(), p_code: words.as_ptr(),
            };
            let mut sm: VkShaderModule = 0;
            let rc = (eng.fns.create_sm)(eng.dev, &sm_ci, std::ptr::null(), &mut sm);
            let compile_us = t0.elapsed().as_secs_f64() * 1e6;
            let shader_ok = rc == 0 && sm != 0;
            if sm != 0 {
                (eng.fns.destroy_sm)(eng.dev, sm, std::ptr::null());
            }
            let rss_after = read_vm_rss_mb();
            Ok(VulkanCompileReport {
                available: true,
                valid_spirv: true,
                shader_ok,
                byte_len: spv_bytes.len(),
                word_count: words.len(),
                gpus: eng.gpus.clone(),
                compile_us,
                rss_before_mb: rss_before,
                rss_after_mb: rss_after,
                lib_path: eng.lib_path.clone(),
                reason: if shader_ok { "VK_SUCCESS".into() } else { format!("rc={}", rc) },
            })
        }) {
            Ok(rep) => Ok(rep),
            Err(reason) => Ok(VulkanCompileReport {
                available: false,
                valid_spirv: true,
                shader_ok: false,
                byte_len: spv_bytes.len(),
                word_count: words.len(),
                gpus: Vec::new(),
                compile_us: 0.0,
                rss_before_mb: rss_before,
                rss_after_mb: read_vm_rss_mb(),
                lib_path: String::new(),
                reason,
            }),
        }
    }

    pub fn alloc_ssbo(data: &[f32]) -> Result<u64, String> {
        with_engine(|eng| eng.alloc_ssbo(data))
    }
    pub fn alloc_u32_ssbo(data: &[u32]) -> Result<u64, String> {
        with_engine(|eng| eng.alloc_u32_ssbo(data))
    }
    pub fn alloc_i32_ssbo(data: &[i32]) -> Result<u64, String> {
        with_engine(|eng| eng.alloc_i32_ssbo(data))
    }
    pub fn patch_i32_ssbo(id: u64, offset_elems: usize, data: &[i32]) -> Result<f64, String> {
        with_engine(|eng| eng.patch_i32_ssbo(id, offset_elems, data))
    }
    pub fn read_i32_ssbo(id: u64, offset_elems: usize, count: usize) -> Result<Vec<i32>, String> {
        with_engine(|eng| eng.read_i32_ssbo(id, offset_elems, count))
    }
    pub fn alloc_mpk_ring(elem_cap: usize) -> Result<(u64, i32, bool), String> {
        with_engine(|eng| eng.alloc_mpk_ring(elem_cap))
    }
    pub fn write_and_dma_mpk_ring(id: u64, data: &[f32]) -> Result<(f64, bool), String> {
        with_engine(|eng| eng.write_and_dma_mpk_ring(id, data))
    }
    pub fn free_mpk_ring(id: u64) -> Result<(), String> {
        with_engine(|eng| eng.free_mpk_ring(id))
    }
    pub fn patch_u32_ssbo(id: u64, offset_elems: usize, data: &[u32]) -> Result<f64, String> {
        with_engine(|eng| eng.patch_u32_ssbo(id, offset_elems, data))
    }
    pub fn patch_scattered_ssbo(id: u64, pairs: &[(usize, f32)]) -> Result<f64, String> {
        with_engine(|eng| eng.patch_scattered_ssbo(id, pairs))
    }
    pub fn dispatch_indirect(spv_bytes: &[u8], bindings: &[u64], groups_x: u32) -> Result<f64, String> {
        with_engine(|eng| eng.dispatch_indirect(spv_bytes, bindings, groups_x))
    }

    pub fn dispatch_graph(steps: &[(Vec<u8>, Vec<u64>, u32)], repeats: u32) -> Result<f64, String> {
        with_engine(|eng| eng.dispatch_graph(steps, repeats))
    }
    pub fn mpk_zero_copy_gpu_dma(data: &[f32]) -> Result<MpkGpuDmaReport, String> {
        match with_engine(|eng| eng.mpk_zero_copy_gpu_dma(data)) {
            Ok(r) => Ok(r),
            Err(reason) => Ok(MpkGpuDmaReport {
                available: false, hw_mpk: false, pkey: -1,
                elem_count: data.len(), byte_len: data.len() * 4,
                dma_us: 0.0, exact_match: false, gpu_name: String::new(), reason,
            }),
        }
    }
    pub fn patch_ssbo(id: u64, offset_elems: usize, data: &[f32]) -> Result<f64, String> {
        with_engine(|eng| eng.patch_ssbo(id, offset_elems, data))
    }
    pub fn dispatch_compute(spv_bytes: &[u8], bindings: &[u64], groups_x: u32) -> Result<f64, String> {
        with_engine(|eng| eng.dispatch_compute(spv_bytes, bindings, groups_x))
    }
    pub fn read_ssbo(id: u64, offset_elems: usize, count: usize) -> Result<Vec<f32>, String> {
        with_engine(|eng| eng.read_ssbo(id, offset_elems, count))
    }
    pub fn read_ssbo_into_slice(id: u64, offset_elems: usize, dst: &mut [f32]) -> Result<f64, String> {
        with_engine(|eng| eng.read_ssbo_into_slice(id, offset_elems, dst))
    }
    pub fn read_u32_ssbo_into_slice(id: u64, offset_elems: usize, dst: &mut [u32]) -> Result<f64, String> {
        with_engine(|eng| eng.read_u32_ssbo_into_slice(id, offset_elems, dst))
    }
    pub fn free_ssbo(id: u64) -> Result<(), String> {
        with_engine(|eng| eng.free_ssbo(id))
    }
    pub fn gpu_info() -> (Vec<String>, bool) {
        with_engine(|eng| Ok((eng.gpus.clone(), eng.supports_mpk_dma))).unwrap_or_default()
    }
}

pub fn compile_spirv_shader(spv_bytes: &[u8]) -> Result<VulkanCompileReport, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    {
        linux_vk::compile_spirv_shader(spv_bytes)
    }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    {
        if spv_bytes.len() < 20 || spv_bytes.len() % 4 != 0 {
            return Err("invalid SPIR-V byte length".into());
        }
        Ok(VulkanCompileReport {
            available: false, valid_spirv: true, shader_ok: false,
            byte_len: spv_bytes.len(), word_count: spv_bytes.len() / 4,
            gpus: Vec::new(), compile_us: 0.0, rss_before_mb: 0.0, rss_after_mb: 0.0,
            lib_path: String::new(), reason: "unsupported platform".into(),
        })
    }
}

pub fn alloc_ssbo(data: &[f32]) -> Result<u64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::alloc_ssbo(data) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = data; Err("Vulkan compute unavailable on this platform".into()) }
}

pub fn patch_ssbo(id: u64, offset_elems: usize, data: &[f32]) -> Result<f64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::patch_ssbo(id, offset_elems, data) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (id, offset_elems, data); Err("Vulkan compute unavailable on this platform".into()) }
}

pub fn dispatch_compute(spv_bytes: &[u8], bindings: &[u64], groups_x: u32) -> Result<f64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::dispatch_compute(spv_bytes, bindings, groups_x) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (spv_bytes, bindings, groups_x); Err("Vulkan compute unavailable on this platform".into()) }
}

pub fn read_ssbo(id: u64, offset_elems: usize, count: usize) -> Result<Vec<f32>, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::read_ssbo(id, offset_elems, count) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (id, offset_elems, count); Err("Vulkan compute unavailable on this platform".into()) }
}

pub fn free_ssbo(id: u64) -> Result<(), String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::free_ssbo(id) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = id; Ok(()) }
}

pub fn gpu_info() -> (Vec<String>, bool) {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::gpu_info() }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { (Vec::new(), false) }
}

pub fn alloc_u32_ssbo(data: &[u32]) -> Result<u64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::alloc_u32_ssbo(data) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = data; Err("Vulkan compute unavailable".into()) }
}

pub fn patch_u32_ssbo(id: u64, offset_elems: usize, data: &[u32]) -> Result<f64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::patch_u32_ssbo(id, offset_elems, data) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (id, offset_elems, data); Err("Vulkan compute unavailable".into()) }
}

pub fn patch_scattered_ssbo(id: u64, pairs: &[(usize, f32)]) -> Result<f64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::patch_scattered_ssbo(id, pairs) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (id, pairs); Err("Vulkan compute unavailable".into()) }
}

pub fn dispatch_indirect(spv_bytes: &[u8], bindings: &[u64], groups_x: u32) -> Result<f64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::dispatch_indirect(spv_bytes, bindings, groups_x) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (spv_bytes, bindings, groups_x); Err("Vulkan compute unavailable".into()) }
}

pub fn mpk_zero_copy_gpu_dma(data: &[f32]) -> Result<MpkGpuDmaReport, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::mpk_zero_copy_gpu_dma(data) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    {
        Ok(MpkGpuDmaReport {
            available: false, hw_mpk: false, pkey: -1,
            elem_count: data.len(), byte_len: data.len() * 4,
            dma_us: 0.0, exact_match: false, gpu_name: String::new(),
            reason: "unsupported platform".into(),
        })
    }
}

pub fn alloc_i32_ssbo(data: &[i32]) -> Result<u64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::alloc_i32_ssbo(data) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = data; Err("Vulkan compute unavailable".into()) }
}

pub fn patch_i32_ssbo(id: u64, offset_elems: usize, data: &[i32]) -> Result<f64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::patch_i32_ssbo(id, offset_elems, data) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (id, offset_elems, data); Err("Vulkan compute unavailable".into()) }
}

pub fn read_i32_ssbo(id: u64, offset_elems: usize, count: usize) -> Result<Vec<i32>, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::read_i32_ssbo(id, offset_elems, count) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (id, offset_elems, count); Err("Vulkan compute unavailable".into()) }
}

pub fn alloc_mpk_ring(elem_cap: usize) -> Result<(u64, i32, bool), String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::alloc_mpk_ring(elem_cap) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = elem_cap; Err("Vulkan MPK ring unavailable".into()) }
}

pub fn write_and_dma_mpk_ring(id: u64, data: &[f32]) -> Result<(f64, bool), String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::write_and_dma_mpk_ring(id, data) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (id, data); Err("Vulkan MPK ring unavailable".into()) }
}

pub fn free_mpk_ring(id: u64) -> Result<(), String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::free_mpk_ring(id) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = id; Ok(()) }
}

pub fn dispatch_graph(steps: &[(Vec<u8>, Vec<u64>, u32)], repeats: u32) -> Result<f64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::dispatch_graph(steps, repeats) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (steps, repeats); Err("Vulkan compute unavailable".into()) }
}

/// Frontier 30: Zero-boxing Vulkan SSBO allocation directly from an unboxed `ec.buf` f32 handle!
pub fn alloc_ssbo_from_buf(buf_id: u64) -> Result<u64, String> {
    crate::runtime::typed_buf::with_f32_slice(buf_id, |slice| alloc_ssbo(slice))
}

/// Frontier 30: Zero-boxing Vulkan SSBO patch directly from an unboxed `ec.buf` f32 handle!
pub fn patch_ssbo_from_buf(ssbo_id: u64, offset_elems: usize, buf_id: u64) -> Result<f64, String> {
    crate::runtime::typed_buf::with_f32_slice(buf_id, |slice| patch_ssbo(ssbo_id, offset_elems, slice))
}

/// Frontier 30: Zero-boxing Vulkan SSBO readback directly into an unboxed `ec.buf` f32 handle!
pub fn read_ssbo_to_buf(ssbo_id: u64, offset_elems: usize, buf_id: u64, count: usize) -> Result<f64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    {
        crate::runtime::typed_buf::with_f32_slice_mut(buf_id, |dst| {
            let n = count.min(dst.len());
            linux_vk::read_ssbo_into_slice(ssbo_id, offset_elems, &mut dst[..n])
        })
    }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (ssbo_id, offset_elems, buf_id, count); Err("Vulkan compute unavailable".into()) }
}

/// Zero-boxing Vulkan u32 SSBO readback directly into a caller-provided pixel slice (e.g. `Framebuffer.pixels`).
pub fn read_u32_ssbo_into_slice(ssbo_id: u64, offset_elems: usize, dst: &mut [u32]) -> Result<f64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    {
        linux_vk::read_u32_ssbo_into_slice(ssbo_id, offset_elems, dst)
    }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (ssbo_id, offset_elems, dst); Err("Vulkan compute unavailable".into()) }
}

/// Read `dst.len()` f32 elements of an SSBO straight into a caller slice (no boxing).
pub fn read_ssbo_into(id: u64, offset_elems: usize, dst: &mut [f32]) -> Result<f64, String> {
    #[cfg(all(target_os = "linux", not(target_arch = "wasm32")))]
    { linux_vk::read_ssbo_into_slice(id, offset_elems, dst) }
    #[cfg(not(all(target_os = "linux", not(target_arch = "wasm32"))))]
    { let _ = (id, offset_elems, dst); Err("Vulkan compute unavailable on this platform".into()) }
}
