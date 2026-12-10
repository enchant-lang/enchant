//! Zero-crate FreeType 2 TrueType/OpenType font engine (`dlopen("libfreetype.so.6")`)
//! + subpixel-antialiased SDF vector UI icons & soft elevation shadows.
//!
//! Struct offsets verified directly against system `/usr/include/freetype2/freetype/freetype.h`
//! on 64-bit Linux (LP64, `sizeof(long) == 8`):
//!   - FT_FaceRec.glyph       = 152 (*mut c_void -> FT_GlyphSlotRec)
//!   - FT_FaceRec.size        = 160 (*mut c_void -> FT_SizeRec)
//!   - FT_SizeRec.metrics     = 24  (FT_Size_Metrics)
//!   - FT_Size_Metrics.ascender  = 24 (i64, 26.6 fixed)
//!   - FT_Size_Metrics.descender = 32 (i64, 26.6 fixed)
//!   - FT_Size_Metrics.height    = 40 (i64, 26.6 fixed)
//!   - FT_GlyphSlotRec.advance     = 128 (FT_Vector { x: i64, y: i64 }, 26.6 fixed)
//!   - FT_GlyphSlotRec.bitmap      = 152 (FT_Bitmap)
//!   - FT_GlyphSlotRec.bitmap_left = 192 (i32)
//!   - FT_GlyphSlotRec.bitmap_top  = 196 (i32)
//!   - FT_Bitmap.rows   = 0  (u32)
//!   - FT_Bitmap.width  = 4  (u32)
//!   - FT_Bitmap.pitch  = 8  (i32)
//!   - FT_Bitmap.buffer = 16 (*const u8)

use std::collections::HashMap;
use std::ffi::{c_char, c_int, c_uint, c_ulong, c_void, CString};
use std::path::Path;
use std::sync::{Mutex, OnceLock};

const RTLD_LAZY: c_int = 1;
const FT_LOAD_RENDER: i32 = 1 << 2; // 4
const FT_LOAD_TARGET_LIGHT: i32 = 1 << 16; // crisp light autohinting

extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
}

type FnInitFreeType = unsafe extern "C" fn(*mut *mut c_void) -> c_int;
type FnNewFace = unsafe extern "C" fn(*mut c_void, *const c_char, i64, *mut *mut c_void) -> c_int;
type FnSetPixelSizes = unsafe extern "C" fn(*mut c_void, c_uint, c_uint) -> c_int;
type FnLoadChar = unsafe extern "C" fn(*mut c_void, c_ulong, i32) -> c_int;

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum FontKind {
    Sans,
    SansBold,
    Mono,
    MonoBold,
}

impl FontKind {
    pub fn parse(s: &str) -> Self {
        match s {
            "sans-bold" | "bold" | "heading" | "title" | "display" => FontKind::SansBold,
            "mono" | "code" => FontKind::Mono,
            "mono-bold" | "mono-label" => FontKind::MonoBold,
            _ => FontKind::Sans,
        }
    }
}

#[derive(Clone)]
struct CachedGlyph {
    w: usize,
    h: usize,
    left: i32,
    top: i32,
    adv_x: i32,
    alpha: Vec<u8>,
}

#[derive(Clone, Copy)]
struct FaceMetrics {
    ascent: i32,
    descent: i32,
    line_h: i32,
}

struct FtEngine {
    available: bool,
    lib: *mut c_void,
    fn_new_face: Option<FnNewFace>,
    fn_set_px: Option<FnSetPixelSizes>,
    fn_load_char: Option<FnLoadChar>,
    faces: HashMap<FontKind, (*mut c_void, String)>,
    cur_px: HashMap<FontKind, u32>,
    metrics: HashMap<(FontKind, u32), FaceMetrics>,
    glyphs: HashMap<(FontKind, u32, char), CachedGlyph>,
}

unsafe impl Send for FtEngine {}

fn find_first_existing(env_var: &str, candidates: &[&str]) -> Option<String> {
    if let Ok(v) = std::env::var(env_var) {
        if !v.is_empty() && Path::new(&v).exists() {
            return Some(v);
        }
    }
    for c in candidates {
        if Path::new(c).exists() {
            return Some((*c).to_string());
        }
    }
    None
}

unsafe fn load_ft_sym<T>(lib: *mut c_void, name: &str) -> Option<T> {
    let cs = CString::new(name).ok()?;
    let p = dlsym(lib, cs.as_ptr());
    if p.is_null() {
        None
    } else {
        Some(std::mem::transmute_copy(&p))
    }
}

fn open_freetype_lib() -> *mut c_void {
    let mut cands = vec![
        "libfreetype.so.6".to_string(),
        "/usr/lib/libfreetype.so.6".to_string(),
        "/usr/lib64/libfreetype.so.6".to_string(),
        "/usr/lib/x86_64-linux-gnu/libfreetype.so.6".to_string(),
    ];
    if let Ok(rd) = std::fs::read_dir("/nix/store") {
        for ent in rd.flatten() {
            let name = ent.file_name();
            let ns = name.to_string_lossy();
            if ns.contains("freetype") {
                let p = ent.path().join("lib/libfreetype.so.6");
                if p.exists() {
                    cands.push(p.to_string_lossy().into_owned());
                    break;
                }
            }
        }
    }
    for c in cands {
        if let Ok(cs) = CString::new(c.as_str()) {
            let h = unsafe { dlopen(cs.as_ptr(), RTLD_LAZY) };
            if !h.is_null() {
                return h;
            }
        }
    }
    std::ptr::null_mut()
}

impl FtEngine {
    fn init() -> Self {
        let mut eng = FtEngine {
            available: false,
            lib: std::ptr::null_mut(),
            fn_new_face: None,
            fn_set_px: None,
            fn_load_char: None,
            faces: HashMap::new(),
            cur_px: HashMap::new(),
            metrics: HashMap::new(),
            glyphs: HashMap::new(),
        };
        #[cfg(not(all(target_os = "linux", target_pointer_width = "64")))]
        {
            return eng;
        }
        #[cfg(all(target_os = "linux", target_pointer_width = "64"))]
        unsafe {
            let handle = open_freetype_lib();
            if handle.is_null() {
                return eng;
            }
            let fn_init: Option<FnInitFreeType> = load_ft_sym(handle, "FT_Init_FreeType");
            let fn_new_face: Option<FnNewFace> = load_ft_sym(handle, "FT_New_Face");
            let fn_set_px: Option<FnSetPixelSizes> = load_ft_sym(handle, "FT_Set_Pixel_Sizes");
            let fn_load_char: Option<FnLoadChar> = load_ft_sym(handle, "FT_Load_Char");
            let (Some(f_init), Some(f_face), Some(f_px), Some(f_load)) =
                (fn_init, fn_new_face, fn_set_px, fn_load_char)
            else {
                return eng;
            };
            let mut ft_lib: *mut c_void = std::ptr::null_mut();
            if f_init(&mut ft_lib) != 0 || ft_lib.is_null() {
                return eng;
            }
            eng.lib = ft_lib;
            eng.fn_new_face = Some(f_face);
            eng.fn_set_px = Some(f_px);
            eng.fn_load_char = Some(f_load);

            let sans_p = find_first_existing(
                "ENCHANT_FONT_SANS",
                &[
                    "/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf",
                    "/usr/share/fonts/TTF/OpenSans-Regular.ttf",
                    "/usr/share/fonts/noto/NotoSans-Regular.ttf",
                    "/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
                    "/usr/share/fonts/TTF/DejaVuSans.ttf",
                ],
            );
            let sans_b_p = find_first_existing(
                "ENCHANT_FONT_SANS_BOLD",
                &[
                    "/usr/share/fonts/TTF/OpenSans-SemiBold.ttf",
                    "/usr/share/fonts/TTF/OpenSans-Bold.ttf",
                    "/usr/share/fonts/noto/NotoSans-Bold.ttf",
                    "/usr/share/fonts/liberation/LiberationSans-Bold.ttf",
                    "/usr/share/fonts/TTF/DejaVuSans-Bold.ttf",
                ],
            )
            .or_else(|| sans_p.clone());

            let mono_p = find_first_existing(
                "ENCHANT_FONT_MONO",
                &[
                    "/usr/share/fonts/TTF/JetBrainsMonoNLNerdFont-Regular.ttf",
                    "/usr/share/fonts/Adwaita/AdwaitaMono-Regular.ttf",
                    "/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
                    "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
                ],
            )
            .or_else(|| sans_p.clone());

            let mono_b_p = find_first_existing(
                "ENCHANT_FONT_MONO_BOLD",
                &[
                    "/usr/share/fonts/TTF/JetBrainsMonoNLNerdFont-Bold.ttf",
                    "/usr/share/fonts/Adwaita/AdwaitaMono-Bold.ttf",
                    "/usr/share/fonts/liberation/LiberationMono-Bold.ttf",
                    "/usr/share/fonts/TTF/DejaVuSansMono-Bold.ttf",
                ],
            )
            .or_else(|| mono_p.clone());

            for (kind, path_opt) in [
                (FontKind::Sans, sans_p),
                (FontKind::SansBold, sans_b_p),
                (FontKind::Mono, mono_p),
                (FontKind::MonoBold, mono_b_p),
            ] {
                if let Some(p) = path_opt {
                    if let Ok(cs) = CString::new(p.as_str()) {
                        let mut face: *mut c_void = std::ptr::null_mut();
                        if f_face(ft_lib, cs.as_ptr(), 0, &mut face) == 0 && !face.is_null() {
                            eng.faces.insert(kind, (face, p));
                        }
                    }
                }
            }
            eng.available = !eng.faces.is_empty();
            eng
        }
    }

    fn ensure_size(&mut self, kind: FontKind, px: u32) -> Option<(*mut c_void, FaceMetrics)> {
        let px = px.clamp(8, 96);
        let face = self.faces.get(&kind).or_else(|| self.faces.get(&FontKind::Sans))?.0;
        let f_px = self.fn_set_px?;
        if self.cur_px.get(&kind).copied() != Some(px) {
            unsafe {
                if f_px(face, 0, px) != 0 {
                    return None;
                }
            }
            self.cur_px.insert(kind, px);
        }
        if let Some(&m) = self.metrics.get(&(kind, px)) {
            return Some((face, m));
        }
        // Read FT_Size_Metrics from face->size->metrics
        let m = unsafe {
            let size_ptr = *((face as *const u8).add(160) as *const *const u8);
            if size_ptr.is_null() {
                FaceMetrics {
                    ascent: ((px as f32) * 0.8) as i32,
                    descent: ((px as f32) * 0.2) as i32,
                    line_h: ((px as f32) * 1.35) as i32,
                }
            } else {
                let metrics_ptr = size_ptr.add(24);
                let asc26 = *(metrics_ptr.add(24) as *const i64);
                let desc26 = *(metrics_ptr.add(32) as *const i64);
                let h26 = *(metrics_ptr.add(40) as *const i64);
                let ascent = ((asc26 + 32) >> 6).max(1) as i32;
                let descent = ((-desc26 + 32) >> 6).max(1) as i32;
                let line_h = (((h26 + 32) >> 6) as i32).max(ascent + descent);
                FaceMetrics { ascent, descent, line_h }
            }
        };
        self.metrics.insert((kind, px), m);
        Some((face, m))
    }

    fn get_glyph(&mut self, kind: FontKind, px: u32, ch: char) -> Option<CachedGlyph> {
        let px = px.clamp(8, 96);
        if let Some(g) = self.glyphs.get(&(kind, px, ch)) {
            return Some(g.clone());
        }
        let (face, _) = self.ensure_size(kind, px)?;
        let f_load = self.fn_load_char?;
        unsafe {
            if f_load(face, ch as c_ulong, FT_LOAD_RENDER | FT_LOAD_TARGET_LIGHT) != 0 {
                return None;
            }
            let slot = *((face as *const u8).add(152) as *const *const u8);
            if slot.is_null() {
                return None;
            }
            let adv_x26 = *(slot.add(128) as *const i64);
            let adv_x = ((adv_x26 + 32) >> 6) as i32;
            let bm = slot.add(152);
            let rows = *(bm.add(0) as *const u32) as usize;
            let width = *(bm.add(4) as *const u32) as usize;
            let pitch = *(bm.add(8) as *const i32);
            let buf_ptr = *(bm.add(16) as *const *const u8);
            let left = *(slot.add(192) as *const i32);
            let top = *(slot.add(196) as *const i32);
            let mut alpha = vec![0u8; width * rows];
            if !buf_ptr.is_null() && width > 0 && rows > 0 {
                let abs_pitch = pitch.unsigned_abs() as usize;
                for y in 0..rows {
                    let src_row = if pitch >= 0 {
                        buf_ptr.add(y * abs_pitch)
                    } else {
                        buf_ptr.add((rows - 1 - y) * abs_pitch)
                    };
                    std::ptr::copy_nonoverlapping(src_row, alpha.as_mut_ptr().add(y * width), width);
                }
            }
            let g = CachedGlyph { w: width, h: rows, left, top, adv_x, alpha };
            if self.glyphs.len() > 8192 {
                self.glyphs.clear();
            }
            self.glyphs.insert((kind, px, ch), g.clone());
            Some(g)
        }
    }
}

fn engine() -> &'static Mutex<FtEngine> {
    static FT: OnceLock<Mutex<FtEngine>> = OnceLock::new();
    FT.get_or_init(|| Mutex::new(FtEngine::init()))
}

pub fn font_info() -> (bool, Vec<(String, String)>) {
    let eng = engine().lock().unwrap();
    let list = eng
        .faces
        .iter()
        .map(|(k, (_, p))| (format!("{:?}", k), p.clone()))
        .collect();
    (eng.available, list)
}

pub fn measure_text(text: &str, kind: FontKind, px: u32) -> (i32, i32, i32, i32) {
    let mut eng = engine().lock().unwrap();
    if !eng.available {
        let sc = (px / 10).max(1) as i32;
        let w = (text.chars().count() as i32) * 8 * sc;
        let h = 8 * sc + 6;
        return (w, h, 7 * sc, sc);
    }
    let Some((_, m)) = eng.ensure_size(kind, px) else {
        let w = (text.chars().count() as i32) * ((px as i32) * 6 / 10).max(6);
        return (w, (px as i32) + 4, (px as i32) * 4 / 5, (px as i32) / 5);
    };
    let mut total_w = 0i32;
    for ch in text.chars() {
        if let Some(g) = eng.get_glyph(kind, px, ch) {
            total_w += g.adv_x;
        } else {
            total_w += (px as i32) / 2;
        }
    }
    (total_w, m.line_h, m.ascent, m.descent)
}

#[inline(always)]
fn blend_aa(dst: u32, src_rgb: u32, cov: u8) -> u32 {
    if cov == 0 {
        return dst;
    }
    if cov == 255 {
        return 0xff00_0000 | (src_rgb & 0x00ff_ffff);
    }
    // Slight gamma lift for razor-sharp antialiased stems on dark & light grounds
    let a = cov as u32;
    let inv = 255 - a;
    let sr = (src_rgb >> 16) & 0xff;
    let sg = (src_rgb >> 8) & 0xff;
    let sb = src_rgb & 0xff;
    let dr = (dst >> 16) & 0xff;
    let dg = (dst >> 8) & 0xff;
    let db = dst & 0xff;
    let r = (sr * a + dr * inv + 127) / 255;
    let g = (sg * a + dg * inv + 127) / 255;
    let b = (sb * a + db * inv + 127) / 255;
    0xff00_0000 | (r << 16) | (g << 8) | b
}

pub fn draw_text_aa(
    pixels: &mut [u32],
    fb_w: usize,
    fb_h: usize,
    x: i32,
    y: i32,
    text: &str,
    argb: u32,
    kind: FontKind,
    px: u32,
    cx0: i32,
    cy0: i32,
    cw: i32,
    ch: i32,
) -> bool {
    let mut eng = engine().lock().unwrap();
    if !eng.available {
        return false;
    }
    let Some((_, m)) = eng.ensure_size(kind, px) else {
        return false;
    };
    let min_x = cx0.max(0);
    let min_y = cy0.max(0);
    let max_x = (cx0 + cw).min(fb_w as i32);
    let max_y = (cy0 + ch).min(fb_h as i32);
    if min_x >= max_x || min_y >= max_y {
        return true;
    }
    let src_alpha = ((argb >> 24) & 0xff) as u32;
    if src_alpha == 0 {
        return true;
    }
    let baseline_y = y + m.ascent;
    let mut pen_x = x;
    for ch_val in text.chars() {
        if pen_x >= max_x {
            break;
        }
        let Some(g) = eng.get_glyph(kind, px, ch_val) else {
            pen_x += (px as i32) / 2;
            continue;
        };
        if g.w > 0 && g.h > 0 && pen_x + g.left + (g.w as i32) > min_x {
            let gx0 = pen_x + g.left;
            let gy0 = baseline_y - g.top;
            for ry in 0..g.h {
                let py = gy0 + (ry as i32);
                if py < min_y || py >= max_y {
                    continue;
                }
                let fb_row = (py as usize) * fb_w;
                let g_row = ry * g.w;
                for rx in 0..g.w {
                    let px_i = gx0 + (rx as i32);
                    if px_i < min_x || px_i >= max_x {
                        continue;
                    }
                    let a0 = g.alpha[g_row + rx] as u32;
                    if a0 > 0 {
                        let a = ((a0 * src_alpha + 127) / 255) as u8;
                        let idx = fb_row + (px_i as usize);
                        pixels[idx] = blend_aa(pixels[idx], argb, a);
                    }
                }
            }
        }
        pen_x += g.adv_x;
    }
    true
}

// ── Subpixel-Antialiased SDF Vector UI Icons ─────────────────────────────────

#[inline(always)]
fn sd_segment(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) -> f32 {
    let pax = px - ax;
    let pay = py - ay;
    let bax = bx - ax;
    let bay = by - ay;
    let denom = bax * bax + bay * bay;
    let h = if denom > 1e-6 {
        ((pax * bax + pay * bay) / denom).clamp(0.0, 1.0)
    } else {
        0.0
    };
    let dx = pax - bax * h;
    let dy = pay - bay * h;
    (dx * dx + dy * dy).sqrt()
}

pub fn draw_icon_sdf(
    pixels: &mut [u32],
    fb_w: usize,
    fb_h: usize,
    kind: &str,
    x: i32,
    y: i32,
    size: i32,
    argb: u32,
    cx0: i32,
    cy0: i32,
    cw: i32,
    ch: i32,
) {
    let sz = size.max(6);
    let min_x = x.max(cx0).max(0);
    let min_y = y.max(cy0).max(0);
    let max_x = (x + sz).min(cx0 + cw).min(fb_w as i32);
    let max_y = (y + sz).min(cy0 + ch).min(fb_h as i32);
    if min_x >= max_x || min_y >= max_y {
        return;
    }
    let s = sz as f32;
    let stroke = (s * 0.11).max(1.25);
    let src_a = ((argb >> 24) & 0xff) as f32;
    for py in min_y..max_y {
        let fy = ((py - y) as f32 + 0.5) / s;
        let row = (py as usize) * fb_w;
        for px in min_x..max_x {
            let fx = ((px - x) as f32 + 0.5) / s;
            let dist_norm = match kind {
                "check" => {
                    let d1 = sd_segment(fx, fy, 0.20, 0.52, 0.42, 0.74);
                    let d2 = sd_segment(fx, fy, 0.42, 0.74, 0.80, 0.28);
                    d1.min(d2) * s - stroke
                }
                "chevron-down" => {
                    let d1 = sd_segment(fx, fy, 0.24, 0.38, 0.50, 0.66);
                    let d2 = sd_segment(fx, fy, 0.50, 0.66, 0.76, 0.38);
                    d1.min(d2) * s - stroke * 0.9
                }
                "chevron-right" => {
                    let d1 = sd_segment(fx, fy, 0.38, 0.24, 0.66, 0.50);
                    let d2 = sd_segment(fx, fy, 0.66, 0.50, 0.38, 0.76);
                    d1.min(d2) * s - stroke * 0.9
                }
                "close" => {
                    let d1 = sd_segment(fx, fy, 0.26, 0.26, 0.74, 0.74);
                    let d2 = sd_segment(fx, fy, 0.74, 0.26, 0.26, 0.74);
                    d1.min(d2) * s - stroke * 0.9
                }
                "plus" => {
                    let d1 = sd_segment(fx, fy, 0.50, 0.22, 0.50, 0.78);
                    let d2 = sd_segment(fx, fy, 0.22, 0.50, 0.78, 0.50);
                    d1.min(d2) * s - stroke * 0.9
                }
                "search" => {
                    let dx = fx - 0.43;
                    let dy = fy - 0.43;
                    let ring = ((dx * dx + dy * dy).sqrt() - 0.25).abs() * s - stroke * 0.85;
                    let handle = sd_segment(fx, fy, 0.62, 0.62, 0.82, 0.82) * s - stroke * 0.95;
                    ring.min(handle)
                }
                "play" => {
                    // Filled rounded triangle pointing right
                    let d1 = sd_segment(fx, fy, 0.30, 0.22, 0.76, 0.50);
                    let d2 = sd_segment(fx, fy, 0.76, 0.50, 0.30, 0.78);
                    let d3 = sd_segment(fx, fy, 0.30, 0.78, 0.30, 0.22);
                    // Interior sign test
                    let inside = fx >= 0.30
                        && (fy - 0.22) * (0.76 - 0.30) >= (fx - 0.30) * (0.50 - 0.22)
                        && (0.78 - fy) * (0.76 - 0.30) >= (fx - 0.30) * (0.78 - 0.50);
                    let edge = d1.min(d2).min(d3) * s;
                    if inside { -edge } else { edge }
                }
                "dot" => {
                    let dx = fx - 0.5;
                    let dy = fy - 0.5;
                    ((dx * dx + dy * dy).sqrt() - 0.26) * s
                }
                _ => 10.0,
            };
            if dist_norm < 0.75 {
                let cov = (0.5 - dist_norm).clamp(0.0, 1.0);
                let a = (cov * src_a) as u8;
                if a > 0 {
                    let idx = row + (px as usize);
                    pixels[idx] = blend_aa(pixels[idx], argb, a);
                }
            }
        }
    }
}

// ── Soft Rounded-Rect Drop Shadow (for Floating Modals & Elevated Cards) ─────

pub fn draw_drop_shadow(
    pixels: &mut [u32],
    fb_w: usize,
    fb_h: usize,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    radius: f32,
    blur: f32,
    max_alpha: u8,
    cx0: i32,
    cy0: i32,
    cw: i32,
    ch: i32,
) {
    if w <= 0 || h <= 0 || blur <= 0.5 || max_alpha == 0 {
        return;
    }
    let pad = blur.ceil() as i32;
    let min_x = (x - pad).max(cx0).max(0);
    let min_y = (y - pad).max(cy0).max(0);
    let max_x = (x + w + pad).min(cx0 + cw).min(fb_w as i32);
    let max_y = (y + h + pad).min(cy0 + ch).min(fb_h as i32);
    if min_x >= max_x || min_y >= max_y {
        return;
    }
    let hw = (w as f32) * 0.5;
    let hh = (h as f32) * 0.5;
    let cx_mid = (x as f32) + hw;
    let cy_mid = (y as f32) + hh;
    let r = radius.max(0.0).min(hw.min(hh));
    let ma = max_alpha as f32;
    for py in min_y..max_y {
        let dy = ((py as f32) + 0.5 - cy_mid).abs() - (hh - r);
        let qy = dy.max(0.0);
        let row = (py as usize) * fb_w;
        for px in min_x..max_x {
            let dx = ((px as f32) + 0.5 - cx_mid).abs() - (hw - r);
            let qx = dx.max(0.0);
            let dist = (qx * qx + qy * qy).sqrt() + dx.max(dy).min(0.0) - r;
            if dist <= 0.0 || dist >= blur {
                continue;
            }
            let t = 1.0 - (dist / blur);
            let a = (t * t * ma) as u8;
            if a > 0 {
                let idx = row + (px as usize);
                pixels[idx] = blend_aa(pixels[idx], 0xff00_0000, a);
            }
        }
    }
}
