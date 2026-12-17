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

use crate::value::Value;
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
    Serif,
    SerifBold,
    SerifItalic,
}

impl FontKind {
    pub fn parse(s: &str) -> Self {
        match s.trim_start_matches(':') {
            "sans-bold" | "bold" | "heading" | "title" | "display" => FontKind::SansBold,
            "mono" | "code" => FontKind::Mono,
            "mono-bold" | "mono-label" => FontKind::MonoBold,
            "serif" | "book" | "prose" => FontKind::Serif,
            "serif-bold" | "book-bold" => FontKind::SerifBold,
            "serif-italic" | "italic" | "book-italic" => FontKind::SerifItalic,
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
    ttf_faces: HashMap<FontKind, (crate::ttf_font::TtfFont, String)>,
    cur_px: HashMap<FontKind, u32>,
    metrics: HashMap<(FontKind, u32), FaceMetrics>,
    glyphs: HashMap<(FontKind, u32, char), CachedGlyph>,
}

unsafe impl Send for FtEngine {}

fn fc_match_font(pattern: &str) -> Option<String> {
    let out = std::process::Command::new("fc-match")
        .args(["-f", "%{file}", pattern])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let path = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if !path.is_empty() && Path::new(&path).exists() {
        Some(path)
    } else {
        None
    }
}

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
    let fc_pat = match env_var {
        "ENCHANT_FONT_SANS" => Some("sans-serif:style=Regular"),
        "ENCHANT_FONT_SANS_BOLD" => Some("sans-serif:style=Bold"),
        "ENCHANT_FONT_MONO" => Some("monospace:style=Regular"),
        "ENCHANT_FONT_MONO_BOLD" => Some("monospace:style=Bold"),
        "ENCHANT_FONT_SERIF" => Some("serif:style=Regular"),
        "ENCHANT_FONT_SERIF_BOLD" => Some("serif:style=Bold"),
        "ENCHANT_FONT_SERIF_ITALIC" => Some("serif:style=Italic"),
        _ => None,
    };
    fc_pat.and_then(fc_match_font)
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
        #[cfg(target_os = "macos")]
        "libfreetype.6.dylib".to_string(),
        #[cfg(target_os = "macos")]
        "/opt/homebrew/lib/libfreetype.6.dylib".to_string(),
        #[cfg(target_os = "macos")]
        "/usr/local/lib/libfreetype.6.dylib".to_string(),
        "libfreetype.so.6".to_string(),
        "/usr/lib/libfreetype.so.6".to_string(),
        "/usr/lib64/libfreetype.so.6".to_string(),
        "/usr/lib/x86_64-linux-gnu/libfreetype.so.6".to_string(),
        "/usr/lib/aarch64-linux-gnu/libfreetype.so.6".to_string(),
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
            ttf_faces: HashMap::new(),
            cur_px: HashMap::new(),
            metrics: HashMap::new(),
            glyphs: HashMap::new(),
        };
        #[cfg(all(target_os = "linux", target_pointer_width = "64"))]
        unsafe {
            let handle = open_freetype_lib();
            if !handle.is_null() {
                let fn_init: Option<FnInitFreeType> = load_ft_sym(handle, "FT_Init_FreeType");
                let fn_new_face: Option<FnNewFace> = load_ft_sym(handle, "FT_New_Face");
                let fn_set_px: Option<FnSetPixelSizes> = load_ft_sym(handle, "FT_Set_Pixel_Sizes");
                let fn_load_char: Option<FnLoadChar> = load_ft_sym(handle, "FT_Load_Char");
                if let (Some(f_init), Some(f_face), Some(f_px), Some(f_load)) =
                    (fn_init, fn_new_face, fn_set_px, fn_load_char)
                {
                    let mut ft_lib: *mut c_void = std::ptr::null_mut();
                    if f_init(&mut ft_lib) == 0 && !ft_lib.is_null() {
                        eng.lib = ft_lib;
                        eng.fn_new_face = Some(f_face);
                        eng.fn_set_px = Some(f_px);
                        eng.fn_load_char = Some(f_load);
                        for (kind, path_opt) in default_font_candidates() {
                            if let Some(p) = path_opt {
                                if let Ok(cs) = CString::new(p.as_str()) {
                                    let mut face: *mut c_void = std::ptr::null_mut();
                                    if f_face(ft_lib, cs.as_ptr(), 0, &mut face) == 0
                                        && !face.is_null()
                                    {
                                        eng.faces.insert(kind, (face, p));
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        // Pure-Rust TrueType fallback (works on static musl, 32-bit armv7, aarch64,
        // macOS, and anywhere libfreetype dlopen is unavailable).
        if eng.faces.is_empty() {
            for (kind, path_opt) in default_font_candidates() {
                if let Some(p) = path_opt {
                    if let Some(ttf) = crate::ttf_font::TtfFont::from_file(&p) {
                        eng.ttf_faces.insert(kind, (ttf, p));
                    }
                }
            }
        }
        eng.available = !eng.faces.is_empty() || !eng.ttf_faces.is_empty();
        eng
    }

    fn ttf_for(&self, kind: FontKind) -> Option<&crate::ttf_font::TtfFont> {
        self.ttf_faces
            .get(&kind)
            .or_else(|| match kind {
                FontKind::SerifBold | FontKind::SerifItalic => self.ttf_faces.get(&FontKind::Serif),
                FontKind::SansBold => self.ttf_faces.get(&FontKind::Sans),
                FontKind::MonoBold => self.ttf_faces.get(&FontKind::Mono),
                _ => None,
            })
            .or_else(|| self.ttf_faces.get(&FontKind::Serif))
            .or_else(|| self.ttf_faces.get(&FontKind::Sans))
            .or_else(|| self.ttf_faces.values().next())
            .map(|(f, _)| f)
    }

    fn ensure_size(&mut self, kind: FontKind, px: u32) -> Option<(*mut c_void, FaceMetrics)> {
        let px = px.clamp(8, 160);
        if let Some(ttf) = self.ttf_for(kind) {
            let sm = ttf.metrics(px);
            let m = FaceMetrics { ascent: sm.ascent, descent: sm.descent, line_h: sm.line_h };
            self.metrics.insert((kind, px), m);
            return Some((std::ptr::null_mut(), m));
        }
        let face = self
            .faces
            .get(&kind)
            .or_else(|| self.faces.get(&FontKind::Sans))
            .or_else(|| self.faces.values().next())?
            .0;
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
        let px = px.clamp(8, 160);
        if let Some(g) = self.glyphs.get(&(kind, px, ch)) {
            return Some(g.clone());
        }
        if let Some(ttf) = self.ttf_for(kind) {
            let rg = ttf.rasterize(ch, px);
            let g = CachedGlyph {
                w: rg.w,
                h: rg.h,
                left: rg.left,
                top: rg.top,
                adv_x: rg.adv_x,
                alpha: rg.alpha,
            };
            if self.glyphs.len() > 8192 {
                self.glyphs.clear();
            }
            self.glyphs.insert((kind, px, ch), g.clone());
            return Some(g);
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

    fn kern(&self, kind: FontKind, px: u32, prev: char, next: char) -> i32 {
        self.ttf_for(kind)
            .map_or(0, |t| t.kern_px(prev, next, px.clamp(8, 160)))
    }
}

fn default_font_candidates() -> Vec<(FontKind, Option<String>)> {
    let sans_p = find_first_existing(
        "ENCHANT_FONT_SANS",
        &[
            "/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf",
            "/usr/share/fonts/TTF/OpenSans-Regular.ttf",
            "/usr/share/fonts/ttf/noto/NotoSans-Regular.ttf",
            "/usr/share/fonts/noto/NotoSans-Regular.ttf",
            "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
            "/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
            "/usr/share/fonts/truetype/LiberationSans-Regular.ttf",
            "/usr/share/fonts/TTF/DejaVuSans.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        ],
    );
    let sans_b_p = find_first_existing(
        "ENCHANT_FONT_SANS_BOLD",
        &[
            "/usr/share/fonts/TTF/OpenSans-SemiBold.ttf",
            "/usr/share/fonts/TTF/OpenSans-Bold.ttf",
            "/usr/share/fonts/ttf/noto/NotoSans-Bold.ttf",
            "/usr/share/fonts/noto/NotoSans-Bold.ttf",
            "/usr/share/fonts/truetype/noto/NotoSans-Bold.ttf",
            "/usr/share/fonts/liberation/LiberationSans-Bold.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
            "/usr/share/fonts/truetype/LiberationSans-Bold.ttf",
            "/usr/share/fonts/TTF/DejaVuSans-Bold.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
        ],
    )
    .or_else(|| sans_p.clone());

    let mono_p = find_first_existing(
        "ENCHANT_FONT_MONO",
        &[
            "/usr/share/fonts/TTF/JetBrainsMonoNLNerdFont-Regular.ttf",
            "/usr/share/fonts/Adwaita/AdwaitaMono-Regular.ttf",
            "/usr/share/fonts/ttf/noto/NotoMono-Regular.ttf",
            "/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
            "/usr/share/fonts/truetype/LiberationMono-Regular.ttf",
            "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
        ],
    )
    .or_else(|| sans_p.clone());

    let mono_b_p = find_first_existing(
        "ENCHANT_FONT_MONO_BOLD",
        &[
            "/usr/share/fonts/TTF/JetBrainsMonoNLNerdFont-Bold.ttf",
            "/usr/share/fonts/Adwaita/AdwaitaMono-Bold.ttf",
            "/usr/share/fonts/liberation/LiberationMono-Bold.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationMono-Bold.ttf",
            "/usr/share/fonts/truetype/LiberationMono-Bold.ttf",
            "/usr/share/fonts/TTF/DejaVuSansMono-Bold.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
        ],
    )
    .or_else(|| mono_p.clone());

    let serif_p = find_first_existing(
        "ENCHANT_FONT_SERIF",
        &[
            "/usr/share/fonts/ttf/ebgaramond/EBGaramond-Regular.ttf",
            "/usr/share/fonts/ttf/noto/NotoSerif-Regular.ttf",
            "/usr/share/fonts/noto/NotoSerif-Regular.ttf",
            "/usr/share/fonts/truetype/noto/NotoSerif-Regular.ttf",
            "/usr/share/fonts/liberation/LiberationSerif-Regular.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSerif-Regular.ttf",
            "/usr/share/fonts/truetype/LiberationSerif-Regular.ttf",
            "/usr/share/fonts/TTF/DejaVuSerif.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf",
        ],
    )
    .or_else(|| sans_p.clone());

    let serif_b_p = find_first_existing(
        "ENCHANT_FONT_SERIF_BOLD",
        &[
            "/usr/share/fonts/ttf/ebgaramond/EBGaramond-Bold.ttf",
            "/usr/share/fonts/ttf/noto/NotoSerif-Bold.ttf",
            "/usr/share/fonts/noto/NotoSerif-Bold.ttf",
            "/usr/share/fonts/truetype/noto/NotoSerif-Bold.ttf",
            "/usr/share/fonts/liberation/LiberationSerif-Bold.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSerif-Bold.ttf",
            "/usr/share/fonts/truetype/LiberationSerif-Bold.ttf",
            "/usr/share/fonts/TTF/DejaVuSerif-Bold.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSerif-Bold.ttf",
        ],
    )
    .or_else(|| serif_p.clone());

    let serif_i_p = find_first_existing(
        "ENCHANT_FONT_SERIF_ITALIC",
        &[
            "/usr/share/fonts/ttf/ebgaramond/EBGaramond-Italic.ttf",
            "/usr/share/fonts/ttf/noto/NotoSerif-Italic.ttf",
            "/usr/share/fonts/noto/NotoSerif-Italic.ttf",
            "/usr/share/fonts/truetype/noto/NotoSerif-Italic.ttf",
            "/usr/share/fonts/liberation/LiberationSerif-Italic.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSerif-Italic.ttf",
            "/usr/share/fonts/truetype/LiberationSerif-Italic.ttf",
            "/usr/share/fonts/TTF/DejaVuSerif-Italic.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSerif-Italic.ttf",
        ],
    )
    .or_else(|| serif_p.clone());

    vec![
        (FontKind::Sans, sans_p),
        (FontKind::SansBold, sans_b_p),
        (FontKind::Mono, mono_p),
        (FontKind::MonoBold, mono_b_p),
        (FontKind::Serif, serif_p),
        (FontKind::SerifBold, serif_b_p),
        (FontKind::SerifItalic, serif_i_p),
    ]
}

pub fn load_font(kind: FontKind, path: &str) -> Result<bool, String> {
    let ttf = crate::ttf_font::TtfFont::from_file(path)
        .ok_or_else(|| format!("ec.gfx/load-font!: failed to load TrueType font {}", path))?;
    let mut eng = engine().lock().unwrap();
    eng.ttf_faces.insert(kind, (ttf, path.to_string()));
    eng.glyphs.retain(|&(k, _, _), _| k != kind);
    eng.metrics.retain(|&(k, _), _| k != kind);
    eng.available = true;
    Ok(true)
}

fn engine() -> &'static Mutex<FtEngine> {
    static FT: OnceLock<Mutex<FtEngine>> = OnceLock::new();
    FT.get_or_init(|| Mutex::new(FtEngine::init()))
}

pub fn font_info() -> (bool, Vec<(String, String)>) {
    let eng = engine().lock().unwrap();
    let mut list: Vec<(String, String)> = eng
        .faces
        .iter()
        .map(|(k, (_, p))| (format!("{:?}", k), p.clone()))
        .collect();
    for (k, (_, p)) in &eng.ttf_faces {
        list.push((format!("{:?}", k), p.clone()));
    }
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
    let mut prev: Option<char> = None;
    for ch in text.chars() {
        if let Some(p) = prev {
            total_w += eng.kern(kind, px, p, ch);
        }
        if let Some(g) = eng.get_glyph(kind, px, ch) {
            total_w += g.adv_x;
        } else {
            total_w += (px as i32) / 2;
        }
        prev = Some(ch);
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
    let mut prev: Option<char> = None;
    for ch_val in text.chars() {
        if let Some(p) = prev {
            pen_x += eng.kern(kind, px, p, ch_val);
        }
        if pen_x >= max_x {
            break;
        }
        let Some(g) = eng.get_glyph(kind, px, ch_val) else {
            pen_x += (px as i32) / 2;
            prev = Some(ch_val);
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
        prev = Some(ch_val);
    }
    true
}

/// Draw an anti-aliased round-capped ink capsule from `(x0, y0)` to `(x1, y1)`
/// with stroke radius `r` and ARGB color (alpha controls highlighter/ink opacity).
/// Returns the tight damaged bounding box `[x, y, w, h]` inside the framebuffer.
pub fn draw_stroke(
    pixels: &mut [u32],
    fb_w: usize,
    fb_h: usize,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    radius: f32,
    argb: u32,
) -> Option<(usize, usize, usize, usize)> {
    let src_alpha = ((argb >> 24) & 0xff) as f32 / 255.0;
    if src_alpha <= 0.0 || fb_w == 0 || fb_h == 0 {
        return None;
    }
    let r = radius.max(0.5);
    let pad = r + 1.5;
    let min_x = ((x0.min(x1) - pad).floor() as i32).max(0) as usize;
    let min_y = ((y0.min(y1) - pad).floor() as i32).max(0) as usize;
    let max_x = ((x0.max(x1) + pad).ceil() as i32).min(fb_w as i32).max(0) as usize;
    let max_y = ((y0.max(y1) + pad).ceil() as i32).min(fb_h as i32).max(0) as usize;
    if min_x >= max_x || min_y >= max_y {
        return None;
    }
    let dx = x1 - x0;
    let dy = y1 - y0;
    let len_sq = dx * dx + dy * dy;
    let inv_len_sq = if len_sq > 1e-6 { 1.0 / len_sq } else { 0.0 };

    for py in min_y..max_y {
        let fy = py as f32 + 0.5;
        let row = py * fb_w;
        for px in min_x..max_x {
            let fx = px as f32 + 0.5;
            let t = if inv_len_sq > 0.0 {
                ((fx - x0) * dx + (fy - y0) * dy) * inv_len_sq
            } else {
                0.0
            }
            .clamp(0.0, 1.0);
            let cx = x0 + t * dx;
            let cy = y0 + t * dy;
            let dist = ((fx - cx) * (fx - cx) + (fy - cy) * (fy - cy)).sqrt();
            let cov = (r + 0.5 - dist).clamp(0.0, 1.0);
            if cov > 0.0 {
                let a = (cov * src_alpha * 255.0 + 0.5) as u8;
                if a > 0 {
                    pixels[row + px] = blend_aa(pixels[row + px], argb, a);
                }
            }
        }
    }
    Some((min_x, min_y, max_x - min_x, max_y - min_y))
}

pub fn draw_circle(
    pixels: &mut [u32],
    fb_w: usize,
    fb_h: usize,
    cx: f32,
    cy: f32,
    radius: f32,
    argb: u32,
) -> Option<(usize, usize, usize, usize)> {
    draw_stroke(pixels, fb_w, fb_h, cx, cy, cx, cy, radius, argb)
}

pub fn blit_alpha_mask(
    pixels: &mut [u32],
    fb_w: usize,
    fb_h: usize,
    x: i32,
    y: i32,
    w: usize,
    h: usize,
    alpha: &[u8],
    argb: u32,
    cx0: i32,
    cy0: i32,
    cw: i32,
    ch: i32,
) {
    let min_x = cx0.max(0);
    let min_y = cy0.max(0);
    let max_x = (cx0 + cw).min(fb_w as i32);
    let max_y = (cy0 + ch).min(fb_h as i32);
    if min_x >= max_x || min_y >= max_y {
        return;
    }
    let src_alpha = ((argb >> 24) & 0xff) as u32;
    if src_alpha == 0 {
        return;
    }
    for ry in 0..h {
        let py = y + ry as i32;
        if py < min_y || py >= max_y {
            continue;
        }
        let fb_row = (py as usize) * fb_w;
        let a_row = ry * w;
        for rx in 0..w {
            let px = x + rx as i32;
            if px < min_x || px >= max_x {
                continue;
            }
            let a0 = alpha[a_row + rx] as u32;
            if a0 > 0 {
                let a = ((a0 * src_alpha + 127) / 255) as u8;
                let idx = fb_row + px as usize;
                pixels[idx] = blend_aa(pixels[idx], argb, a);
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
    tint: u32,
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
                pixels[idx] = blend_aa(pixels[idx], tint, a);
            }
        }
    }
}

// ── Dynamic Font-Face Registry (`ec.font/*`) & GLES3 RGBA8 Text Rasterizer ──
//
// Native rationale: FreeType / TrueType outline rasterization and OS font file
// loading sit at the native boundary; CSS font-stack resolution, weight/italic
// matching, tracking, and text decorations live in pure Enchant (`ui.style.font`).

struct DynamicFace {
    label: String,
    ttf: Option<crate::ttf_font::TtfFont>,
    ft_face: *mut c_void,
}

unsafe impl Send for DynamicFace {}

struct DynamicFaceTable {
    next_id: u64,
    faces: HashMap<u64, DynamicFace>,
}

fn dyn_faces() -> &'static Mutex<DynamicFaceTable> {
    static TABLE: OnceLock<Mutex<DynamicFaceTable>> = OnceLock::new();
    TABLE.get_or_init(|| Mutex::new(DynamicFaceTable { next_id: 1, faces: HashMap::new() }))
}

pub fn load_dynamic_face_path(path: &str, face_index: i64) -> Result<u64, String> {
    let ttf = crate::ttf_font::TtfFont::from_file(path);
    let mut ft_face: *mut c_void = std::ptr::null_mut();
    if ttf.is_none() {
        let eng = engine().lock().unwrap();
        if let Some(f_new) = eng.fn_new_face {
            if !eng.lib.is_null() {
                if let Ok(cs) = CString::new(path) {
                    unsafe {
                        let _ = f_new(eng.lib, cs.as_ptr(), face_index, &mut ft_face);
                    }
                }
            }
        }
    }
    if ttf.is_none() && ft_face.is_null() {
        return Err(format!("ec.font/load-face!: failed to load font from {}", path));
    }
    let mut tab = dyn_faces().lock().unwrap();
    let id = tab.next_id;
    tab.next_id += 1;
    tab.faces.insert(id, DynamicFace { label: path.to_string(), ttf, ft_face });
    Ok(id)
}

pub fn load_dynamic_face_bytes(bytes: Vec<u8>) -> Result<u64, String> {
    let ttf = crate::ttf_font::TtfFont::from_bytes(bytes)
        .ok_or_else(|| "ec.font/load-face-bytes!: invalid or unsupported TrueType bytes".to_string())?;
    let mut tab = dyn_faces().lock().unwrap();
    let id = tab.next_id;
    tab.next_id += 1;
    tab.faces.insert(id, DynamicFace { label: format!("memory-face-{}", id), ttf: Some(ttf), ft_face: std::ptr::null_mut() });
    Ok(id)
}

pub fn measure_dynamic_face(face_id: u64, text: &str, px: u32) -> Result<(i32, i32, i32, i32), String> {
    let tab = dyn_faces().lock().unwrap();
    let face = tab.faces.get(&face_id).ok_or_else(|| format!("ec.font/metrics: unknown face-id {}", face_id))?;
    let px = px.clamp(8, 160);
    if let Some(ref ttf) = face.ttf {
        let m = ttf.metrics(px);
        let mut total_w = 0i32;
        let mut prev: Option<char> = None;
        for ch in text.chars() {
            if let Some(p) = prev {
                total_w += ttf.kern_px(p, ch, px);
            }
            let g = ttf.rasterize(ch, px);
            total_w += g.adv_x;
            prev = Some(ch);
        }
        Ok((total_w, m.line_h, m.ascent, m.descent))
    } else {
        Ok(((text.chars().count() as i32) * ((px as i32) * 6 / 10).max(6), (px as i32) + 4, (px as i32) * 4 / 5, (px as i32) / 5))
    }
}

/// Rasterize a shaped text run into a premultiplied RGBA8 bitmap for `gl_ec.rs`.
/// Used automatically on Linux/Wayland EGL when Android's JNI rasterizer is not installed.
pub fn rasterize_text_rgba(text: &str, size_px: i32, weight: i32, argb: i32) -> Option<(i32, i32, Vec<u8>)> {
    if text.is_empty() {
        return None;
    }
    let px = size_px.clamp(8, 160) as u32;
    let kind = if weight >= 3 { FontKind::SansBold } else { FontKind::Sans };
    let (w, h, _, _) = measure_text(text, kind, px);
    let bw = (w + 4).max(1) as usize;
    let bh = (h + 4).max(1) as usize;
    let mut fb = vec![0u32; bw * bh];
    if !draw_text_aa(&mut fb, bw, bh, 1, 1, text, argb as u32, kind, px, 0, 0, bw as i32, bh as i32) {
        return None;
    }
    let src_r = ((argb as u32 >> 16) & 0xff) as u8;
    let src_g = ((argb as u32 >> 8) & 0xff) as u8;
    let src_b = (argb as u32 & 0xff) as u8;
    let mut rgba = vec![0u8; bw * bh * 4];
    for (i, &p) in fb.iter().enumerate() {
        // draw_text_aa blends over 0x00000000; recover coverage from channel energy
        let pr = ((p >> 16) & 0xff) as u32;
        let pg = ((p >> 8) & 0xff) as u32;
        let pb = (p & 0xff) as u32;
        let max_s = (src_r as u32).max(src_g as u32).max(src_b as u32).max(1);
        let max_p = pr.max(pg).max(pb);
        let a = if p == 0 { 0u8 } else { ((max_p * 255) / max_s).min(255) as u8 };
        let o = i * 4;
        rgba[o] = ((src_r as u32 * a as u32 + 127) / 255) as u8;
        rgba[o + 1] = ((src_g as u32 * a as u32 + 127) / 255) as u8;
        rgba[o + 2] = ((src_b as u32 * a as u32 + 127) / 255) as u8;
        rgba[o + 3] = a;
    }
    Some((bw as i32, bh as i32, rgba))
}

pub fn eval_font_prim(name: &str, args: &[Value]) -> Option<Result<Value, String>> {
    match name {
        "ec.font/load-face!" => {
            if args.is_empty() {
                return Some(Err("ec.font/load-face! expects (path [face-index])".into()));
            }
            let Some(path) = args[0].as_str_owned() else {
                return Some(Err("ec.font/load-face!: path must be a string".into()));
            };
            let idx = args.get(1).and_then(|v| v.as_int()).unwrap_or(0);
            Some(load_dynamic_face_path(&path, idx).map(|id| Value::int(id as i64)))
        }
        "ec.font/load-face-bytes!" => {
            if args.is_empty() {
                return Some(Err("ec.font/load-face-bytes! expects (bytes)".into()));
            }
            let bytes = if let Some(b) = args[0].as_bytes() {
                b.to_vec()
            } else if let Some(s) = args[0].as_str_owned() {
                s.into_bytes()
            } else {
                return Some(Err("ec.font/load-face-bytes!: expected bytes".into()));
            };
            Some(load_dynamic_face_bytes(bytes).map(|id| Value::int(id as i64)))
        }
        "ec.font/metrics" => {
            if args.len() < 3 {
                return Some(Err("ec.font/metrics expects (face-id text px)".into()));
            }
            let fid = args[0].as_int().unwrap_or(0) as u64;
            let txt = args[1].as_str_owned().unwrap_or_default();
            let px = args[2].as_int().unwrap_or(14).clamp(8, 160) as u32;
            Some(measure_dynamic_face(fid, &txt, px).map(|(w, h, asc, desc)| {
                let mut m = Value::empty_map();
                m = m.map_assoc(Value::keyword("w"), Value::int(w as i64));
                m = m.map_assoc(Value::keyword("h"), Value::int(h as i64));
                m = m.map_assoc(Value::keyword("ascent"), Value::int(asc as i64));
                m = m.map_assoc(Value::keyword("descent"), Value::int(desc as i64));
                m
            }))
        }
        "ec.font/list-faces" => {
            let tab = dyn_faces().lock().unwrap();
            let items: Vec<Value> = tab.faces.iter().map(|(&id, f)| {
                let mut m = Value::empty_map();
                m = m.map_assoc(Value::keyword("id"), Value::int(id as i64));
                m = m.map_assoc(Value::keyword("label"), Value::string(&f.label));
                m
            }).collect();
            Some(Ok(Value::vec(items)))
        }
        _ => None,
    }
}
