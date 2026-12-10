//! `gl_ec.rs` — Unified Zero-Crate OpenGL ES 3.0 Renderer for Android & Wayland `ecwm`.
//!
//! One single Rust renderer driving BOTH:
//!   * Android (`ANativeWindow` from a bare `SurfaceView` — zero Jetpack Compose!)
//!   * Linux Wayland `ecwm` (`wl_egl_window` / DRM GBM `EGLSurface`)
//!
//! Renders pure-Enchant `loom.gl` display lists at 60/120 FPS:
//!   Pass 1: Custom `#version 300 es` living backdrop shader -> FBO 0 + screen
//!   Pass 2: 2-pass Dual-Kawase backdrop blur (FBO 0 -> FBO 2 -> FBO 1)
//!   Pass 3: SDF rounded-rectangle uber-shader (frosted glass blur + CARI specular rim + border)
//!   Pass 4: High-DPI glyph atlas text batch (Android native Typeface atlas or built-in `wl_font8x8`)

use crate::value::{HeapPayload, Value};
use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

// ── Dynamic Loader (`dlopen` / `dlsym` — zero external crates) ──────────────

const RTLD_NOW: c_int = 2;
const RTLD_LOCAL: c_int = 0;

unsafe extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
}

unsafe fn open_lib(names: &[&str]) -> Option<*mut c_void> {
    for name in names {
        if let Ok(cs) = CString::new(*name) {
            let h = unsafe { dlopen(cs.as_ptr(), RTLD_NOW | RTLD_LOCAL) };
            if !h.is_null() {
                return Some(h);
            }
        }
    }
    None
}

unsafe fn load_sym<T: Copy>(lib: *mut c_void, name: &str) -> Option<T> {
    let cs = CString::new(name).ok()?;
    let ptr = unsafe { dlsym(lib, cs.as_ptr()) };
    if ptr.is_null() {
        None
    } else {
        Some(unsafe { std::mem::transmute_copy::<*mut c_void, T>(&ptr) })
    }
}

// ── EGL & GLES 3.0 Constants ────────────────────────────────────────────────

type EglDisplay = *mut c_void;
type EglConfig = *mut c_void;
type EglContext = *mut c_void;
type EglSurface = *mut c_void;
type GLuint = u32;
type GLint = i32;
type GLsizei = i32;
type GLenum = u32;
type GLfloat = f32;
type GLbitfield = u32;
type GLboolean = u8;

const EGL_DEFAULT_DISPLAY: *mut c_void = std::ptr::null_mut();
const EGL_NO_DISPLAY: EglDisplay = std::ptr::null_mut();
const EGL_NO_CONTEXT: EglContext = std::ptr::null_mut();
const EGL_NO_SURFACE: EglSurface = std::ptr::null_mut();
const EGL_NONE: i32 = 0x3038;
const EGL_SURFACE_TYPE: i32 = 0x3033;
const EGL_WINDOW_BIT: i32 = 0x0004;
const EGL_RENDERABLE_TYPE: i32 = 0x3040;
const EGL_OPENGL_ES3_BIT: i32 = 0x0040;
const EGL_RED_SIZE: i32 = 0x3024;
const EGL_GREEN_SIZE: i32 = 0x3023;
const EGL_BLUE_SIZE: i32 = 0x3022;
const EGL_ALPHA_SIZE: i32 = 0x3021;
const EGL_CONTEXT_CLIENT_VERSION: i32 = 0x3098;

const GL_COLOR_BUFFER_BIT: GLbitfield = 0x0000_4000;
const GL_TRIANGLE_STRIP: GLenum = 0x0005;
const GL_TRIANGLES: GLenum = 0x0004;
const GL_FLOAT: GLenum = 0x1406;
const GL_UNSIGNED_BYTE: GLenum = 0x1401;
const GL_ARRAY_BUFFER: GLenum = 0x8892;
const GL_UNIFORM_BUFFER: GLenum = 0x8A11;
const GL_STATIC_DRAW: GLenum = 0x88E4;
const GL_DYNAMIC_DRAW: GLenum = 0x88E8;
const GL_FRAGMENT_SHADER: GLenum = 0x8B30;
const GL_VERTEX_SHADER: GLenum = 0x8B31;
const GL_COMPILE_STATUS: GLenum = 0x8B81;
const GL_LINK_STATUS: GLenum = 0x8B82;
const GL_TEXTURE_2D: GLenum = 0x0DE1;
const GL_TEXTURE0: GLenum = 0x84C0;
const GL_TEXTURE_MIN_FILTER: GLenum = 0x2801;
const GL_TEXTURE_MAG_FILTER: GLenum = 0x2800;
const GL_TEXTURE_WRAP_S: GLenum = 0x2802;
const GL_TEXTURE_WRAP_T: GLenum = 0x2803;
const GL_LINEAR: GLint = 0x2601;
const GL_CLAMP_TO_EDGE: GLint = 0x812F;
const GL_RGBA: GLenum = 0x1908;
const GL_RGBA8: GLenum = 0x8058;
const GL_R8: GLenum = 0x8229;
const GL_RED: GLenum = 0x1903;
const GL_FRAMEBUFFER: GLenum = 0x8D40;
const GL_COLOR_ATTACHMENT0: GLenum = 0x8CE0;
const GL_BLEND: GLenum = 0x0BE2;
const GL_SRC_ALPHA: GLenum = 0x0302;
const GL_ONE_MINUS_SRC_ALPHA: GLenum = 0x0303;
const GL_SCISSOR_TEST: GLenum = 0x0C11;
const GL_UNPACK_ALIGNMENT: GLenum = 0x0CF5;
const GL_INVALID_INDEX: GLuint = 0xFFFF_FFFF;

// ── Dynamic Function Tables ─────────────────────────────────────────────────

#[derive(Copy, Clone)]
struct EglApi {
    get_display: unsafe extern "C" fn(*mut c_void) -> EglDisplay,
    initialize: unsafe extern "C" fn(EglDisplay, *mut i32, *mut i32) -> u32,
    choose_config: unsafe extern "C" fn(EglDisplay, *const i32, *mut EglConfig, i32, *mut i32) -> u32,
    create_context: unsafe extern "C" fn(EglDisplay, EglConfig, EglContext, *const i32) -> EglContext,
    create_window_surface: unsafe extern "C" fn(EglDisplay, EglConfig, *mut c_void, *const i32) -> EglSurface,
    make_current: unsafe extern "C" fn(EglDisplay, EglSurface, EglSurface, EglContext) -> u32,
    swap_buffers: unsafe extern "C" fn(EglDisplay, EglSurface) -> u32,
    swap_interval: unsafe extern "C" fn(EglDisplay, i32) -> u32,
    destroy_surface: unsafe extern "C" fn(EglDisplay, EglSurface) -> u32,
    destroy_context: unsafe extern "C" fn(EglDisplay, EglContext) -> u32,
}

#[derive(Copy, Clone)]
struct GlApi {
    viewport: unsafe extern "C" fn(GLint, GLint, GLsizei, GLsizei),
    clear_color: unsafe extern "C" fn(GLfloat, GLfloat, GLfloat, GLfloat),
    clear: unsafe extern "C" fn(GLbitfield),
    enable: unsafe extern "C" fn(GLenum),
    disable: unsafe extern "C" fn(GLenum),
    blend_func: unsafe extern "C" fn(GLenum, GLenum),
    scissor: unsafe extern "C" fn(GLint, GLint, GLsizei, GLsizei),
    pixel_storei: unsafe extern "C" fn(GLenum, GLint),
    create_shader: unsafe extern "C" fn(GLenum) -> GLuint,
    shader_source: unsafe extern "C" fn(GLuint, GLsizei, *const *const c_char, *const GLint),
    compile_shader: unsafe extern "C" fn(GLuint),
    get_shaderiv: unsafe extern "C" fn(GLuint, GLenum, *mut GLint),
    delete_shader: unsafe extern "C" fn(GLuint),
    create_program: unsafe extern "C" fn() -> GLuint,
    attach_shader: unsafe extern "C" fn(GLuint, GLuint),
    bind_attrib_location: unsafe extern "C" fn(GLuint, GLuint, *const c_char),
    link_program: unsafe extern "C" fn(GLuint),
    get_programiv: unsafe extern "C" fn(GLuint, GLenum, *mut GLint),
    delete_program: unsafe extern "C" fn(GLuint),
    use_program: unsafe extern "C" fn(GLuint),
    get_uniform_location: unsafe extern "C" fn(GLuint, *const c_char) -> GLint,
    get_uniform_block_index: unsafe extern "C" fn(GLuint, *const c_char) -> GLuint,
    uniform_block_binding: unsafe extern "C" fn(GLuint, GLuint, GLuint),
    uniform1f: unsafe extern "C" fn(GLint, GLfloat),
    uniform1i: unsafe extern "C" fn(GLint, GLint),
    uniform2f: unsafe extern "C" fn(GLint, GLfloat, GLfloat),
    uniform4f: unsafe extern "C" fn(GLint, GLfloat, GLfloat, GLfloat, GLfloat),
    gen_buffers: unsafe extern "C" fn(GLsizei, *mut GLuint),
    bind_buffer: unsafe extern "C" fn(GLenum, GLuint),
    buffer_data: unsafe extern "C" fn(GLenum, isize, *const c_void, GLenum),
    bind_buffer_base: unsafe extern "C" fn(GLenum, GLuint, GLuint),
    gen_vertex_arrays: unsafe extern "C" fn(GLsizei, *mut GLuint),
    bind_vertex_array: unsafe extern "C" fn(GLuint),
    enable_vertex_attrib_array: unsafe extern "C" fn(GLuint),
    vertex_attrib_pointer: unsafe extern "C" fn(GLuint, GLint, GLenum, GLboolean, GLsizei, *const c_void),
    draw_arrays: unsafe extern "C" fn(GLenum, GLint, GLsizei),
    gen_textures: unsafe extern "C" fn(GLsizei, *mut GLuint),
    bind_texture: unsafe extern "C" fn(GLenum, GLuint),
    active_texture: unsafe extern "C" fn(GLenum),
    tex_image_2d: unsafe extern "C" fn(GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, *const c_void),
    tex_parameteri: unsafe extern "C" fn(GLenum, GLenum, GLint),
    gen_framebuffers: unsafe extern "C" fn(GLsizei, *mut GLuint),
    bind_framebuffer: unsafe extern "C" fn(GLenum, GLuint),
    framebuffer_texture_2d: unsafe extern "C" fn(GLenum, GLenum, GLenum, GLuint, GLint),
}

fn load_egl() -> Option<EglApi> {
    unsafe {
        let lib = open_lib(&["libEGL.so", "libEGL.so.1"])?;
        Some(EglApi {
            get_display: load_sym(lib, "eglGetDisplay")?,
            initialize: load_sym(lib, "eglInitialize")?,
            choose_config: load_sym(lib, "eglChooseConfig")?,
            create_context: load_sym(lib, "eglCreateContext")?,
            create_window_surface: load_sym(lib, "eglCreateWindowSurface")?,
            make_current: load_sym(lib, "eglMakeCurrent")?,
            swap_buffers: load_sym(lib, "eglSwapBuffers")?,
            swap_interval: load_sym(lib, "eglSwapInterval")?,
            destroy_surface: load_sym(lib, "eglDestroySurface")?,
            destroy_context: load_sym(lib, "eglDestroyContext")?,
        })
    }
}

fn load_gl() -> Option<GlApi> {
    unsafe {
        let lib = open_lib(&["libGLESv3.so", "libGLESv2.so", "libGLESv2.so.2"])?;
        Some(GlApi {
            viewport: load_sym(lib, "glViewport")?,
            clear_color: load_sym(lib, "glClearColor")?,
            clear: load_sym(lib, "glClear")?,
            enable: load_sym(lib, "glEnable")?,
            disable: load_sym(lib, "glDisable")?,
            blend_func: load_sym(lib, "glBlendFunc")?,
            scissor: load_sym(lib, "glScissor")?,
            pixel_storei: load_sym(lib, "glPixelStorei")?,
            create_shader: load_sym(lib, "glCreateShader")?,
            shader_source: load_sym(lib, "glShaderSource")?,
            compile_shader: load_sym(lib, "glCompileShader")?,
            get_shaderiv: load_sym(lib, "glGetShaderiv")?,
            delete_shader: load_sym(lib, "glDeleteShader")?,
            create_program: load_sym(lib, "glCreateProgram")?,
            attach_shader: load_sym(lib, "glAttachShader")?,
            bind_attrib_location: load_sym(lib, "glBindAttribLocation")?,
            link_program: load_sym(lib, "glLinkProgram")?,
            get_programiv: load_sym(lib, "glGetProgramiv")?,
            delete_program: load_sym(lib, "glDeleteProgram")?,
            use_program: load_sym(lib, "glUseProgram")?,
            get_uniform_location: load_sym(lib, "glGetUniformLocation")?,
            get_uniform_block_index: load_sym(lib, "glGetUniformBlockIndex")?,
            uniform_block_binding: load_sym(lib, "glUniformBlockBinding")?,
            uniform1f: load_sym(lib, "glUniform1f")?,
            uniform1i: load_sym(lib, "glUniform1i")?,
            uniform2f: load_sym(lib, "glUniform2f")?,
            uniform4f: load_sym(lib, "glUniform4f")?,
            gen_buffers: load_sym(lib, "glGenBuffers")?,
            bind_buffer: load_sym(lib, "glBindBuffer")?,
            buffer_data: load_sym(lib, "glBufferData")?,
            bind_buffer_base: load_sym(lib, "glBindBufferBase")?,
            gen_vertex_arrays: load_sym(lib, "glGenVertexArrays")?,
            bind_vertex_array: load_sym(lib, "glBindVertexArray")?,
            enable_vertex_attrib_array: load_sym(lib, "glEnableVertexAttribArray")?,
            vertex_attrib_pointer: load_sym(lib, "glVertexAttribPointer")?,
            draw_arrays: load_sym(lib, "glDrawArrays")?,
            gen_textures: load_sym(lib, "glGenTextures")?,
            bind_texture: load_sym(lib, "glBindTexture")?,
            active_texture: load_sym(lib, "glActiveTexture")?,
            tex_image_2d: load_sym(lib, "glTexImage2D")?,
            tex_parameteri: load_sym(lib, "glTexParameteri")?,
            gen_framebuffers: load_sym(lib, "glGenFramebuffers")?,
            bind_framebuffer: load_sym(lib, "glBindFramebuffer")?,
            framebuffer_texture_2d: load_sym(lib, "glFramebufferTexture2D")?,
        })
    }
}

// ── Display List Opcodes (`loom.gl` -> `ec.gl/submit!`) ─────────────────────

#[derive(Clone, Debug)]
pub enum GlOp {
    Shader {
        glsl: String,
        uniforms: Vec<f32>, // packed std140 floats (20 floats = 5 vec4s)
    },
    Blur {
        radius: f32,
    },
    RRect {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32,
        bg: [f32; 4],
        border: [f32; 4],
        border_w: f32,
        glass: f32,
        specular: f32,
    },
    Text {
        x: f32,
        y: f32,
        size: f32,
        color: [f32; 4],
        text: String,
    },
    Clip {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
    },
    Unclip,
}

#[derive(Clone)]
pub struct FontAtlasData {
    pub pixels: Vec<u8>,
    pub width: i32,
    pub height: i32,
    pub cols: i32,
    pub rows: i32,
    pub cell_w: f32,
    pub cell_h: f32,
    pub advances: [f32; 96], // normalized advance ratio (advance_px / cell_h) for ASCII 32..127
    pub version: u64,
}

impl Default for FontAtlasData {
    fn default() -> Self {
        // Built-in crisp 16x6 grid of ASCII 32..127 from `wl_font8x8.rs` (zero external deps!)
        let cols = 16;
        let rows = 6;
        let cw = 16;
        let ch = 16;
        let w = cols * cw;
        let h = rows * ch;
        let mut pixels = vec![0u8; (w * h) as usize];
        for ci in 0..96usize {
            let ch_byte = (32 + ci) as u8;
            let glyph = crate::wl_font8x8::font_glyph(ch_byte as char);
            let gx = (ci as i32) % cols;
            let gy = (ci as i32) / cols;
            for r in 0..8 {
                let bits = glyph[r];
                for c in 0..8 {
                    if (bits >> (7 - c)) & 1 != 0 {
                        // 2x crisp pixel upscale inside 16x16 cell
                        for dy in 0..2 {
                            for dx in 0..2 {
                                let px = gx * cw + c * 2 + dx;
                                let py = gy * ch + (r as i32) * 2 + dy;
                                pixels[(py * w + px) as usize] = 255;
                            }
                        }
                    }
                }
            }
        }
        Self {
            pixels,
            width: w,
            height: h,
            cols,
            rows,
            cell_w: cw as f32,
            cell_h: ch as f32,
            advances: [0.58; 96],
            version: 1,
        }
    }
}

struct SharedGlState {
    ops: Vec<GlOp>,
    width_px: i32,
    height_px: i32,
    density: f32,
    atlas: FontAtlasData,
    dirty_size: bool,
    attached: bool,
}

static GL_STATE: OnceLock<Mutex<SharedGlState>> = OnceLock::new();
static RENDER_RUNNING: AtomicBool = AtomicBool::new(false);
static FRAME_COUNT: AtomicU64 = AtomicU64::new(0);

fn state() -> &'static Mutex<SharedGlState> {
    GL_STATE.get_or_init(|| {
        Mutex::new(SharedGlState {
            ops: Vec::new(),
            width_px: 1080,
            height_px: 2340,
            density: 3.0,
            atlas: FontAtlasData::default(),
            dirty_size: false,
            attached: false,
        })
    })
}

// ── Public Lifecycle API (Android JNI & Wayland `ecwm` both call these!) ────

pub fn upload_font_atlas(
    pixels: Vec<u8>,
    width: i32,
    height: i32,
    cols: i32,
    rows: i32,
    advances_slice: &[f32],
) {
    let mut st = state().lock().unwrap();
    let mut adv = [0.55f32; 96];
    for (i, v) in advances_slice.iter().take(96).enumerate() {
        adv[i] = if *v > 0.05 && *v < 2.0 { *v } else { 0.55 };
    }
    let next_ver = st.atlas.version + 1;
    st.atlas = FontAtlasData {
        pixels,
        width,
        height,
        cols: cols.max(1),
        rows: rows.max(1),
        cell_w: (width as f32) / (cols.max(1) as f32),
        cell_h: (height as f32) / (rows.max(1) as f32),
        advances: adv,
        version: next_ver,
    };
}

pub fn resize_viewport(width_px: i32, height_px: i32, density: f32) {
    let mut st = state().lock().unwrap();
    if width_px > 0 && height_px > 0 {
        st.width_px = width_px;
        st.height_px = height_px;
        if density > 0.1 {
            st.density = density;
        }
        st.dirty_size = true;
    }
}

pub fn detach_native_window() {
    RENDER_RUNNING.store(false, Ordering::SeqCst);
    let mut st = state().lock().unwrap();
    st.attached = false;
}

/// Attach any native EGL window (`ANativeWindow*` on Android or `wl_egl_window*` / GBM on Wayland)
/// and start the dedicated 60/120 FPS OpenGL ES 3.0 render thread.
pub fn attach_native_window(window_ptr: usize, width_px: i32, height_px: i32, density: f32) -> bool {
    detach_native_window();
    std::thread::sleep(std::time::Duration::from_millis(20));
    {
        let mut st = state().lock().unwrap();
        st.width_px = width_px.max(1);
        st.height_px = height_px.max(1);
        st.density = if density > 0.1 { density } else { 1.0 };
        st.dirty_size = true;
        st.attached = true;
    }
    RENDER_RUNNING.store(true, Ordering::SeqCst);

    std::thread::Builder::new()
        .name("enchant-gl".into())
        .spawn(move || {
            run_gl_loop(window_ptr as *mut c_void);
        })
        .is_ok()
}

// ── Built-in GLSL ES 3.0 Shaders (Kawase Blur, SDF Glass RRect, Text Atlas) ─

const PASSTHROUGH_VS: &str = "\
#version 300 es
in vec2 a_pos;
out vec2 v_uv;
void main() {
  gl_Position = vec4(a_pos, 0.0, 1.0);
  v_uv = a_pos * 0.5 + 0.5;
}\0";

const KAWASE_BLUR_FS: &str = "\
#version 300 es
precision mediump float;
in vec2 v_uv;
out vec4 fragColor;
uniform sampler2D u_tex;
uniform vec2 u_texel;
uniform float u_offset;
void main() {
  vec2 d = u_texel * u_offset;
  vec4 sum = texture(u_tex, v_uv) * 4.0;
  sum += texture(u_tex, v_uv + vec2( d.x,  d.y));
  sum += texture(u_tex, v_uv + vec2(-d.x,  d.y));
  sum += texture(u_tex, v_uv + vec2( d.x, -d.y));
  sum += texture(u_tex, v_uv + vec2(-d.x, -d.y));
  fragColor = sum / 8.0;
}\0";

const BLIT_FS: &str = "\
#version 300 es
precision mediump float;
in vec2 v_uv;
out vec4 fragColor;
uniform sampler2D u_tex;
void main() { fragColor = texture(u_tex, v_uv); }\0";

/// SDF Rounded-Rectangle Uber-Shader with real Dual-Kawase frosted glass backdrop,
/// CARI Frutiger Aero top-edge specular rim, and crisp hairline border!
const RRECT_VS: &str = "\
#version 300 es
in vec2 a_pos;
uniform vec4 u_rect;       // x, y, w, h in px (top-left origin)
uniform vec2 u_viewport;   // screen w, h in px
out vec2 v_local;
out vec2 v_screen_uv;
void main() {
  vec2 uv01 = a_pos * 0.5 + 0.5;
  vec2 px = u_rect.xy + uv01 * u_rect.zw;
  vec2 ndc = vec2((px.x / u_viewport.x) * 2.0 - 1.0,
                  1.0 - (px.y / u_viewport.y) * 2.0);
  gl_Position = vec4(ndc, 0.0, 1.0);
  v_local = (uv01 - 0.5) * u_rect.zw;
  v_screen_uv = vec2(px.x / u_viewport.x, 1.0 - (px.y / u_viewport.y));
}\0";

const RRECT_FS: &str = "\
#version 300 es
precision highp float;
in vec2 v_local;
in vec2 v_screen_uv;
out vec4 fragColor;
uniform sampler2D u_blur_tex;
uniform vec4 u_rect;       // x, y, w, h in px
uniform vec4 u_bg;         // r, g, b, a
uniform vec4 u_border;     // r, g, b, a
uniform vec4 u_style;      // radius_px, border_w_px, glass_amt, specular_amt

float sdRoundedBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

void main() {
  vec2 halfSize = u_rect.zw * 0.5;
  float r = min(u_style.x, min(halfSize.x, halfSize.y));
  float bw = u_style.y;
  float glass = u_style.z;
  float spec = u_style.w;

  float d = sdRoundedBox(v_local, halfSize, r);
  float aa = 1.0;
  float alphaMask = 1.0 - smoothstep(-aa, aa, d);
  if (alphaMask <= 0.002) discard;

  // Base fill: blend real Dual-Kawase blurred backdrop when glass > 0
  vec3 blurred = texture(u_blur_tex, clamp(v_screen_uv, 0.002, 0.998)).rgb;
  vec3 fillRgb = mix(u_bg.rgb, mix(blurred, u_bg.rgb, u_bg.a), glass);
  float fillA = mix(u_bg.a, max(u_bg.a, 0.88), glass);

  // Subtle CARI Frutiger Aero top-edge specular sheen inside the rounded glass
  float topY = clamp(1.0 - (v_local.y + halfSize.y) / max(1.0, u_rect.w), 0.0, 1.0);
  float rimGlow = pow(topY, 6.0) * spec * 0.35;
  fillRgb += vec3(rimGlow);

  // Crisp anti-aliased hairline border inside SDF edge
  vec3 outRgb = fillRgb;
  float outA = fillA;
  if (bw > 0.0 && u_border.a > 0.001) {
    float borderMask = smoothstep(-bw - aa, -bw + aa, d) * alphaMask;
    float topBoost = 1.0 + pow(topY, 3.0) * spec * 0.9;
    vec3 bCol = min(u_border.rgb * topBoost, vec3(1.0));
    outRgb = mix(outRgb, bCol, borderMask * u_border.a);
    outA = max(outA, borderMask * u_border.a);
  }
  fragColor = vec4(outRgb, outA * alphaMask);
}\0";

const TEXT_VS: &str = "\
#version 300 es
in vec4 a_vert; // x_px, y_px, u, v
uniform vec2 u_viewport;
out vec2 v_uv;
void main() {
  vec2 ndc = vec2((a_vert.x / u_viewport.x) * 2.0 - 1.0,
                  1.0 - (a_vert.y / u_viewport.y) * 2.0);
  gl_Position = vec4(ndc, 0.0, 1.0);
  v_uv = a_vert.zw;
}\0";

const TEXT_FS: &str = "\
#version 300 es
precision mediump float;
in vec2 v_uv;
out vec4 fragColor;
uniform sampler2D u_atlas;
uniform vec4 u_color;
void main() {
  float a = texture(u_atlas, v_uv).r;
  if (a < 0.02) discard;
  fragColor = vec4(u_color.rgb, u_color.a * a);
}\0";

// ── GL Compilation & FBO Helpers ────────────────────────────────────────────

unsafe fn compile_program(gl: &GlApi, vs_src: &str, fs_src: &str) -> GLuint {
    unsafe fn sh(gl: &GlApi, kind: GLenum, src: &str) -> GLuint {
        let id = unsafe { (gl.create_shader)(kind) };
        let cstr = if src.ends_with('\0') {
            src.as_ptr() as *const c_char
        } else {
            return 0;
        };
        unsafe {
            (gl.shader_source)(id, 1, &cstr, std::ptr::null());
            (gl.compile_shader)(id);
            let mut ok: GLint = 0;
            (gl.get_shaderiv)(id, GL_COMPILE_STATUS, &mut ok);
            if ok != 0 { id } else { (gl.delete_shader)(id); 0 }
        }
    }
    let vs = unsafe { sh(gl, GL_VERTEX_SHADER, vs_src) };
    if vs == 0 { return 0; }
    let fs_nul = if fs_src.ends_with('\0') { None } else { CString::new(fs_src).ok() };
    let fs_ref = match &fs_nul {
        Some(cs) => cs.to_str().unwrap_or(""),
        None => fs_src,
    };
    let fs = if let Some(cs) = &fs_nul {
        let id = unsafe { (gl.create_shader)(GL_FRAGMENT_SHADER) };
        let ptr = cs.as_ptr();
        unsafe {
            (gl.shader_source)(id, 1, &ptr, std::ptr::null());
            (gl.compile_shader)(id);
            let mut ok: GLint = 0;
            (gl.get_shaderiv)(id, GL_COMPILE_STATUS, &mut ok);
            if ok != 0 { id } else { (gl.delete_shader)(id); 0 }
        }
    } else {
        unsafe { sh(gl, GL_FRAGMENT_SHADER, fs_ref) }
    };
    if fs == 0 {
        unsafe { (gl.delete_shader)(vs) };
        return 0;
    }
    unsafe {
        let p = (gl.create_program)();
        (gl.attach_shader)(p, vs);
        (gl.attach_shader)(p, fs);
        let pos_name = b"a_pos\0";
        (gl.bind_attrib_location)(p, 0, pos_name.as_ptr() as *const c_char);
        (gl.link_program)(p);
        let mut ok: GLint = 0;
        (gl.get_programiv)(p, GL_LINK_STATUS, &mut ok);
        (gl.delete_shader)(vs);
        (gl.delete_shader)(fs);
        if ok == 0 {
            (gl.delete_program)(p);
            return 0;
        }
        let ublock = b"Uniforms\0";
        let bi = (gl.get_uniform_block_index)(p, ublock.as_ptr() as *const c_char);
        if bi != GL_INVALID_INDEX {
            (gl.uniform_block_binding)(p, bi, 0);
        }
        p
    }
}

unsafe fn create_fbo_tex(gl: &GlApi, w: i32, h: i32) -> (GLuint, GLuint) {
    let mut fbo = 0u32;
    let mut tex = 0u32;
    unsafe {
        (gl.gen_textures)(1, &mut tex);
        (gl.bind_texture)(GL_TEXTURE_2D, tex);
        (gl.tex_image_2d)(GL_TEXTURE_2D, 0, GL_RGBA8 as GLint, w.max(1), h.max(1), 0, GL_RGBA, GL_UNSIGNED_BYTE, std::ptr::null());
        (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        (gl.gen_framebuffers)(1, &mut fbo);
        (gl.bind_framebuffer)(GL_FRAMEBUFFER, fbo);
        (gl.framebuffer_texture_2d)(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
        (gl.bind_framebuffer)(GL_FRAMEBUFFER, 0);
    }
    (fbo, tex)
}

unsafe fn uloc(gl: &GlApi, prog: GLuint, name: &[u8]) -> GLint {
    unsafe { (gl.get_uniform_location)(prog, name.as_ptr() as *const c_char) }
}

// ── Main Dedicated 60 FPS Render Loop ───────────────────────────────────────

fn run_gl_loop(native_win: *mut c_void) {
    let (Some(egl), Some(gl)) = (load_egl(), load_gl()) else { return; };

    unsafe {
        let dpy = (egl.get_display)(EGL_DEFAULT_DISPLAY);
        if dpy == EGL_NO_DISPLAY { return; }
        let mut maj = 0; let mut min = 0;
        if (egl.initialize)(dpy, &mut maj, &mut min) == 0 { return; }

        let cfg_attrs = [
            EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
            EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
            EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
            EGL_NONE,
        ];
        let mut cfg: EglConfig = std::ptr::null_mut();
        let mut num = 0;
        if (egl.choose_config)(dpy, cfg_attrs.as_ptr(), &mut cfg, 1, &mut num) == 0 || num == 0 {
            return;
        }
        let ctx_attrs = [EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE];
        let ctx = (egl.create_context)(dpy, cfg, EGL_NO_CONTEXT, ctx_attrs.as_ptr());
        if ctx == EGL_NO_CONTEXT { return; }
        let surf = (egl.create_window_surface)(dpy, cfg, native_win, std::ptr::null());
        if surf == EGL_NO_SURFACE {
            (egl.destroy_context)(dpy, ctx);
            return;
        }
        if (egl.make_current)(dpy, surf, surf, ctx) == 0 {
            (egl.destroy_surface)(dpy, surf);
            (egl.destroy_context)(dpy, ctx);
            return;
        }
        let _ = (egl.swap_interval)(dpy, 1);

        // Full-screen quad VAO/VBO + UBO
        let quad: [f32; 8] = [-1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, 1.0];
        let mut quad_vbo = 0u32; let mut quad_vao = 0u32; let mut ubo = 0u32;
        (gl.gen_buffers)(1, &mut quad_vbo);
        (gl.bind_buffer)(GL_ARRAY_BUFFER, quad_vbo);
        (gl.buffer_data)(GL_ARRAY_BUFFER, (quad.len() * 4) as isize, quad.as_ptr() as *const c_void, GL_STATIC_DRAW);
        (gl.gen_vertex_arrays)(1, &mut quad_vao);
        (gl.bind_vertex_array)(quad_vao);
        (gl.enable_vertex_attrib_array)(0);
        (gl.vertex_attrib_pointer)(0, 2, GL_FLOAT, 0, 0, std::ptr::null());
        (gl.gen_buffers)(1, &mut ubo);

        // Dynamic text quad VAO/VBO (4 floats per vertex: x, y, u, v)
        let mut text_vbo = 0u32; let mut text_vao = 0u32;
        (gl.gen_buffers)(1, &mut text_vbo);
        (gl.gen_vertex_arrays)(1, &mut text_vao);
        (gl.bind_vertex_array)(text_vao);
        (gl.bind_buffer)(GL_ARRAY_BUFFER, text_vbo);
        (gl.enable_vertex_attrib_array)(0);
        (gl.vertex_attrib_pointer)(0, 4, GL_FLOAT, 0, 16, std::ptr::null());

        // Built-in pipeline programs
        let prog_blur = compile_program(&gl, PASSTHROUGH_VS, KAWASE_BLUR_FS);
        let prog_blit = compile_program(&gl, PASSTHROUGH_VS, BLIT_FS);
        let prog_rrect = compile_program(&gl, RRECT_VS, RRECT_FS);
        let prog_text = compile_program(&gl, TEXT_VS, TEXT_FS);

        // Font atlas texture
        let mut atlas_tex = 0u32;
        (gl.gen_textures)(1, &mut atlas_tex);
        let mut uploaded_atlas_ver = 0u64;

        // Backdrop FBO + Dual-Kawase blur FBOs (quarter-res for ultra-fast creamy blur!)
        let mut cur_w = 1080;
        let mut cur_h = 2340;
        let (mut fbo_bg, mut tex_bg) = create_fbo_tex(&gl, cur_w / 2, cur_h / 2);
        let (mut fbo_b1, mut tex_b1) = create_fbo_tex(&gl, cur_w / 4, cur_h / 4);
        let (mut fbo_b2, mut tex_b2) = create_fbo_tex(&gl, cur_w / 4, cur_h / 4);

        let mut custom_shader_prog = 0u32;
        let mut custom_shader_hash = 0u64;
        let t0 = Instant::now();

        while RENDER_RUNNING.load(Ordering::Relaxed) {
            let (ops, vw, vh, density, atlas_opt) = {
                let mut st = state().lock().unwrap();
                let need_atlas = st.atlas.version != uploaded_atlas_ver;
                let a = if need_atlas { Some(st.atlas.clone()) } else { None };
                if st.dirty_size {
                    st.dirty_size = false;
                }
                (st.ops.clone(), st.width_px, st.height_px, st.density, a)
            };

            if vw != cur_w || vh != cur_h {
                cur_w = vw.max(1);
                cur_h = vh.max(1);
                let (nbg, tbg) = create_fbo_tex(&gl, (cur_w / 2).max(1), (cur_h / 2).max(1));
                let (nb1, tb1) = create_fbo_tex(&gl, (cur_w / 4).max(1), (cur_h / 4).max(1));
                let (nb2, tb2) = create_fbo_tex(&gl, (cur_w / 4).max(1), (cur_h / 4).max(1));
                fbo_bg = nbg; tex_bg = tbg;
                fbo_b1 = nb1; tex_b1 = tb1;
                fbo_b2 = nb2; tex_b2 = tb2;
            }

            let atlas_metrics = {
                let st = state().lock().unwrap();
                (st.atlas.cols, st.atlas.rows, st.atlas.advances)
            };

            if let Some(atlas) = atlas_opt {
                uploaded_atlas_ver = atlas.version;
                (gl.bind_texture)(GL_TEXTURE_2D, atlas_tex);
                (gl.pixel_storei)(GL_UNPACK_ALIGNMENT, 1);
                (gl.tex_image_2d)(
                    GL_TEXTURE_2D, 0, GL_R8 as GLint,
                    atlas.width, atlas.height, 0, GL_RED, GL_UNSIGNED_BYTE,
                    atlas.pixels.as_ptr() as *const c_void,
                );
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            }

            let sec = t0.elapsed().as_secs_f32();
            (gl.disable)(GL_SCISSOR_TEST);
            (gl.disable)(GL_BLEND);
            (gl.bind_framebuffer)(GL_FRAMEBUFFER, 0);
            (gl.viewport)(0, 0, cur_w, cur_h);
            (gl.clear_color)(0.012, 0.024, 0.055, 1.0);
            (gl.clear)(GL_COLOR_BUFFER_BIT);

            // Execute Display List
            for op in &ops {
                match op {
                    GlOp::Shader { glsl, uniforms } => {
                        let h = fnv64(glsl.as_bytes());
                        if h != custom_shader_hash || custom_shader_prog == 0 {
                            let np = compile_program(&gl, PASSTHROUGH_VS, glsl);
                            if np != 0 {
                                if custom_shader_prog != 0 { (gl.delete_program)(custom_shader_prog); }
                                custom_shader_prog = np;
                                custom_shader_hash = h;
                            }
                        }
                        if custom_shader_prog != 0 {
                            (gl.disable)(GL_BLEND);
                            (gl.use_program)(custom_shader_prog);
                            let tl = uloc(&gl, custom_shader_prog, b"u_time\0");
                            if tl >= 0 { (gl.uniform1f)(tl, sec); }
                            if !uniforms.is_empty() {
                                (gl.bind_buffer)(GL_UNIFORM_BUFFER, ubo);
                                (gl.buffer_data)(
                                    GL_UNIFORM_BUFFER,
                                    (uniforms.len() * 4) as isize,
                                    uniforms.as_ptr() as *const c_void,
                                    GL_DYNAMIC_DRAW,
                                );
                                (gl.bind_buffer_base)(GL_UNIFORM_BUFFER, 0, ubo);
                            }
                            // Render into FBO 0 (half-res for Kawase glass blur)
                            (gl.bind_framebuffer)(GL_FRAMEBUFFER, fbo_bg);
                            (gl.viewport)(0, 0, (cur_w / 2).max(1), (cur_h / 2).max(1));
                            (gl.bind_vertex_array)(quad_vao);
                            (gl.draw_arrays)(GL_TRIANGLE_STRIP, 0, 4);
                            // Also render full-res directly to screen
                            (gl.bind_framebuffer)(GL_FRAMEBUFFER, 0);
                            (gl.viewport)(0, 0, cur_w, cur_h);
                            (gl.draw_arrays)(GL_TRIANGLE_STRIP, 0, 4);
                        }
                    }

                    GlOp::Blur { radius } => {
                        if prog_blur != 0 {
                            let bw = (cur_w / 4).max(1);
                            let bh = (cur_h / 4).max(1);
                            (gl.disable)(GL_BLEND);
                            (gl.use_program)(prog_blur);
                            (gl.bind_vertex_array)(quad_vao);
                            (gl.active_texture)(GL_TEXTURE0);
                            let u_tex = uloc(&gl, prog_blur, b"u_tex\0");
                            let u_texel = uloc(&gl, prog_blur, b"u_texel\0");
                            let u_off = uloc(&gl, prog_blur, b"u_offset\0");
                            (gl.uniform1i)(u_tex, 0);
                            (gl.uniform2f)(u_texel, 1.0 / (bw as f32), 1.0 / (bh as f32));

                            // Pass 1: FBO 0 -> FBO 2
                            (gl.bind_framebuffer)(GL_FRAMEBUFFER, fbo_b2);
                            (gl.viewport)(0, 0, bw, bh);
                            (gl.bind_texture)(GL_TEXTURE_2D, tex_bg);
                            (gl.uniform1f)(u_off, radius.max(1.0));
                            (gl.draw_arrays)(GL_TRIANGLE_STRIP, 0, 4);

                            // Pass 2: FBO 2 -> FBO 1 (creamy Dual-Kawase optical frosted glass!)
                            (gl.bind_framebuffer)(GL_FRAMEBUFFER, fbo_b1);
                            (gl.bind_texture)(GL_TEXTURE_2D, tex_b2);
                            (gl.uniform1f)(u_off, radius.max(1.0) * 1.8);
                            (gl.draw_arrays)(GL_TRIANGLE_STRIP, 0, 4);

                            (gl.bind_framebuffer)(GL_FRAMEBUFFER, 0);
                            (gl.viewport)(0, 0, cur_w, cur_h);
                        }
                    }

                    GlOp::RRect { x, y, w, h, radius, bg, border, border_w, glass, specular } => {
                        if prog_rrect != 0 && *w > 0.0 && *h > 0.0 {
                            (gl.enable)(GL_BLEND);
                            (gl.blend_func)(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
                            (gl.use_program)(prog_rrect);
                            (gl.active_texture)(GL_TEXTURE0);
                            (gl.bind_texture)(GL_TEXTURE_2D, tex_b1);
                            (gl.uniform1i)(uloc(&gl, prog_rrect, b"u_blur_tex\0"), 0);
                            (gl.uniform2f)(uloc(&gl, prog_rrect, b"u_viewport\0"), cur_w as f32, cur_h as f32);
                            (gl.uniform4f)(uloc(&gl, prog_rrect, b"u_rect\0"), x * density, y * density, w * density, h * density);
                            (gl.uniform4f)(uloc(&gl, prog_rrect, b"u_bg\0"), bg[0], bg[1], bg[2], bg[3]);
                            (gl.uniform4f)(uloc(&gl, prog_rrect, b"u_border\0"), border[0], border[1], border[2], border[3]);
                            (gl.uniform4f)(uloc(&gl, prog_rrect, b"u_style\0"), radius * density, border_w * density, *glass, *specular);
                            (gl.bind_vertex_array)(quad_vao);
                            (gl.draw_arrays)(GL_TRIANGLE_STRIP, 0, 4);
                        }
                    }

                    GlOp::Text { x, y, size, color, text } => {
                        if prog_text != 0 && !text.is_empty() {
                            let (cols, rows, adv) = atlas_metrics;
                            let cell_u = 1.0 / (cols as f32);
                            let cell_v = 1.0 / (rows as f32);
                            let h_px = size * density * 1.18;
                            let w_px = h_px;
                            let mut verts: Vec<f32> = Vec::with_capacity(text.len() * 24);
                            let mut cx = x * density;
                            let cy = y * density;
                            for ch in text.chars() {
                                let code = ch as u32;
                                let idx = if (32..=127).contains(&code) { (code - 32) as usize } else { 0 };
                                let gx = (idx as i32) % cols;
                                let gy = (idx as i32) / cols;
                                let u0 = (gx as f32) * cell_u;
                                let v0 = (gy as f32) * cell_v;
                                let u1 = u0 + cell_u;
                                let v1 = v0 + cell_v;
                                let x0 = cx; let y0 = cy;
                                let x1 = cx + w_px; let y1 = cy + h_px;
                                verts.extend_from_slice(&[
                                    x0, y0, u0, v0,  x1, y0, u1, v0,  x1, y1, u1, v1,
                                    x0, y0, u0, v0,  x1, y1, u1, v1,  x0, y1, u0, v1,
                                ]);
                                cx += h_px * adv[idx];
                            }
                            if !verts.is_empty() {
                                (gl.enable)(GL_BLEND);
                                (gl.blend_func)(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
                                (gl.use_program)(prog_text);
                                (gl.active_texture)(GL_TEXTURE0);
                                (gl.bind_texture)(GL_TEXTURE_2D, atlas_tex);
                                (gl.uniform1i)(uloc(&gl, prog_text, b"u_atlas\0"), 0);
                                (gl.uniform2f)(uloc(&gl, prog_text, b"u_viewport\0"), cur_w as f32, cur_h as f32);
                                (gl.uniform4f)(uloc(&gl, prog_text, b"u_color\0"), color[0], color[1], color[2], color[3]);
                                (gl.bind_vertex_array)(text_vao);
                                (gl.bind_buffer)(GL_ARRAY_BUFFER, text_vbo);
                                (gl.buffer_data)(GL_ARRAY_BUFFER, (verts.len() * 4) as isize, verts.as_ptr() as *const c_void, GL_DYNAMIC_DRAW);
                                (gl.draw_arrays)(GL_TRIANGLES, 0, (verts.len() / 4) as GLsizei);
                            }
                        }
                    }

                    GlOp::Clip { x, y, w, h } => {
                        let sx = (x * density) as i32;
                        let sw = (w * density).max(0.0) as i32;
                        let sh = (h * density).max(0.0) as i32;
                        let sy = cur_h - ((y * density) as i32) - sh;
                        (gl.enable)(GL_SCISSOR_TEST);
                        (gl.scissor)(sx.max(0), sy.max(0), sw, sh);
                    }

                    GlOp::Unclip => {
                        (gl.disable)(GL_SCISSOR_TEST);
                    }
                }
            }

            let _ = prog_blit;
            (egl.swap_buffers)(dpy, surf);
            FRAME_COUNT.fetch_add(1, Ordering::Relaxed);
        }

        (egl.make_current)(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        (egl.destroy_surface)(dpy, surf);
        (egl.destroy_context)(dpy, ctx);
    }
}

fn fnv64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

// ── Enchant `ec.gl/*` Host Primitive Dispatch ───────────────────────────────

fn val_items(v: &Value) -> Vec<Value> {
    let mut out = Vec::new();
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Vec(xs) => out.extend(xs.iter().cloned()),
            HeapPayload::Cons(_, _) => {
                let mut cur = v.clone();
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        out.push(hd.clone());
                        cur = tl.clone();
                    } else {
                        break;
                    }
                }
            }
            _ => {}
        }
    }
    out
}

fn val_f32(v: Option<&Value>, def: f32) -> f32 {
    match v {
        Some(x) => x.as_float().map(|f| f as f32).or_else(|| x.as_int().map(|i| i as f32)).unwrap_or(def),
        None => def,
    }
}

fn val_vec4(v: Option<&Value>, def: [f32; 4]) -> [f32; 4] {
    if let Some(x) = v {
        let items = val_items(x);
        if items.len() >= 4 {
            return [
                val_f32(Some(&items[0]), def[0]),
                val_f32(Some(&items[1]), def[1]),
                val_f32(Some(&items[2]), def[2]),
                val_f32(Some(&items[3]), def[3]),
            ];
        }
    }
    def
}

fn map_get(m: &Value, kw: &str) -> Option<Value> {
    let v = m.map_get(&Value::keyword(kw));
    if v.is_nil() { None } else { Some(v) }
}

fn parse_gl_ops(val: &Value) -> Vec<GlOp> {
    let mut out = Vec::new();
    for item in val_items(val) {
        let Some(op_val) = map_get(&item, "op") else { continue; };
        let op_name = op_val
            .as_atom()
            .map(|a| crate::value::atom_name(a).to_string())
            .or_else(|| op_val.as_str_owned())
            .unwrap_or_default();
        match op_name.as_str() {
            "shader" => {
                let glsl = map_get(&item, "glsl").and_then(|v| v.as_str_owned()).unwrap_or_default();
                let mut uniforms = Vec::new();
                if let Some(uv) = map_get(&item, "uniforms") {
                    for r in val_items(&uv) {
                        let fs = val_items(&r);
                        if !fs.is_empty() {
                            for f in fs { uniforms.push(val_f32(Some(&f), 0.0)); }
                        } else {
                            uniforms.push(val_f32(Some(&r), 0.0));
                        }
                    }
                }
                out.push(GlOp::Shader { glsl, uniforms });
            }
            "blur" => {
                out.push(GlOp::Blur { radius: val_f32(map_get(&item, "radius").as_ref(), 2.5) });
            }
            "rrect" => {
                out.push(GlOp::RRect {
                    x: val_f32(map_get(&item, "x").as_ref(), 0.0),
                    y: val_f32(map_get(&item, "y").as_ref(), 0.0),
                    w: val_f32(map_get(&item, "w").as_ref(), 0.0),
                    h: val_f32(map_get(&item, "h").as_ref(), 0.0),
                    radius: val_f32(map_get(&item, "radius").as_ref(), 0.0),
                    bg: val_vec4(map_get(&item, "bg").as_ref(), [0.0, 0.0, 0.0, 0.0]),
                    border: val_vec4(map_get(&item, "border").as_ref(), [0.0, 0.0, 0.0, 0.0]),
                    border_w: val_f32(map_get(&item, "border-w").as_ref(), 0.0),
                    glass: val_f32(map_get(&item, "glass").as_ref(), 0.0),
                    specular: val_f32(map_get(&item, "specular").as_ref(), 0.0),
                });
            }
            "text" => {
                let text = map_get(&item, "text").and_then(|v| v.as_str_owned()).unwrap_or_default();
                out.push(GlOp::Text {
                    x: val_f32(map_get(&item, "x").as_ref(), 0.0),
                    y: val_f32(map_get(&item, "y").as_ref(), 0.0),
                    size: val_f32(map_get(&item, "size").as_ref(), 15.0),
                    color: val_vec4(map_get(&item, "color").as_ref(), [1.0, 1.0, 1.0, 1.0]),
                    text,
                });
            }
            "clip" => {
                out.push(GlOp::Clip {
                    x: val_f32(map_get(&item, "x").as_ref(), 0.0),
                    y: val_f32(map_get(&item, "y").as_ref(), 0.0),
                    w: val_f32(map_get(&item, "w").as_ref(), 0.0),
                    h: val_f32(map_get(&item, "h").as_ref(), 0.0),
                });
            }
            "unclip" => out.push(GlOp::Unclip),
            _ => {}
        }
    }
    out
}

pub fn eval_gl_prim(name: &str, args: &[Value]) -> Option<Result<Value, String>> {
    match name {
        "ec.gl/submit!" => {
            if args.is_empty() {
                return Some(Err("ec.gl/submit! expects (ops-vec)".into()));
            }
            let ops = parse_gl_ops(&args[0]);
            let count = ops.len() as i64;
            let mut st = state().lock().unwrap();
            st.ops = ops;
            Some(Ok(Value::int(count)))
        }
        "ec.gl/metrics" => {
            let st = state().lock().unwrap();
            let d = st.density.max(0.1) as f64;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("width"), Value::float((st.width_px as f64) / d));
            m = m.map_assoc(Value::keyword("height"), Value::float((st.height_px as f64) / d));
            m = m.map_assoc(Value::keyword("width-px"), Value::int(st.width_px as i64));
            m = m.map_assoc(Value::keyword("height-px"), Value::int(st.height_px as i64));
            m = m.map_assoc(Value::keyword("density"), Value::float(d));
            m = m.map_assoc(Value::keyword("frames"), Value::int(FRAME_COUNT.load(Ordering::Relaxed) as i64));
            m = m.map_assoc(Value::keyword("attached?"), Value::bool(st.attached));
            Some(Ok(m))
        }
        "ec.gl/measure-text" => {
            if args.len() < 2 {
                return Some(Err("ec.gl/measure-text expects (text size)".into()));
            }
            let s = args[0].as_str_owned().unwrap_or_default();
            let sz = val_f32(Some(&args[1]), 15.0) * 1.18;
            let st = state().lock().unwrap();
            let mut w = 0.0f32;
            for ch in s.chars() {
                let code = ch as u32;
                let idx = if (32..=127).contains(&code) { (code - 32) as usize } else { 0 };
                w += sz * st.atlas.advances[idx];
            }
            Some(Ok(Value::float(w as f64)))
        }
        _ => None,
    }
}
