//! Frontier 5 Silicon Probe: Zero-Crate Lazy `dlopen("libvulkan.so.1")` Probe
//! Compiling the EXACT 204-byte SPIR-V 1.3 Binary Emitted by Pure-Enchant `ec.spirv`!
//!
//! Measures:
//!   1. Exact VmRSS BEFORE dlopen (proving 0 MB startup GPU tax!)
//!   2. Real physical GPU(s) / Vulkan ICDs discovered on this workstation
//!   3. Real `vkCreateShaderModule` compilation of Enchant's pure-`.ec` SPIR-V binary!
//!   4. Exact VmRSS AFTER Vulkan driver init (justifying our >4 MB crossover heuristic!)

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::time::Instant;

const RTLD_NOW: c_int = 2;
const VK_STRUCTURE_TYPE_APPLICATION_INFO: u32 = 0;
const VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO: u32 = 1;
const VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO: u32 = 2;
const VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO: u32 = 3;
const VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO: u32 = 16;

extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    fn dlclose(handle: *mut c_void) -> c_int;
}

type VkInstance = *mut c_void;
type VkPhysicalDevice = *mut c_void;
type VkDevice = *mut c_void;
type VkShaderModule = u64;

#[repr(C)]
struct VkApplicationInfo {
    s_type: u32,
    p_next: *const c_void,
    p_application_name: *const c_char,
    application_version: u32,
    p_engine_name: *const c_char,
    engine_version: u32,
    api_version: u32,
}

#[repr(C)]
struct VkInstanceCreateInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
    p_application_info: *const VkApplicationInfo,
    enabled_layer_count: u32,
    pp_enabled_layer_names: *const *const c_char,
    enabled_extension_count: u32,
    pp_enabled_extension_names: *const *const c_char,
}

#[repr(C)]
struct VkDeviceQueueCreateInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
    queue_family_index: u32,
    queue_count: u32,
    p_queue_priorities: *const f32,
}

#[repr(C)]
struct VkDeviceCreateInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
    queue_create_info_count: u32,
    p_queue_create_infos: *const VkDeviceQueueCreateInfo,
    enabled_layer_count: u32,
    pp_enabled_layer_names: *const *const c_char,
    enabled_extension_count: u32,
    pp_enabled_extension_names: *const *const c_char,
    p_enabled_features: *const c_void,
}

#[repr(C)]
struct VkShaderModuleCreateInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
    code_size: usize,
    p_code: *const u32,
}

#[repr(C)]
struct VkPhysicalDeviceProperties {
    api_version: u32,
    driver_version: u32,
    vendor_id: u32,
    device_id: u32,
    device_type: u32,
    device_name: [c_char; 256],
    pipeline_cache_uuid: [u8; 16],
    _rest: [u8; 1024], // generous tail padding for VkPhysicalDeviceLimits + SparseProperties
}

fn read_vm_rss_mb() -> f64 {
    if let Ok(s) = std::fs::read_to_string("/proc/self/status") {
        for line in s.lines() {
            if let Some(rest) = line.strip_prefix("VmRSS:") {
                if let Some(kb) = rest.split_whitespace().next().and_then(|v| v.parse::<f64>().ok()) {
                    return kb / 1024.0;
                }
            }
        }
    }
    0.0
}

fn load_sym<T>(handle: *mut c_void, name: &str) -> T {
    let c = CString::new(name).unwrap();
    let p = unsafe { dlsym(handle, c.as_ptr()) };
    assert!(!p.is_null(), "missing Vulkan symbol: {}", name);
    unsafe { std::mem::transmute_copy(&p) }
}

fn open_vulkan_lib() -> Option<(*mut c_void, String)> {
    let mut candidates = vec!["libvulkan.so.1".to_string(), "/usr/lib/libvulkan.so.1".to_string()];
    if let Ok(extra) = std::env::var("VULKAN_LIB_PATH") {
        candidates.insert(0, extra);
    }
    for path in candidates {
        let c = CString::new(path.as_str()).unwrap();
        let h = unsafe { dlopen(c.as_ptr(), RTLD_NOW) };
        if !h.is_null() {
            return Some((h, path));
        }
    }
    None
}

fn main() {
    let rss_before = read_vm_rss_mb();
    let spv_path = std::env::args()
        .nth(1)
        .unwrap_or_else(|| "research/enchant-next/prototypes-next/kernel.spv".to_string());
    let spv_bytes = std::fs::read(&spv_path).expect("read pure-Enchant kernel.spv");
    assert_eq!(spv_bytes.len() % 4, 0, "SPIR-V byte length must be 4-byte aligned");
    let words: Vec<u32> = spv_bytes
        .chunks_exact(4)
        .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
        .collect();
    assert_eq!(words[0], 0x0723_0203, "SPIR-V magic mismatch");

    let Some((lib, lib_path)) = open_vulkan_lib() else {
        println!(
            "[p14_vulkan_spirv_probe] SKIP (libvulkan.so.1 not on LD_LIBRARY_PATH) | VmRSS_before={:.2} MB | SPIR-V words={} valid",
            rss_before, words.len()
        );
        return;
    };

    type FnCreateInstance = extern "C" fn(*const VkInstanceCreateInfo, *const c_void, *mut VkInstance) -> i32;
    type FnDestroyInstance = extern "C" fn(VkInstance, *const c_void);
    type FnEnumPhys = extern "C" fn(VkInstance, *mut u32, *mut VkPhysicalDevice) -> i32;
    type FnGetPhysProps = extern "C" fn(VkPhysicalDevice, *mut VkPhysicalDeviceProperties);
    type FnCreateDevice = extern "C" fn(VkPhysicalDevice, *const VkDeviceCreateInfo, *const c_void, *mut VkDevice) -> i32;
    type FnDestroyDevice = extern "C" fn(VkDevice, *const c_void);
    type FnCreateShader = extern "C" fn(VkDevice, *const VkShaderModuleCreateInfo, *const c_void, *mut VkShaderModule) -> i32;
    type FnDestroyShader = extern "C" fn(VkDevice, VkShaderModule, *const c_void);

    let vk_create_instance: FnCreateInstance = load_sym(lib, "vkCreateInstance");
    let vk_destroy_instance: FnDestroyInstance = load_sym(lib, "vkDestroyInstance");
    let vk_enum_phys: FnEnumPhys = load_sym(lib, "vkEnumeratePhysicalDevices");
    let vk_get_props: FnGetPhysProps = load_sym(lib, "vkGetPhysicalDeviceProperties");
    let vk_create_device: FnCreateDevice = load_sym(lib, "vkCreateDevice");
    let vk_destroy_device: FnDestroyDevice = load_sym(lib, "vkDestroyDevice");
    let vk_create_shader: FnCreateShader = load_sym(lib, "vkCreateShaderModule");
    let vk_destroy_shader: FnDestroyShader = load_sym(lib, "vkDestroyShaderModule");

    let app_name = CString::new("enchant-spirv-probe").unwrap();
    let app_info = VkApplicationInfo {
        s_type: VK_STRUCTURE_TYPE_APPLICATION_INFO,
        p_next: std::ptr::null(),
        p_application_name: app_name.as_ptr(),
        application_version: 1,
        p_engine_name: app_name.as_ptr(),
        engine_version: 1,
        api_version: (1 << 22) | (3 << 12), // Vulkan 1.3
    };
    let inst_ci = VkInstanceCreateInfo {
        s_type: VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        p_next: std::ptr::null(),
        flags: 0,
        p_application_info: &app_info,
        enabled_layer_count: 0,
        pp_enabled_layer_names: std::ptr::null(),
        enabled_extension_count: 0,
        pp_enabled_extension_names: std::ptr::null(),
    };

    let mut inst: VkInstance = std::ptr::null_mut();
    let rc_i = vk_create_instance(&inst_ci, std::ptr::null(), &mut inst);
    assert_eq!(rc_i, 0, "vkCreateInstance failed: {}", rc_i);

    let mut dev_count = 0u32;
    assert_eq!(vk_enum_phys(inst, &mut dev_count, std::ptr::null_mut()), 0);
    assert!(dev_count > 0, "no Vulkan physical devices found");
    let mut phys = vec![std::ptr::null_mut(); dev_count as usize];
    assert_eq!(vk_enum_phys(inst, &mut dev_count, phys.as_mut_ptr()), 0);

    let mut dev_names = Vec::new();
    for &p in &phys {
        let mut props: VkPhysicalDeviceProperties = unsafe { std::mem::zeroed() };
        vk_get_props(p, &mut props);
        let nm = unsafe { CStr::from_ptr(props.device_name.as_ptr()) }
            .to_string_lossy()
            .into_owned();
        dev_names.push(nm);
    }

    let prio = 1.0f32;
    let q_ci = VkDeviceQueueCreateInfo {
        s_type: VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        p_next: std::ptr::null(),
        flags: 0,
        queue_family_index: 0,
        queue_count: 1,
        p_queue_priorities: &prio,
    };
    let dev_ci = VkDeviceCreateInfo {
        s_type: VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        p_next: std::ptr::null(),
        flags: 0,
        queue_create_info_count: 1,
        p_queue_create_infos: &q_ci,
        enabled_layer_count: 0,
        pp_enabled_layer_names: std::ptr::null(),
        enabled_extension_count: 0,
        pp_enabled_extension_names: std::ptr::null(),
        p_enabled_features: std::ptr::null(),
    };
    let mut dev: VkDevice = std::ptr::null_mut();
    let rc_d = vk_create_device(phys[0], &dev_ci, std::ptr::null(), &mut dev);
    assert_eq!(rc_d, 0, "vkCreateDevice failed: {}", rc_d);

    let t0 = Instant::now();
    let sm_ci = VkShaderModuleCreateInfo {
        s_type: VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        p_next: std::ptr::null(),
        flags: 0,
        code_size: spv_bytes.len(),
        p_code: words.as_ptr(),
    };
    let mut shader: VkShaderModule = 0;
    let rc_s = vk_create_shader(dev, &sm_ci, std::ptr::null(), &mut shader);
    let shader_us = t0.elapsed().as_secs_f64() * 1e6;
    assert_eq!(rc_s, 0, "vkCreateShaderModule REJECTED pure-Enchant SPIR-V: rc={}", rc_s);
    assert_ne!(shader, 0);

    let rss_after = read_vm_rss_mb();

    vk_destroy_shader(dev, shader, std::ptr::null());
    vk_destroy_device(dev, std::ptr::null());
    vk_destroy_instance(inst, std::ptr::null());
    unsafe { dlclose(lib) };

    println!(
        "[p14_vulkan_spirv_probe] PASS | lib={} | GPUs={:?} | pure-Enchant SPIR-V ({} B) -> vkCreateShaderModule=VK_SUCCESS in {:.1} us | VmRSS before_dlopen={:.2} MB -> after_vkDevice={:.2} MB (+{:.2} MB GPU driver tax!)",
        lib_path,
        dev_names,
        spv_bytes.len(),
        shader_us,
        rss_before,
        rss_after,
        rss_after - rss_before
    );
}
