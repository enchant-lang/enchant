//! Zero-Dependency Lazy Vulkan 1.4 Compute Shader Compiler (`dlopen("libvulkan.so.1")`).
//!
//! Never loads Vulkan at process startup — preserving ~5 MB baseline RSS for CLI,
//! servers, LSP, and MCP workloads. When explicitly invoked via `ec.gpu/compile-spirv`,
//! lazily opens `libvulkan.so.1`, enumerates physical GPUs, and compiles pure-Enchant
//! `ec.spirv` binaries directly through `vkCreateShaderModule`.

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
    use super::VulkanCompileReport;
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
        _rest: [u8; 1024],
    }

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
        // Discover NixOS vulkan-loader automatically when LD_LIBRARY_PATH is unset
        if let Ok(rd) = std::fs::read_dir("/nix/store") {
            for ent in rd.flatten() {
                let nm = ent.file_name();
                let s = nm.to_string_lossy();
                if s.contains("vulkan-loader-") {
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

    pub fn compile_spirv_shader(spv_bytes: &[u8]) -> Result<VulkanCompileReport, String> {
        let rss_before = read_vm_rss_mb();
        if spv_bytes.len() < 20 || spv_bytes.len() % 4 != 0 {
            return Err(format!(
                "invalid SPIR-V byte length {} (must be >=20 and 4-byte aligned)",
                spv_bytes.len()
            ));
        }
        let words: Vec<u32> = spv_bytes
            .chunks_exact(4)
            .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
            .collect();
        if words[0] != 0x0723_0203 {
            return Err(format!("invalid SPIR-V magic 0x{:08x}", words[0]));
        }

        let Some((lib, lib_path)) = open_vulkan_lib() else {
            return Ok(VulkanCompileReport {
                available: false,
                valid_spirv: true,
                shader_ok: false,
                byte_len: spv_bytes.len(),
                word_count: words.len(),
                gpus: Vec::new(),
                compile_us: 0.0,
                rss_before_mb: rss_before,
                rss_after_mb: rss_before,
                lib_path: String::new(),
                reason: "libvulkan.so.1 not found".into(),
            });
        };

        type FnCreateInstance =
            extern "C" fn(*const VkInstanceCreateInfo, *const c_void, *mut VkInstance) -> i32;
        type FnDestroyInstance = extern "C" fn(VkInstance, *const c_void);
        type FnEnumPhys = extern "C" fn(VkInstance, *mut u32, *mut VkPhysicalDevice) -> i32;
        type FnGetPhysProps = extern "C" fn(VkPhysicalDevice, *mut VkPhysicalDeviceProperties);
        type FnCreateDevice = extern "C" fn(
            VkPhysicalDevice,
            *const VkDeviceCreateInfo,
            *const c_void,
            *mut VkDevice,
        ) -> i32;
        type FnDestroyDevice = extern "C" fn(VkDevice, *const c_void);
        type FnCreateShader = extern "C" fn(
            VkDevice,
            *const VkShaderModuleCreateInfo,
            *const c_void,
            *mut VkShaderModule,
        ) -> i32;
        type FnDestroyShader = extern "C" fn(VkDevice, VkShaderModule, *const c_void);

        let result = (|| -> Result<VulkanCompileReport, String> {
            let vk_create_instance: FnCreateInstance =
                unsafe { load_sym(lib, "vkCreateInstance") }
                    .ok_or("missing vkCreateInstance")?;
            let vk_destroy_instance: FnDestroyInstance =
                unsafe { load_sym(lib, "vkDestroyInstance") }
                    .ok_or("missing vkDestroyInstance")?;
            let vk_enum_phys: FnEnumPhys =
                unsafe { load_sym(lib, "vkEnumeratePhysicalDevices") }
                    .ok_or("missing vkEnumeratePhysicalDevices")?;
            let vk_get_props: FnGetPhysProps =
                unsafe { load_sym(lib, "vkGetPhysicalDeviceProperties") }
                    .ok_or("missing vkGetPhysicalDeviceProperties")?;
            let vk_create_device: FnCreateDevice =
                unsafe { load_sym(lib, "vkCreateDevice") }.ok_or("missing vkCreateDevice")?;
            let vk_destroy_device: FnDestroyDevice =
                unsafe { load_sym(lib, "vkDestroyDevice") }.ok_or("missing vkDestroyDevice")?;
            let vk_create_shader: FnCreateShader =
                unsafe { load_sym(lib, "vkCreateShaderModule") }
                    .ok_or("missing vkCreateShaderModule")?;
            let vk_destroy_shader: FnDestroyShader =
                unsafe { load_sym(lib, "vkDestroyShaderModule") }
                    .ok_or("missing vkDestroyShaderModule")?;

            let app_name = CString::new("enchant-vulkan-compute").unwrap();
            let app_info = VkApplicationInfo {
                s_type: VK_STRUCTURE_TYPE_APPLICATION_INFO,
                p_next: std::ptr::null(),
                p_application_name: app_name.as_ptr(),
                application_version: 1,
                p_engine_name: app_name.as_ptr(),
                engine_version: 1,
                api_version: (1 << 22) | (3 << 12),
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
            if rc_i != 0 || inst.is_null() {
                return Ok(VulkanCompileReport {
                    available: false,
                    valid_spirv: true,
                    shader_ok: false,
                    byte_len: spv_bytes.len(),
                    word_count: words.len(),
                    gpus: Vec::new(),
                    compile_us: 0.0,
                    rss_before_mb: rss_before,
                    rss_after_mb: read_vm_rss_mb(),
                    lib_path: lib_path.clone(),
                    reason: format!("vkCreateInstance rc={}", rc_i),
                });
            }

            let mut dev_count = 0u32;
            let rc_e = vk_enum_phys(inst, &mut dev_count, std::ptr::null_mut());
            if rc_e != 0 || dev_count == 0 {
                vk_destroy_instance(inst, std::ptr::null());
                return Ok(VulkanCompileReport {
                    available: false,
                    valid_spirv: true,
                    shader_ok: false,
                    byte_len: spv_bytes.len(),
                    word_count: words.len(),
                    gpus: Vec::new(),
                    compile_us: 0.0,
                    rss_before_mb: rss_before,
                    rss_after_mb: read_vm_rss_mb(),
                    lib_path: lib_path.clone(),
                    reason: "no Vulkan physical devices".into(),
                });
            }
            let mut phys = vec![std::ptr::null_mut(); dev_count as usize];
            let _ = vk_enum_phys(inst, &mut dev_count, phys.as_mut_ptr());

            let mut gpus = Vec::new();
            for &p in &phys {
                let mut props: VkPhysicalDeviceProperties = unsafe { std::mem::zeroed() };
                vk_get_props(p, &mut props);
                let nm = unsafe { CStr::from_ptr(props.device_name.as_ptr()) }
                    .to_string_lossy()
                    .into_owned();
                gpus.push(nm);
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
            if rc_d != 0 || dev.is_null() {
                vk_destroy_instance(inst, std::ptr::null());
                return Ok(VulkanCompileReport {
                    available: false,
                    valid_spirv: true,
                    shader_ok: false,
                    byte_len: spv_bytes.len(),
                    word_count: words.len(),
                    gpus,
                    compile_us: 0.0,
                    rss_before_mb: rss_before,
                    rss_after_mb: read_vm_rss_mb(),
                    lib_path: lib_path.clone(),
                    reason: format!("vkCreateDevice rc={}", rc_d),
                });
            }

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
            let compile_us = t0.elapsed().as_secs_f64() * 1e6;
            let rss_after = read_vm_rss_mb();

            let shader_ok = rc_s == 0 && shader != 0;
            if shader != 0 {
                vk_destroy_shader(dev, shader, std::ptr::null());
            }
            vk_destroy_device(dev, std::ptr::null());
            vk_destroy_instance(inst, std::ptr::null());

            Ok(VulkanCompileReport {
                available: true,
                valid_spirv: true,
                shader_ok,
                byte_len: spv_bytes.len(),
                word_count: words.len(),
                gpus,
                compile_us,
                rss_before_mb: rss_before,
                rss_after_mb: rss_after,
                lib_path: lib_path.clone(),
                reason: if shader_ok {
                    "VK_SUCCESS".into()
                } else {
                    format!("vkCreateShaderModule rc={}", rc_s)
                },
            })
        })();

        unsafe {
            dlclose(lib);
        }
        result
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
            available: false,
            valid_spirv: true,
            shader_ok: false,
            byte_len: spv_bytes.len(),
            word_count: spv_bytes.len() / 4,
            gpus: Vec::new(),
            compile_us: 0.0,
            rss_before_mb: 0.0,
            rss_after_mb: 0.0,
            lib_path: String::new(),
            reason: "unsupported platform".into(),
        })
    }
}
