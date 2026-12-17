//! `gl_ec.rs` — Unified Zero-Crate OpenGL ES 3.0 Engine for Android & Wayland `ecwm`.
//!
//! One single Rust renderer driving BOTH:
//!   * Android (`ANativeWindow` from bare `SurfaceView` — ZERO Jetpack Compose!)
//!   * Linux Wayland `ecwm` (`wl_egl_window` / DRM GBM `EGLSurface`)
//!
//! 4-Pass 60/120 FPS GPU Pipeline:
//!   Pass 1: Custom `#version 300 es` living backdrop shader with smooth 450ms uniform
//!           crossfade + live fingertip `u_touch` ripple -> FBO 0 + screen
//!   Pass 2: 2-pass Dual-Kawase optical frosted-glass backdrop blur (FBO 0 -> FBO 2 -> FBO 1)
//!   Pass 3: SDF rounded-rectangle uber-shader (subpixel AA, frosted blur from FBO 1,
//!           CARI Frutiger Aero specular top rim, live touch press glow, hairline border)
//!   Pass 4: Crisp Native-DPI Shaped Text Texture Cache (LRU RGBA8 textures rasterized at
//!           exact `size * density` px for full Unicode, Arabic RTL, Color Emoji & exact
//!           font weights; falls back seamlessly to built-in glyph atlas on headless Linux)

use crate::value::{HeapPayload, Value};
use std::collections::HashMap;
use std::ffi::{CString, c_char, c_int, c_void};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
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
const GL_ELEMENT_ARRAY_BUFFER: GLenum = 0x8893;
const GL_UNIFORM_BUFFER: GLenum = 0x8A11;
const GL_STATIC_DRAW: GLenum = 0x88E4;
const GL_DYNAMIC_DRAW: GLenum = 0x88E8;
const GL_UNSIGNED_INT: GLenum = 0x1405;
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
const GL_ONE: GLenum = 0x0001;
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
    draw_elements: unsafe extern "C" fn(GLenum, GLsizei, GLenum, *const c_void),
    gen_textures: unsafe extern "C" fn(GLsizei, *mut GLuint),
    delete_textures: unsafe extern "C" fn(GLsizei, *const GLuint),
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
            draw_elements: load_sym(lib, "glDrawElements")?,
            gen_textures: load_sym(lib, "glGenTextures")?,
            delete_textures: load_sym(lib, "glDeleteTextures")?,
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

// ── Native-DPI Text Rasterizer Hook (Android Typeface/Emoji/Arabic or Linux) ─

pub type TextRasterizerFn = fn(text: &str, size_px: i32, weight: i32, argb: i32) -> Option<(i32, i32, Vec<u8>)>;

static TEXT_RASTERIZER: OnceLock<Mutex<Option<TextRasterizerFn>>> = OnceLock::new();

pub fn set_text_rasterizer(f: TextRasterizerFn) {
    let m = TEXT_RASTERIZER.get_or_init(|| Mutex::new(None));
    *m.lock().unwrap() = Some(f);
}

fn call_text_rasterizer(text: &str, size_px: i32, weight: i32, argb: i32) -> Option<(i32, i32, Vec<u8>)> {
    let f = *TEXT_RASTERIZER.get_or_init(|| Mutex::new(None)).lock().unwrap();
    f.and_then(|cb| cb(text, size_px, weight, argb))
        .or_else(|| crate::ft_font::rasterize_text_rgba(text, size_px, weight, argb))
}

// ── Display List Opcodes (Canonical 7-Op GPU IR) ───────────────────────────

#[derive(Clone, Debug)]
pub enum GlOp {
    Shader {
        glsl: String,
        uniforms: Vec<f32>,
        rect: Option<[f32; 4]>,
        textures: Vec<u64>,
    },
    Blur {
        radius: f32,
    },
    PushLayer {
        matrix: [f32; 6],
        opacity: f32,
        render_target: u64,
    },
    PopLayer,
    RRect {
        id: u64,
        stiffness: f32,
        damping: f32,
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
    Mesh {
        vertices: Vec<f32>,
        indices: Vec<u32>,
        color: [f32; 4],
    },
    Image {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        uv: [f32; 4],
        radius: f32,
        opacity: f32,
        tex_id: u64,
        render_target: u64,
    },
    Text {
        id: u64,
        stiffness: f32,
        damping: f32,
        x: f32,
        y: f32,
        size: f32,
        weight: i32, // 0=light, 1=normal, 2=medium/semibold, 3=bold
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
struct StagedTexture {
    w: i32,
    h: i32,
    rgba: Vec<u8>,
    version: u64,
}

#[derive(Clone)]
pub struct FontAtlasData {
    pub pixels: Vec<u8>,
    pub width: i32,
    pub height: i32,
    pub cols: i32,
    pub rows: i32,
    pub advances: [f32; 96],
    pub version: u64,
}

impl Default for FontAtlasData {
    fn default() -> Self {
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
        Self { pixels, width: w, height: h, cols, rows, advances: [0.58; 96], version: 1 }
    }
}

#[derive(Clone, Copy)]
struct TouchMotion {
    x_dp: f32,
    y_dp: f32,
    down: bool,
    energy: f32,
    ripple_t: f32,
}

struct SharedGlState {
    ops: Vec<GlOp>,
    width_px: i32,
    height_px: i32,
    density: f32,
    atlas: FontAtlasData,
    attached: bool,
    touch: TouchMotion,
    next_tex_id: u64,
    textures: HashMap<u64, StagedTexture>,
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
            attached: false,
            touch: TouchMotion { x_dp: 180.0, y_dp: 390.0, down: false, energy: 0.0, ripple_t: 10.0 },
            next_tex_id: 1,
            textures: HashMap::new(),
        })
    })
}

// ── Public Lifecycle & Touch API ────────────────────────────────────────────

pub fn on_touch(action: i32, x_dp: f32, y_dp: f32) {
    let mut st = state().lock().unwrap();
    st.touch.x_dp = x_dp;
    st.touch.y_dp = y_dp;
    match action {
        0 => { st.touch.down = true; st.touch.energy = 1.0; st.touch.ripple_t = 0.0; }
        1 => { st.touch.down = true; st.touch.energy = 0.9; }
        _ => { st.touch.down = false; }
    }
}

pub fn upload_font_atlas(pixels: Vec<u8>, width: i32, height: i32, cols: i32, rows: i32, advances_slice: &[f32]) {
    let mut st = state().lock().unwrap();
    let mut adv = [0.55f32; 96];
    for (i, v) in advances_slice.iter().take(96).enumerate() {
        adv[i] = if *v > 0.05 && *v < 2.0 { *v } else { 0.55 };
    }
    let next_ver = st.atlas.version + 1;
    st.atlas = FontAtlasData { pixels, width, height, cols: cols.max(1), rows: rows.max(1), advances: adv, version: next_ver };
}

pub fn resize_viewport(width_px: i32, height_px: i32, density: f32) {
    let mut st = state().lock().unwrap();
    if width_px > 0 && height_px > 0 {
        st.width_px = width_px;
        st.height_px = height_px;
        if density > 0.1 { st.density = density; }
    }
}

pub fn detach_native_window() {
    RENDER_RUNNING.store(false, Ordering::SeqCst);
    let mut st = state().lock().unwrap();
    st.attached = false;
}

pub fn attach_native_window(window_ptr: usize, width_px: i32, height_px: i32, density: f32) -> bool {
    detach_native_window();
    std::thread::sleep(std::time::Duration::from_millis(20));
    {
        let mut st = state().lock().unwrap();
        st.width_px = width_px.max(1);
        st.height_px = height_px.max(1);
        st.density = if density > 0.1 { density } else { 1.0 };
        st.attached = true;
    }
    RENDER_RUNNING.store(true, Ordering::SeqCst);
    std::thread::Builder::new()
        .name("enchant-gl".into())
        .spawn(move || { run_gl_loop(window_ptr as *mut c_void); })
        .is_ok()
}

// ── Built-in GLSL ES 3.0 Shaders ────────────────────────────────────────────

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

const RRECT_VS: &str = "\
#version 300 es
in vec2 a_pos;
uniform vec4 u_rect;
uniform vec2 u_viewport;
uniform vec4 u_style;
out vec2 v_local;
out vec2 v_screen_uv;
out vec2 v_px;
void main() {
  float pad = (u_style.x > 6.0 && u_style.z > 0.15) ? 18.0 : 2.0;
  vec2 expRect = u_rect.zw + vec2(pad * 2.0);
  vec2 uv01 = a_pos * 0.5 + 0.5;
  vec2 px = (u_rect.xy - vec2(pad)) + uv01 * expRect;
  vec2 ndc = vec2((px.x / u_viewport.x) * 2.0 - 1.0,
                  1.0 - (px.y / u_viewport.y) * 2.0);
  gl_Position = vec4(ndc, 0.0, 1.0);
  v_local = px - (u_rect.xy + u_rect.zw * 0.5);
  v_screen_uv = vec2(px.x / u_viewport.x, 1.0 - (px.y / u_viewport.y));
  v_px = px;
}\0";

/// SDF Rounded-Rect Uber-Shader with Dual-Kawase Frosted Glass, Soft Ambient Elevation Shadow,
/// Silky CARI Top-Rim Catchlight, Crisp Retina Hairline Borders, and Live Touch Glow.
const RRECT_FS: &str = "\
#version 300 es
precision highp float;
in vec2 v_local;
in vec2 v_screen_uv;
in vec2 v_px;
out vec4 fragColor;
uniform sampler2D u_blur_tex;
uniform vec4 u_rect;
uniform vec4 u_bg;
uniform vec4 u_border;
uniform vec4 u_style;      // radius_px, border_w_px, glass_amt, specular_amt
uniform vec4 u_touch;      // touch_x_px, touch_y_px, energy, ripple_t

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
  float aa = 0.85;
  float alphaMask = 1.0 - smoothstep(-aa, aa, d);

  // Soft ambient elevation shadow behind elevated glass cards & pills
  float shadowA = 0.0;
  if (r > 6.0 && glass > 0.15 && d > -1.0) {
    float ds = sdRoundedBox(v_local - vec2(0.0, 5.0), halfSize - vec2(1.0), r);
    shadowA = exp(-max(ds, 0.0) * 0.14) * 0.28 * (1.0 - alphaMask);
  }
  if (alphaMask <= 0.002 && shadowA <= 0.002) discard;

  vec3 blurred = texture(u_blur_tex, clamp(v_screen_uv, 0.002, 0.998)).rgb;
  // Blend frosted backdrop with tinted glass surface
  vec3 fillRgb = mix(u_bg.rgb, mix(blurred * 1.06, u_bg.rgb, clamp(u_bg.a * 0.88, 0.0, 1.0)), glass);
  float fillA = mix(u_bg.a, max(u_bg.a, 0.92), glass);

  // Subtle vertical luminous depth + silky top-rim catchlight (no harsh white bar)
  float topY = clamp(1.0 - (v_local.y + halfSize.y) / max(1.0, u_rect.w), 0.0, 1.0);
  fillRgb += vec3(pow(topY, 10.0) * spec * 0.14 + topY * spec * 0.03);

  // Live fingertip specular bloom when touching near/inside this glass surface
  if (u_touch.z > 0.01) {
    float dist = length(v_px - u_touch.xy) / max(120.0, min(u_rect.z, u_rect.w) * 1.4);
    float touchGlow = exp(-dist * dist * 2.2) * u_touch.z * 0.18;
    fillRgb += vec3(touchGlow);
  }

  vec3 outRgb = fillRgb;
  float outA = fillA;
  if (bw > 0.0 && u_border.a > 0.001) {
    float effBw = max(bw, 1.0);
    float borderMask = smoothstep(-effBw - aa, -effBw + aa, d) * alphaMask;
    // Delicate top-edge specular rim highlight along the border itself
    float topBoost = 1.0 + pow(topY, 4.0) * spec * 1.1;
    vec3 bCol = min(u_border.rgb * topBoost, vec3(1.0));
    outRgb = mix(outRgb, bCol, borderMask * u_border.a);
    outA = max(outA, borderMask * u_border.a);
  }

  // Composite card over soft ambient drop shadow
  float finalA = outA * alphaMask + shadowA * (1.0 - outA * alphaMask);
  vec3 finalRgb = (finalA > 0.001) ? (outRgb * (outA * alphaMask) / finalA) : vec3(0.0);
  fragColor = vec4(finalRgb, finalA);
}\0";

const TEXT_VS: &str = "\
#version 300 es
in vec4 a_vert;
uniform vec2 u_viewport;
out vec2 v_uv;
void main() {
  vec2 ndc = vec2((a_vert.x / u_viewport.x) * 2.0 - 1.0,
                  1.0 - (a_vert.y / u_viewport.y) * 2.0);
  gl_Position = vec4(ndc, 0.0, 1.0);
  v_uv = a_vert.zw;
}\0";

const TEXT_ALPHA_FS: &str = "\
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

/// Direct 1:1 RGBA8 texture shader for crisp Native-DPI shaped text runs (Unicode, Arabic RTL, Color Emoji!)
const TEXT_RGBA_FS: &str = "\
#version 300 es
precision mediump float;
in vec2 v_uv;
out vec4 fragColor;
uniform sampler2D u_tex;
void main() {
  vec4 c = texture(u_tex, v_uv);
  if (c.a < 0.01) discard;
  fragColor = c;
}\0";

/// 2D affine-transformed indexed triangle mesh shader (`GlOp::Mesh`) for vector paths,
/// chamfered polygons, icons, charts, and HD-2D game geometry.
const MESH_VS: &str = "\
#version 300 es
in vec2 a_pos;
uniform vec2 u_viewport;
uniform vec4 u_mat_ab;   // a, b, c, d
uniform vec2 u_mat_t;    // tx, ty
void main() {
  vec2 tp = vec2(u_mat_ab.x * a_pos.x + u_mat_ab.z * a_pos.y + u_mat_t.x,
                 u_mat_ab.y * a_pos.x + u_mat_ab.w * a_pos.y + u_mat_t.y);
  vec2 ndc = vec2((tp.x / u_viewport.x) * 2.0 - 1.0,
                  1.0 - (tp.y / u_viewport.y) * 2.0);
  gl_Position = vec4(ndc, 0.0, 1.0);
}\0";

const MESH_FS: &str = "\
#version 300 es
precision mediump float;
out vec4 fragColor;
uniform vec4 u_color;
void main() {
  fragColor = u_color;
}\0";

/// SDF rounded-corner textured image / offscreen FBO quad shader (`GlOp::Image`).
const IMAGE_FS: &str = "\
#version 300 es
precision highp float;
in vec2 v_uv;
out vec4 fragColor;
uniform sampler2D u_tex;
uniform vec2 u_size;
uniform float u_radius;
uniform float u_opacity;
void main() {
  vec2 halfS = u_size * 0.5;
  vec2 p = (v_uv - 0.5) * u_size;
  float r = min(u_radius, min(halfS.x, halfS.y));
  vec2 q = abs(p) - halfS + vec2(r);
  float d = min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
  float mask = 1.0 - smoothstep(-0.85, 0.85, d);
  if (mask <= 0.002) discard;
  vec4 c = texture(u_tex, v_uv);
  fragColor = vec4(c.rgb, c.a * mask * u_opacity);
}\0";

// ── GL Helpers ──────────────────────────────────────────────────────────────

unsafe fn compile_program(gl: &GlApi, vs_src: &str, fs_src: &str) -> GLuint {
    unsafe fn sh(gl: &GlApi, kind: GLenum, src: &str) -> GLuint {
        let id = unsafe { (gl.create_shader)(kind) };
        let cs = if src.ends_with('\0') { None } else { CString::new(src).ok() };
        let ptr = match &cs {
            Some(c) => c.as_ptr(),
            None => src.as_ptr() as *const c_char,
        };
        unsafe {
            (gl.shader_source)(id, 1, &ptr, std::ptr::null());
            (gl.compile_shader)(id);
            let mut ok: GLint = 0;
            (gl.get_shaderiv)(id, GL_COMPILE_STATUS, &mut ok);
            if ok != 0 { id } else { (gl.delete_shader)(id); 0 }
        }
    }
    let vs = unsafe { sh(gl, GL_VERTEX_SHADER, vs_src) };
    if vs == 0 { return 0; }
    let fs = unsafe { sh(gl, GL_FRAGMENT_SHADER, fs_src) };
    if fs == 0 { unsafe { (gl.delete_shader)(vs) }; return 0; }
    unsafe {
        let p = (gl.create_program)();
        (gl.attach_shader)(p, vs);
        (gl.attach_shader)(p, fs);
        (gl.bind_attrib_location)(p, 0, b"a_pos\0".as_ptr() as *const c_char);
        (gl.link_program)(p);
        let mut ok: GLint = 0;
        (gl.get_programiv)(p, GL_LINK_STATUS, &mut ok);
        (gl.delete_shader)(vs);
        (gl.delete_shader)(fs);
        if ok == 0 { (gl.delete_program)(p); return 0; }
        let bi = (gl.get_uniform_block_index)(p, b"Uniforms\0".as_ptr() as *const c_char);
        if bi != GL_INVALID_INDEX { (gl.uniform_block_binding)(p, bi, 0); }
        p
    }
}

unsafe fn create_fbo_tex(gl: &GlApi, w: i32, h: i32) -> (GLuint, GLuint) {
    let mut fbo = 0u32; let mut tex = 0u32;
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

// ── Native-DPI Shaped Text LRU Cache ────────────────────────────────────────

#[derive(Hash, Eq, PartialEq, Clone)]
struct TextCacheKey {
    text: String,
    size_px: i32,
    weight: i32,
    argb: i32,
}

struct CachedTextTex {
    tex: GLuint,
    w_px: i32,
    h_px: i32,
    last_used: u64,
}

#[derive(Clone, Copy)]
struct RectSpring {
    x: f32, y: f32, w: f32, h: f32, a: f32,
    vx: f32, vy: f32, vw: f32, vh: f32, va: f32,
    last_frame: u64,
}

impl RectSpring {
    fn new(x: f32, y: f32, w: f32, h: f32, frame: u64) -> Self {
        Self { x, y, w, h, a: 0.0, vx: 0.0, vy: 0.0, vw: 0.0, vh: 0.0, va: 0.0, last_frame: frame }
    }
    fn step(&mut self, tx: f32, ty: f32, tw: f32, th: f32, k: f32, c: f32, dt: f32, frame: u64) {
        self.last_frame = frame;
        let sub_dt = (dt * 0.5).min(0.016);
        for _ in 0..2 {
            let ax = k * (tx - self.x) - c * self.vx;
            let ay = k * (ty - self.y) - c * self.vy;
            let aw = k * (tw - self.w) - c * self.vw;
            let ah = k * (th - self.h) - c * self.vh;
            let aa = k * (1.0 - self.a) - c * self.va;
            self.vx += ax * sub_dt; self.x += self.vx * sub_dt;
            self.vy += ay * sub_dt; self.y += self.vy * sub_dt;
            self.vw += aw * sub_dt; self.w += self.vw * sub_dt;
            self.vh += ah * sub_dt; self.h += self.vh * sub_dt;
            self.va += aa * sub_dt; self.a += self.va * sub_dt;
        }
        self.a = self.a.clamp(0.0, 1.0);
    }
}

fn rgba_to_argb_i32(c: [f32; 4]) -> i32 {
    let a = (c[3].clamp(0.0, 1.0) * 255.0) as u32;
    let r = (c[0].clamp(0.0, 1.0) * 255.0) as u32;
    let g = (c[1].clamp(0.0, 1.0) * 255.0) as u32;
    let b = (c[2].clamp(0.0, 1.0) * 255.0) as u32;
    ((a << 24) | (r << 16) | (g << 8) | b) as i32
}

// ── Main 60/120 FPS Render Loop ─────────────────────────────────────────────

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
        if (egl.choose_config)(dpy, cfg_attrs.as_ptr(), &mut cfg, 1, &mut num) == 0 || num == 0 { return; }
        let ctx_attrs = [EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE];
        let ctx = (egl.create_context)(dpy, cfg, EGL_NO_CONTEXT, ctx_attrs.as_ptr());
        if ctx == EGL_NO_CONTEXT { return; }
        let surf = (egl.create_window_surface)(dpy, cfg, native_win, std::ptr::null());
        if surf == EGL_NO_SURFACE { (egl.destroy_context)(dpy, ctx); return; }
        if (egl.make_current)(dpy, surf, surf, ctx) == 0 {
            (egl.destroy_surface)(dpy, surf); (egl.destroy_context)(dpy, ctx); return;
        }
        let _ = (egl.swap_interval)(dpy, 1);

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

        let mut text_vbo = 0u32; let mut text_vao = 0u32;
        (gl.gen_buffers)(1, &mut text_vbo);
        (gl.gen_vertex_arrays)(1, &mut text_vao);
        (gl.bind_vertex_array)(text_vao);
        (gl.bind_buffer)(GL_ARRAY_BUFFER, text_vbo);
        (gl.enable_vertex_attrib_array)(0);
        (gl.vertex_attrib_pointer)(0, 4, GL_FLOAT, 0, 16, std::ptr::null());

        let prog_blur = compile_program(&gl, PASSTHROUGH_VS, KAWASE_BLUR_FS);
        let prog_rrect = compile_program(&gl, RRECT_VS, RRECT_FS);
        let prog_text_alpha = compile_program(&gl, TEXT_VS, TEXT_ALPHA_FS);
        let prog_text_rgba = compile_program(&gl, TEXT_VS, TEXT_RGBA_FS);
        let prog_mesh = compile_program(&gl, MESH_VS, MESH_FS);
        let prog_image = compile_program(&gl, TEXT_VS, IMAGE_FS);

        let mut mesh_vbo = 0u32; let mut mesh_ebo = 0u32; let mut mesh_vao = 0u32;
        (gl.gen_buffers)(1, &mut mesh_vbo);
        (gl.gen_buffers)(1, &mut mesh_ebo);
        (gl.gen_vertex_arrays)(1, &mut mesh_vao);
        (gl.bind_vertex_array)(mesh_vao);
        (gl.bind_buffer)(GL_ARRAY_BUFFER, mesh_vbo);
        (gl.enable_vertex_attrib_array)(0);
        (gl.vertex_attrib_pointer)(0, 2, GL_FLOAT, 0, 8, std::ptr::null());

        let mut atlas_tex = 0u32;
        (gl.gen_textures)(1, &mut atlas_tex);
        let mut uploaded_atlas_ver = 0u64;

        let mut text_cache: HashMap<TextCacheKey, CachedTextTex> = HashMap::new();
        let mut gpu_textures: HashMap<u64, (GLuint, u64)> = HashMap::new();
        let mut rt_fbos: HashMap<u64, (GLuint, GLuint, i32, i32)> = HashMap::new();
        let mut shader_cache: HashMap<u64, GLuint> = HashMap::new();
        let mut springs: HashMap<u64, RectSpring> = HashMap::new();
        let mut smooth_uniforms: Vec<f32> = Vec::new();

        let mut cur_w = 1080; let mut cur_h = 2340;
        let (mut fbo_bg, mut tex_bg) = create_fbo_tex(&gl, cur_w / 2, cur_h / 2);
        let (mut fbo_b1, mut tex_b1) = create_fbo_tex(&gl, cur_w / 4, cur_h / 4);
        let (mut fbo_b2, mut tex_b2) = create_fbo_tex(&gl, cur_w / 4, cur_h / 4);

        let t0 = Instant::now();
        let mut prev_t = 0.0f32;

        while RENDER_RUNNING.load(Ordering::Relaxed) {
            let sec = t0.elapsed().as_secs_f32();
            let dt = (sec - prev_t).clamp(0.001, 0.05);
            prev_t = sec;
            let frame_id = FRAME_COUNT.fetch_add(1, Ordering::Relaxed) + 1;

            let (ops, vw, vh, density, atlas_opt, touch_px, staged_texs) = {
                let mut st = state().lock().unwrap();
                let need_atlas = st.atlas.version != uploaded_atlas_ver;
                let a = if need_atlas { Some(st.atlas.clone()) } else { None };
                if !st.touch.down {
                    st.touch.energy = (st.touch.energy * (-dt * 5.5).exp()).max(0.0);
                    if st.touch.energy < 0.005 { st.touch.energy = 0.0; }
                }
                st.touch.ripple_t = (st.touch.ripple_t + dt).min(10.0);
                let tp = [
                    st.touch.x_dp * st.density,
                    st.touch.y_dp * st.density,
                    st.touch.energy,
                    st.touch.ripple_t,
                ];
                let mut dirty_t = Vec::new();
                for (&tid, tex) in &st.textures {
                    if gpu_textures.get(&tid).map(|(_, v)| *v) != Some(tex.version) {
                        dirty_t.push((tid, tex.clone()));
                    }
                }
                (st.ops.clone(), st.width_px, st.height_px, st.density, a, tp, dirty_t)
            };

            for (tid, stex) in staged_texs {
                let gl_tid = match gpu_textures.get(&tid) {
                    Some(&(existing, _)) => existing,
                    None => {
                        let mut nt = 0u32;
                        (gl.gen_textures)(1, &mut nt);
                        nt
                    }
                };
                (gl.bind_texture)(GL_TEXTURE_2D, gl_tid);
                (gl.pixel_storei)(GL_UNPACK_ALIGNMENT, 4);
                (gl.tex_image_2d)(GL_TEXTURE_2D, 0, GL_RGBA8 as GLint, stex.w.max(1), stex.h.max(1), 0, GL_RGBA, GL_UNSIGNED_BYTE, stex.rgba.as_ptr() as *const c_void);
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                gpu_textures.insert(tid, (gl_tid, stex.version));
            }

            if vw != cur_w || vh != cur_h {
                cur_w = vw.max(1); cur_h = vh.max(1);
                let (nbg, tbg) = create_fbo_tex(&gl, (cur_w / 2).max(1), (cur_h / 2).max(1));
                let (nb1, tb1) = create_fbo_tex(&gl, (cur_w / 4).max(1), (cur_h / 4).max(1));
                let (nb2, tb2) = create_fbo_tex(&gl, (cur_w / 4).max(1), (cur_h / 4).max(1));
                fbo_bg = nbg; tex_bg = tbg; fbo_b1 = nb1; tex_b1 = tb1; fbo_b2 = nb2; tex_b2 = tb2;
            }

            let atlas_metrics = {
                let st = state().lock().unwrap();
                (st.atlas.cols, st.atlas.rows, st.atlas.advances)
            };

            if let Some(atlas) = atlas_opt {
                uploaded_atlas_ver = atlas.version;
                (gl.bind_texture)(GL_TEXTURE_2D, atlas_tex);
                (gl.pixel_storei)(GL_UNPACK_ALIGNMENT, 1);
                (gl.tex_image_2d)(GL_TEXTURE_2D, 0, GL_R8 as GLint, atlas.width, atlas.height, 0, GL_RED, GL_UNSIGNED_BYTE, atlas.pixels.as_ptr() as *const c_void);
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            }

            let touch_uv = [
                (touch_px[0] / (cur_w as f32)).clamp(0.0, 1.0),
                1.0 - (touch_px[1] / (cur_h as f32)).clamp(0.0, 1.0),
                touch_px[2],
                touch_px[3],
            ];

            (gl.disable)(GL_SCISSOR_TEST);
            (gl.disable)(GL_BLEND);
            (gl.bind_framebuffer)(GL_FRAMEBUFFER, 0);
            (gl.viewport)(0, 0, cur_w, cur_h);
            (gl.clear_color)(0.012, 0.024, 0.055, 1.0);
            (gl.clear)(GL_COLOR_BUFFER_BIT);

            let mut layer_stack: Vec<([f32; 6], f32, GLuint)> = vec![([1.0, 0.0, 0.0, 1.0, 0.0, 0.0], 1.0, 0)];

            for op in &ops {
                let (cur_mat, cur_opacity, cur_fbo) = *layer_stack.last().unwrap();
                match op {
                    GlOp::PushLayer { matrix, opacity, render_target } => {
                        let [aa, ab, ac, ad, ax, ay] = cur_mat;
                        let [ba, bb, bc, bd, bx, by] = *matrix;
                        let combined = [
                            aa * ba + ac * bb, ab * ba + ad * bb,
                            aa * bc + ac * bd, ab * bc + ad * bd,
                            aa * bx + ac * by + ax, ab * bx + ad * by + ay,
                        ];
                        let next_op = (cur_opacity * *opacity).clamp(0.0, 1.0);
                        let next_fbo = if *render_target != 0 {
                            let entry = rt_fbos.entry(*render_target).or_insert_with(|| {
                                let (f, t) = create_fbo_tex(&gl, cur_w, cur_h);
                                (f, t, cur_w, cur_h)
                            });
                            (gl.bind_framebuffer)(GL_FRAMEBUFFER, entry.0);
                            (gl.viewport)(0, 0, entry.2, entry.3);
                            (gl.clear_color)(0.0, 0.0, 0.0, 0.0);
                            (gl.clear)(GL_COLOR_BUFFER_BIT);
                            entry.0
                        } else {
                            cur_fbo
                        };
                        layer_stack.push((combined, next_op, next_fbo));
                    }

                    GlOp::PopLayer => {
                        if layer_stack.len() > 1 {
                            layer_stack.pop();
                            let prev_fbo = layer_stack.last().unwrap().2;
                            (gl.bind_framebuffer)(GL_FRAMEBUFFER, prev_fbo);
                            (gl.viewport)(0, 0, cur_w, cur_h);
                        }
                    }

                    GlOp::Shader { glsl, uniforms, rect, textures } => {
                        if smooth_uniforms.len() != uniforms.len() {
                            smooth_uniforms = uniforms.clone();
                        } else if rect.is_none() {
                            let alpha = 1.0 - (-dt * 7.5).exp();
                            for (cur, tgt) in smooth_uniforms.iter_mut().zip(uniforms.iter()) {
                                *cur += (*tgt - *cur) * alpha;
                            }
                        } else {
                            smooth_uniforms = uniforms.clone();
                        }
                        let h = fnv64(glsl.as_bytes());
                        let prog = *shader_cache.entry(h).or_insert_with(|| compile_program(&gl, PASSTHROUGH_VS, glsl));
                        if prog != 0 {
                            (gl.enable)(GL_BLEND);
                            (gl.blend_func)(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
                            (gl.use_program)(prog);
                            let tl = uloc(&gl, prog, b"u_time\0");
                            if tl >= 0 { (gl.uniform1f)(tl, sec); }
                            let rl = uloc(&gl, prog, b"u_resolution\0");
                            if rl >= 0 {
                                let (rw, rh) = rect.map(|r| (r[2] * density, r[3] * density)).unwrap_or((cur_w as f32, cur_h as f32));
                                (gl.uniform2f)(rl, rw, rh);
                            }
                            let tu = uloc(&gl, prog, b"u_touch\0");
                            if tu >= 0 { (gl.uniform4f)(tu, touch_uv[0], touch_uv[1], touch_uv[2], touch_uv[3]); }
                            for (slot, &tid) in textures.iter().take(4).enumerate() {
                                if let Some(&(gl_t, _)) = gpu_textures.get(&tid) {
                                    (gl.active_texture)(GL_TEXTURE0 + (slot as u32));
                                    (gl.bind_texture)(GL_TEXTURE_2D, gl_t);
                                    let uname = format!("u_tex{}\0", slot);
                                    let loc = uloc(&gl, prog, uname.as_bytes());
                                    if loc >= 0 { (gl.uniform1i)(loc, slot as GLint); }
                                }
                            }
                            if !smooth_uniforms.is_empty() {
                                (gl.bind_buffer)(GL_UNIFORM_BUFFER, ubo);
                                (gl.buffer_data)(GL_UNIFORM_BUFFER, (smooth_uniforms.len() * 4) as isize, smooth_uniforms.as_ptr() as *const c_void, GL_DYNAMIC_DRAW);
                                (gl.bind_buffer_base)(GL_UNIFORM_BUFFER, 0, ubo);
                            }
                            (gl.bind_vertex_array)(quad_vao);
                            if let Some(r) = rect {
                                let rx = (r[0] * density) as i32;
                                let rw = (r[2] * density).max(1.0) as i32;
                                let rh = (r[3] * density).max(1.0) as i32;
                                let ry = cur_h - ((r[1] * density) as i32) - rh;
                                (gl.viewport)(rx, ry, rw, rh);
                                (gl.draw_arrays)(GL_TRIANGLE_STRIP, 0, 4);
                                (gl.viewport)(0, 0, cur_w, cur_h);
                            } else {
                                (gl.disable)(GL_BLEND);
                                (gl.bind_framebuffer)(GL_FRAMEBUFFER, fbo_bg);
                                (gl.viewport)(0, 0, (cur_w / 2).max(1), (cur_h / 2).max(1));
                                (gl.draw_arrays)(GL_TRIANGLE_STRIP, 0, 4);
                                (gl.bind_framebuffer)(GL_FRAMEBUFFER, cur_fbo);
                                (gl.viewport)(0, 0, cur_w, cur_h);
                                (gl.draw_arrays)(GL_TRIANGLE_STRIP, 0, 4);
                            }
                        }
                    }

                    GlOp::Mesh { vertices, indices, color } => {
                        if prog_mesh != 0 && !vertices.is_empty() && !indices.is_empty() {
                            let scaled: Vec<f32> = vertices.iter().map(|v| v * density).collect();
                            (gl.enable)(GL_BLEND);
                            (gl.blend_func)(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
                            (gl.use_program)(prog_mesh);
                            (gl.uniform2f)(uloc(&gl, prog_mesh, b"u_viewport\0"), cur_w as f32, cur_h as f32);
                            (gl.uniform4f)(uloc(&gl, prog_mesh, b"u_mat_ab\0"), cur_mat[0], cur_mat[1], cur_mat[2], cur_mat[3]);
                            (gl.uniform2f)(uloc(&gl, prog_mesh, b"u_mat_t\0"), cur_mat[4] * density, cur_mat[5] * density);
                            (gl.uniform4f)(uloc(&gl, prog_mesh, b"u_color\0"), color[0], color[1], color[2], color[3] * cur_opacity);
                            (gl.bind_vertex_array)(mesh_vao);
                            (gl.bind_buffer)(GL_ARRAY_BUFFER, mesh_vbo);
                            (gl.buffer_data)(GL_ARRAY_BUFFER, (scaled.len() * 4) as isize, scaled.as_ptr() as *const c_void, GL_DYNAMIC_DRAW);
                            (gl.bind_buffer)(GL_ELEMENT_ARRAY_BUFFER, mesh_ebo);
                            (gl.buffer_data)(GL_ELEMENT_ARRAY_BUFFER, (indices.len() * 4) as isize, indices.as_ptr() as *const c_void, GL_DYNAMIC_DRAW);
                            (gl.draw_elements)(GL_TRIANGLES, indices.len() as GLsizei, GL_UNSIGNED_INT, std::ptr::null());
                        }
                    }

                    GlOp::Image { x, y, w, h, uv, radius, opacity, tex_id, render_target } => {
                        let gl_tex_opt = if *render_target != 0 {
                            rt_fbos.get(render_target).map(|e| e.1)
                        } else {
                            gpu_textures.get(tex_id).map(|e| e.0)
                        };
                        if let Some(gl_t) = gl_tex_opt {
                            if prog_image != 0 && *w > 0.0 && *h > 0.0 {
                                let x0 = (x + cur_mat[4]) * density;
                                let y0 = (y + cur_mat[5]) * density;
                                let x1 = x0 + w * density;
                                let y1 = y0 + h * density;
                                let verts: [f32; 24] = [
                                    x0, y0, uv[0], uv[1],  x1, y0, uv[2], uv[1],  x1, y1, uv[2], uv[3],
                                    x0, y0, uv[0], uv[1],  x1, y1, uv[2], uv[3],  x0, y1, uv[0], uv[3],
                                ];
                                (gl.enable)(GL_BLEND);
                                (gl.blend_func)(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
                                (gl.use_program)(prog_image);
                                (gl.active_texture)(GL_TEXTURE0);
                                (gl.bind_texture)(GL_TEXTURE_2D, gl_t);
                                (gl.uniform1i)(uloc(&gl, prog_image, b"u_tex\0"), 0);
                                (gl.uniform2f)(uloc(&gl, prog_image, b"u_viewport\0"), cur_w as f32, cur_h as f32);
                                (gl.uniform2f)(uloc(&gl, prog_image, b"u_size\0"), w * density, h * density);
                                (gl.uniform1f)(uloc(&gl, prog_image, b"u_radius\0"), radius * density);
                                (gl.uniform1f)(uloc(&gl, prog_image, b"u_opacity\0"), (*opacity * cur_opacity).clamp(0.0, 1.0));
                                (gl.bind_vertex_array)(text_vao);
                                (gl.bind_buffer)(GL_ARRAY_BUFFER, text_vbo);
                                (gl.buffer_data)(GL_ARRAY_BUFFER, (verts.len() * 4) as isize, verts.as_ptr() as *const c_void, GL_DYNAMIC_DRAW);
                                (gl.draw_arrays)(GL_TRIANGLES, 0, 6);
                            }
                        }
                    }

                    GlOp::Blur { radius } => {
                        if prog_blur != 0 {
                            let bw = (cur_w / 4).max(1); let bh = (cur_h / 4).max(1);
                            (gl.disable)(GL_BLEND);
                            (gl.use_program)(prog_blur);
                            (gl.bind_vertex_array)(quad_vao);
                            (gl.active_texture)(GL_TEXTURE0);
                            (gl.uniform1i)(uloc(&gl, prog_blur, b"u_tex\0"), 0);
                            (gl.uniform2f)(uloc(&gl, prog_blur, b"u_texel\0"), 1.0 / (bw as f32), 1.0 / (bh as f32));
                            (gl.bind_framebuffer)(GL_FRAMEBUFFER, fbo_b2);
                            (gl.viewport)(0, 0, bw, bh);
                            (gl.bind_texture)(GL_TEXTURE_2D, tex_bg);
                            (gl.uniform1f)(uloc(&gl, prog_blur, b"u_offset\0"), radius.max(1.0));
                            (gl.draw_arrays)(GL_TRIANGLE_STRIP, 0, 4);
                            (gl.bind_framebuffer)(GL_FRAMEBUFFER, fbo_b1);
                            (gl.bind_texture)(GL_TEXTURE_2D, tex_b2);
                            (gl.uniform1f)(uloc(&gl, prog_blur, b"u_offset\0"), radius.max(1.0) * 1.8);
                            (gl.draw_arrays)(GL_TRIANGLE_STRIP, 0, 4);
                            (gl.bind_framebuffer)(GL_FRAMEBUFFER, 0);
                            (gl.viewport)(0, 0, cur_w, cur_h);
                        }
                    }

                    GlOp::RRect { id, stiffness, damping, x, y, w, h, radius, bg, border, border_w, glass, specular } => {
                        let (rx, ry, rw, rh, ra) = if *id != 0 && *stiffness > 0.0 {
                            let sp = springs.entry(*id).or_insert_with(|| RectSpring::new(*x, *y, *w, *h, frame_id));
                            sp.step(*x, *y, *w, *h, *stiffness, *damping, dt, frame_id);
                            (sp.x, sp.y, sp.w.max(0.0), sp.h.max(0.0), sp.a)
                        } else {
                            (*x, *y, *w, *h, 1.0)
                        };
                        if prog_rrect != 0 && rw > 0.0 && rh > 0.0 && ra > 0.005 {
                            (gl.enable)(GL_BLEND);
                            (gl.blend_func)(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
                            (gl.use_program)(prog_rrect);
                            (gl.active_texture)(GL_TEXTURE0);
                            (gl.bind_texture)(GL_TEXTURE_2D, tex_b1);
                            (gl.uniform1i)(uloc(&gl, prog_rrect, b"u_blur_tex\0"), 0);
                            (gl.uniform2f)(uloc(&gl, prog_rrect, b"u_viewport\0"), cur_w as f32, cur_h as f32);
                            (gl.uniform4f)(uloc(&gl, prog_rrect, b"u_rect\0"), rx * density, ry * density, rw * density, rh * density);
                            (gl.uniform4f)(uloc(&gl, prog_rrect, b"u_bg\0"), bg[0], bg[1], bg[2], bg[3] * ra);
                            (gl.uniform4f)(uloc(&gl, prog_rrect, b"u_border\0"), border[0], border[1], border[2], border[3] * ra);
                            (gl.uniform4f)(uloc(&gl, prog_rrect, b"u_style\0"), radius * density, border_w * density, *glass, *specular);
                            (gl.uniform4f)(uloc(&gl, prog_rrect, b"u_touch\0"), touch_px[0], touch_px[1], touch_px[2], touch_px[3]);
                            (gl.bind_vertex_array)(quad_vao);
                            (gl.draw_arrays)(GL_TRIANGLE_STRIP, 0, 4);
                        }
                    }

                    GlOp::Text { id, stiffness, damping, x, y, size, weight, color, text } => {
                        if text.is_empty() { continue; }
                        let (tx, ty, ta) = if *id != 0 && *stiffness > 0.0 {
                            let sp = springs.entry(*id).or_insert_with(|| RectSpring::new(*x, *y, 0.0, 0.0, frame_id));
                            sp.step(*x, *y, 0.0, 0.0, *stiffness, *damping, dt, frame_id);
                            (sp.x, sp.y, sp.a)
                        } else {
                            (*x, *y, 1.0)
                        };
                        if ta <= 0.005 { continue; }
                        let x = &tx;
                        let y = &ty;
                        let eff_color = [color[0], color[1], color[2], color[3] * ta];
                        let color = &eff_color;
                        let size_px = (size * density).round().max(8.0) as i32;
                        let argb = rgba_to_argb_i32(*color);
                        let key = TextCacheKey { text: text.clone(), size_px, weight: *weight, argb };

                        // 1. Try crisp Native-DPI RGBA8 texture cache (full Unicode, Arabic RTL, Color Emoji, exact weight!)
                        let mut drew_native = false;
                        if prog_text_rgba != 0 {
                            if !text_cache.contains_key(&key) {
                                if let Some((tw, th, rgba)) = call_text_rasterizer(text, size_px, *weight, argb) {
                                    // Evict oldest if cache exceeds 128 textures
                                    if text_cache.len() >= 128 {
                                        if let Some(oldest_k) = text_cache.iter().min_by_key(|(_, v)| v.last_used).map(|(k, _)| k.clone()) {
                                            if let Some(old) = text_cache.remove(&oldest_k) {
                                                (gl.delete_textures)(1, &old.tex);
                                            }
                                        }
                                    }
                                    let mut tid = 0u32;
                                    (gl.gen_textures)(1, &mut tid);
                                    (gl.bind_texture)(GL_TEXTURE_2D, tid);
                                    (gl.pixel_storei)(GL_UNPACK_ALIGNMENT, 4);
                                    (gl.tex_image_2d)(GL_TEXTURE_2D, 0, GL_RGBA8 as GLint, tw, th, 0, GL_RGBA, GL_UNSIGNED_BYTE, rgba.as_ptr() as *const c_void);
                                    (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                                    (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                                    (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                                    (gl.tex_parameteri)(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                                    text_cache.insert(key.clone(), CachedTextTex { tex: tid, w_px: tw, h_px: th, last_used: frame_id });
                                }
                            }
                            if let Some(entry) = text_cache.get_mut(&key) {
                                entry.last_used = frame_id;
                                let x0 = (x * density).round();
                                let y0 = (y * density).round();
                                let x1 = x0 + entry.w_px as f32;
                                let y1 = y0 + entry.h_px as f32;
                                let verts: [f32; 24] = [
                                    x0, y0, 0.0, 0.0,  x1, y0, 1.0, 0.0,  x1, y1, 1.0, 1.0,
                                    x0, y0, 0.0, 0.0,  x1, y1, 1.0, 1.0,  x0, y1, 0.0, 1.0,
                                ];
                                (gl.enable)(GL_BLEND);
                                (gl.blend_func)(GL_ONE, GL_ONE_MINUS_SRC_ALPHA); // Premultiplied RGBA8 from Android Bitmap!
                                (gl.use_program)(prog_text_rgba);
                                (gl.active_texture)(GL_TEXTURE0);
                                (gl.bind_texture)(GL_TEXTURE_2D, entry.tex);
                                (gl.uniform1i)(uloc(&gl, prog_text_rgba, b"u_tex\0"), 0);
                                (gl.uniform2f)(uloc(&gl, prog_text_rgba, b"u_viewport\0"), cur_w as f32, cur_h as f32);
                                (gl.bind_vertex_array)(text_vao);
                                (gl.bind_buffer)(GL_ARRAY_BUFFER, text_vbo);
                                (gl.buffer_data)(GL_ARRAY_BUFFER, (verts.len() * 4) as isize, verts.as_ptr() as *const c_void, GL_DYNAMIC_DRAW);
                                (gl.draw_arrays)(GL_TRIANGLES, 0, 6);
                                drew_native = true;
                            }
                        }

                        // 2. Built-in glyph atlas fallback (headless / Linux `ecwm` without FreeType)
                        if !drew_native && prog_text_alpha != 0 {
                            let (cols, rows, adv) = atlas_metrics;
                            let cell_u = 1.0 / (cols as f32);
                            let cell_v = 1.0 / (rows as f32);
                            let h_px = size * density * 1.18;
                            let mut verts: Vec<f32> = Vec::with_capacity(text.len() * 24);
                            let mut cx = x * density;
                            let cy = y * density;
                            for ch in text.chars() {
                                let code = ch as u32;
                                let idx = if (32..=127).contains(&code) { (code - 32) as usize } else { 0 };
                                let gx = (idx as i32) % cols;
                                let gy = (idx as i32) / cols;
                                let u0 = (gx as f32) * cell_u; let v0 = (gy as f32) * cell_v;
                                let u1 = u0 + cell_u; let v1 = v0 + cell_v;
                                let x0 = cx; let y0 = cy; let x1 = cx + h_px; let y1 = cy + h_px;
                                verts.extend_from_slice(&[
                                    x0, y0, u0, v0,  x1, y0, u1, v0,  x1, y1, u1, v1,
                                    x0, y0, u0, v0,  x1, y1, u1, v1,  x0, y1, u0, v1,
                                ]);
                                cx += h_px * adv[idx];
                            }
                            if !verts.is_empty() {
                                (gl.enable)(GL_BLEND);
                                (gl.blend_func)(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
                                (gl.use_program)(prog_text_alpha);
                                (gl.active_texture)(GL_TEXTURE0);
                                (gl.bind_texture)(GL_TEXTURE_2D, atlas_tex);
                                (gl.uniform1i)(uloc(&gl, prog_text_alpha, b"u_atlas\0"), 0);
                                (gl.uniform2f)(uloc(&gl, prog_text_alpha, b"u_viewport\0"), cur_w as f32, cur_h as f32);
                                (gl.uniform4f)(uloc(&gl, prog_text_alpha, b"u_color\0"), color[0], color[1], color[2], color[3]);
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

                    GlOp::Unclip => { (gl.disable)(GL_SCISSOR_TEST); }
                }
            }

            if frame_id % 120 == 0 && springs.len() > 64 {
                springs.retain(|_, sp| frame_id.saturating_sub(sp.last_frame) < 180);
            }
            (egl.swap_buffers)(dpy, surf);
        }

        for (_, v) in text_cache.drain() { (gl.delete_textures)(1, &v.tex); }
        (egl.make_current)(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        (egl.destroy_surface)(dpy, surf);
        (egl.destroy_context)(dpy, ctx);
    }
}

fn fnv64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes { h ^= b as u64; h = h.wrapping_mul(0x0000_0100_0000_01b3); }
    h
}

// ── Enchant `ec.gl/*` Host Primitives ───────────────────────────────────────

fn val_items(v: &Value) -> Vec<Value> {
    let mut out = Vec::new();
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Vec(xs) => out.extend(xs.iter().cloned()),
            HeapPayload::Cons(_, _) => {
                let mut cur = v.clone();
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        out.push(hd.clone()); cur = tl.clone();
                    } else { break; }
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
                val_f32(Some(&items[0]), def[0]), val_f32(Some(&items[1]), def[1]),
                val_f32(Some(&items[2]), def[2]), val_f32(Some(&items[3]), def[3]),
            ];
        }
    }
    def
}

fn map_get(m: &Value, kw: &str) -> Option<Value> {
    let v = m.map_get(&Value::keyword(kw));
    if v.is_nil() { None } else { Some(v) }
}

fn parse_id(v: Option<&Value>) -> u64 {
    match v {
        None => 0,
        Some(x) => {
            if let Some(i) = x.as_int() {
                i as u64
            } else if let Some(a) = x.as_atom() {
                fnv64(crate::value::atom_name(a).as_bytes())
            } else if let Some(s) = x.as_str_owned() {
                if s.is_empty() { 0 } else { fnv64(s.as_bytes()) }
            } else {
                0
            }
        }
    }
}

fn parse_weight(v: Option<&Value>) -> i32 {
    let s = v.and_then(|x| x.as_atom().map(|a| crate::value::atom_name(a).to_string()).or_else(|| x.as_str_owned())).unwrap_or_default();
    match s.as_str() {
        "thin" | "light" => 0,
        "medium" | "semibold" => 2,
        "bold" => 3,
        _ => 1,
    }
}

fn parse_gl_ops(val: &Value) -> Vec<GlOp> {
    let mut out = Vec::new();
    for item in val_items(val) {
        let Some(op_val) = map_get(&item, "op") else { continue; };
        let op_name = op_val.as_atom().map(|a| crate::value::atom_name(a).to_string()).or_else(|| op_val.as_str_owned()).unwrap_or_default();
        match op_name.as_str() {
            "shader" => {
                let glsl = map_get(&item, "glsl").and_then(|v| v.as_str_owned()).unwrap_or_default();
                let mut uniforms = Vec::new();
                if let Some(uv) = map_get(&item, "uniforms") {
                    for r in val_items(&uv) {
                        let fs = val_items(&r);
                        if !fs.is_empty() { for f in fs { uniforms.push(val_f32(Some(&f), 0.0)); } }
                        else { uniforms.push(val_f32(Some(&r), 0.0)); }
                    }
                }
                let rect = map_get(&item, "rect").map(|rv| val_vec4(Some(&rv), [0.0, 0.0, 0.0, 0.0]));
                let mut textures = Vec::new();
                if let Some(tv) = map_get(&item, "textures") {
                    for t in val_items(&tv) {
                        if let Some(id) = t.as_int() { textures.push(id as u64); }
                    }
                }
                out.push(GlOp::Shader { glsl, uniforms, rect, textures });
            }
            "push-layer" => {
                let mut matrix = [1.0f32, 0.0, 0.0, 1.0, 0.0, 0.0];
                if let Some(mv) = map_get(&item, "matrix") {
                    let xs = val_items(&mv);
                    if xs.len() >= 6 {
                        for i in 0..6 { matrix[i] = val_f32(Some(&xs[i]), matrix[i]); }
                    }
                }
                out.push(GlOp::PushLayer {
                    matrix,
                    opacity: val_f32(map_get(&item, "opacity").as_ref(), 1.0),
                    render_target: parse_id(map_get(&item, "render-target").as_ref()),
                });
            }
            "pop-layer" => out.push(GlOp::PopLayer),
            "mesh" => {
                let vertices: Vec<f32> = map_get(&item, "vertices")
                    .map(|v| val_items(&v).iter().map(|x| val_f32(Some(x), 0.0)).collect())
                    .unwrap_or_default();
                let indices: Vec<u32> = map_get(&item, "indices")
                    .map(|v| val_items(&v).iter().map(|x| x.as_int().unwrap_or(0) as u32).collect())
                    .unwrap_or_default();
                out.push(GlOp::Mesh {
                    vertices,
                    indices,
                    color: val_vec4(map_get(&item, "color").as_ref(), [1.0, 1.0, 1.0, 1.0]),
                });
            }
            "image" => {
                let src = map_get(&item, "source");
                let tex_id = map_get(&item, "tex-id")
                    .and_then(|v| v.as_int().map(|i| i as u64))
                    .or_else(|| src.as_ref().and_then(|s| map_get(s, "tex-id")).and_then(|v| v.as_int().map(|i| i as u64)))
                    .unwrap_or(0);
                let rt_id = map_get(&item, "render-target")
                    .map(|v| parse_id(Some(&v)))
                    .or_else(|| src.as_ref().and_then(|s| map_get(s, "render-target")).map(|v| parse_id(Some(&v))))
                    .unwrap_or(0);
                out.push(GlOp::Image {
                    x: val_f32(map_get(&item, "x").as_ref(), 0.0),
                    y: val_f32(map_get(&item, "y").as_ref(), 0.0),
                    w: val_f32(map_get(&item, "w").as_ref(), 0.0),
                    h: val_f32(map_get(&item, "h").as_ref(), 0.0),
                    uv: val_vec4(map_get(&item, "uv").as_ref(), [0.0, 0.0, 1.0, 1.0]),
                    radius: val_f32(map_get(&item, "radius").as_ref(), 0.0),
                    opacity: val_f32(map_get(&item, "opacity").as_ref(), 1.0),
                    tex_id,
                    render_target: rt_id,
                });
            }
            "blur" => out.push(GlOp::Blur { radius: val_f32(map_get(&item, "radius").as_ref(), 2.5) }),
            "rrect" => out.push(GlOp::RRect {
                id: parse_id(map_get(&item, "id").as_ref()),
                stiffness: val_f32(map_get(&item, "stiffness").as_ref(), 0.0),
                damping: val_f32(map_get(&item, "damping").as_ref(), 0.0),
                x: val_f32(map_get(&item, "x").as_ref(), 0.0), y: val_f32(map_get(&item, "y").as_ref(), 0.0),
                w: val_f32(map_get(&item, "w").as_ref(), 0.0), h: val_f32(map_get(&item, "h").as_ref(), 0.0),
                radius: val_f32(map_get(&item, "radius").as_ref(), 0.0),
                bg: val_vec4(map_get(&item, "bg").as_ref(), [0.0, 0.0, 0.0, 0.0]),
                border: val_vec4(map_get(&item, "border").as_ref(), [0.0, 0.0, 0.0, 0.0]),
                border_w: val_f32(map_get(&item, "border-w").as_ref(), 0.0),
                glass: val_f32(map_get(&item, "glass").as_ref(), 0.0),
                specular: val_f32(map_get(&item, "specular").as_ref(), 0.0),
            }),
            "text" => out.push(GlOp::Text {
                id: parse_id(map_get(&item, "id").as_ref()),
                stiffness: val_f32(map_get(&item, "stiffness").as_ref(), 0.0),
                damping: val_f32(map_get(&item, "damping").as_ref(), 0.0),
                x: val_f32(map_get(&item, "x").as_ref(), 0.0), y: val_f32(map_get(&item, "y").as_ref(), 0.0),
                size: val_f32(map_get(&item, "size").as_ref(), 15.0),
                weight: parse_weight(map_get(&item, "weight").as_ref()),
                color: val_vec4(map_get(&item, "color").as_ref(), [1.0, 1.0, 1.0, 1.0]),
                text: map_get(&item, "text").and_then(|v| v.as_str_owned()).unwrap_or_default(),
            }),
            "clip" => out.push(GlOp::Clip {
                x: val_f32(map_get(&item, "x").as_ref(), 0.0), y: val_f32(map_get(&item, "y").as_ref(), 0.0),
                w: val_f32(map_get(&item, "w").as_ref(), 0.0), h: val_f32(map_get(&item, "h").as_ref(), 0.0),
            }),
            "unclip" => out.push(GlOp::Unclip),
            _ => {}
        }
    }
    out
}

pub fn eval_gl_prim(name: &str, args: &[Value]) -> Option<Result<Value, String>> {
    match name {
        "ec.gl/submit!" => {
            if args.is_empty() { return Some(Err("ec.gl/submit! expects (ops-vec)".into())); }
            let ops = parse_gl_ops(&args[0]);
            let count = ops.len() as i64;
            let mut st = state().lock().unwrap();
            st.ops = ops;
            Some(Ok(Value::int(count)))
        }
        "ec.gl/attach-egl!" => {
            // Frontier 4: Unified Wayland `ecwm` DRM/GBM/wl_egl_window attachment directly from Enchant!
            if args.len() < 3 { return Some(Err("ec.gl/attach-egl! expects (win-ptr w h [density])".into())); }
            let ptr = args[0].as_int().unwrap_or(0) as usize;
            let w = args[1].as_int().unwrap_or(1920) as i32;
            let h = args[2].as_int().unwrap_or(1080) as i32;
            let d = if args.len() >= 4 { val_f32(Some(&args[3]), 1.0) } else { 1.0 };
            let ok = if ptr != 0 { attach_native_window(ptr, w, h, d) } else { false };
            Some(Ok(Value::bool(ok)))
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
        "ec.gl/upload-texture!" => {
            if args.len() < 3 {
                return Some(Err("ec.gl/upload-texture! expects (w h rgba-bytes)".into()));
            }
            let w = args[0].as_int().unwrap_or(0).max(1) as i32;
            let h = args[1].as_int().unwrap_or(0).max(1) as i32;
            let rgba = if let Some(b) = args[2].as_bytes() {
                b.to_vec()
            } else if let Some(s) = args[2].as_str_owned() {
                s.into_bytes()
            } else {
                val_items(&args[2]).iter().map(|v| v.as_int().unwrap_or(0).clamp(0, 255) as u8).collect()
            };
            let expected = (w as usize) * (h as usize) * 4;
            if rgba.len() < expected {
                return Some(Err(format!("ec.gl/upload-texture!: expected {} RGBA bytes, got {}", expected, rgba.len())));
            }
            let mut st = state().lock().unwrap();
            let id = st.next_tex_id;
            st.next_tex_id += 1;
            st.textures.insert(id, StagedTexture { w, h, rgba: rgba[..expected].to_vec(), version: 1 });
            Some(Ok(Value::int(id as i64)))
        }
        "ec.gl/update-subtexture!" => {
            if args.len() < 6 {
                return Some(Err("ec.gl/update-subtexture! expects (tex-id x y w h rgba-bytes)".into()));
            }
            let id = args[0].as_int().unwrap_or(0) as u64;
            let sx = args[1].as_int().unwrap_or(0).max(0) as usize;
            let sy = args[2].as_int().unwrap_or(0).max(0) as usize;
            let sw = args[3].as_int().unwrap_or(0).max(0) as usize;
            let sh = args[4].as_int().unwrap_or(0).max(0) as usize;
            let src = if let Some(b) = args[5].as_bytes() {
                b.to_vec()
            } else if let Some(s) = args[5].as_str_owned() {
                s.into_bytes()
            } else {
                val_items(&args[5]).iter().map(|v| v.as_int().unwrap_or(0).clamp(0, 255) as u8).collect()
            };
            let mut st = state().lock().unwrap();
            if let Some(tex) = st.textures.get_mut(&id) {
                let tw = tex.w as usize;
                let th = tex.h as usize;
                for row in 0..sh {
                    if sy + row >= th { break; }
                    for col in 0..sw {
                        if sx + col >= tw { break; }
                        let si = (row * sw + col) * 4;
                        let di = ((sy + row) * tw + (sx + col)) * 4;
                        if si + 4 <= src.len() && di + 4 <= tex.rgba.len() {
                            tex.rgba[di..di + 4].copy_from_slice(&src[si..si + 4]);
                        }
                    }
                }
                tex.version += 1;
                Some(Ok(Value::bool(true)))
            } else {
                Some(Ok(Value::bool(false)))
            }
        }
        "ec.gl/free-texture!" => {
            if args.is_empty() { return Some(Err("ec.gl/free-texture! expects (tex-id)".into())); }
            let id = args[0].as_int().unwrap_or(0) as u64;
            let mut st = state().lock().unwrap();
            Some(Ok(Value::bool(st.textures.remove(&id).is_some())))
        }
        "ec.gl/texture-info" => {
            let st = state().lock().unwrap();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("count"), Value::int(st.textures.len() as i64));
            Some(Ok(m))
        }
        "ec.gl/measure-text" => {
            if args.len() < 2 { return Some(Err("ec.gl/measure-text expects (text size)".into())); }
            let s = args[0].as_str_owned().unwrap_or_default();
            let sz = val_f32(Some(&args[1]), 15.0);
            let st = state().lock().unwrap();
            let mut w = 0.0f32;
            for ch in s.chars() {
                let code = ch as u32;
                let adv = if (32..=127).contains(&code) {
                    st.atlas.advances[(code - 32) as usize] * 1.05
                } else if code >= 0x1F000 {
                    1.15
                } else if ch == '·' || ch == '›' || ch == '‹' {
                    0.38
                } else if ch == '…' {
                    0.88
                } else {
                    0.82
                };
                w += sz * adv;
            }
            Some(Ok(Value::float(w as f64)))
        }
        _ => None,
    }
}
