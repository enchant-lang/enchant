//! Zero-crate pure-Rust TrueType (`.ttf`) outline parser and analytical
//! anti-aliased scanline rasterizer.
//!
//! Native rationale: static musl builds (including 32-bit `armv7` for
//! reMarkable 1/2 and `aarch64` for Paper Pro) cannot `dlopen` host
//! `libfreetype.so.6`, and `ft_font.rs`'s FreeType struct offsets are LP64-only.
//! This module renders crisp, kerned, anti-aliased TrueType glyphs on every
//! architecture with zero C dependencies or external crates.

use std::collections::HashMap;
use std::fs;
use std::path::Path;

#[derive(Clone)]
pub struct RasterGlyph {
    pub w: usize,
    pub h: usize,
    pub left: i32,
    pub top: i32,
    pub adv_x: i32,
    pub alpha: Vec<u8>,
}

#[derive(Clone, Copy)]
pub struct ScaledMetrics {
    pub ascent: i32,
    pub descent: i32,
    pub line_h: i32,
}

#[derive(Clone, Copy)]
struct TableRec {
    offset: usize,
    length: usize,
}

pub struct TtfFont {
    data: Vec<u8>,
    units_per_em: f32,
    ascent: i16,
    descent: i16,
    line_gap: i16,
    num_glyphs: u16,
    num_hmetrics: u16,
    index_to_loc_format: i16,
    cmap_off: usize,
    cmap_fmt: u16,
    hmtx_off: usize,
    loca_off: usize,
    glyf_off: usize,
    glyf_len: usize,
    kern_pairs: HashMap<(u16, u16), i16>,
}

fn u16_be(b: &[u8], off: usize) -> Option<u16> {
    let s = b.get(off..off + 2)?;
    Some(u16::from_be_bytes([s[0], s[1]]))
}

fn i16_be(b: &[u8], off: usize) -> Option<i16> {
    Some(u16_be(b, off)? as i16)
}

fn u32_be(b: &[u8], off: usize) -> Option<u32> {
    let s = b.get(off..off + 4)?;
    Some(u32::from_be_bytes([s[0], s[1], s[2], s[3]]))
}

impl TtfFont {
    pub fn from_file(path: impl AsRef<Path>) -> Option<Self> {
        let data = fs::read(path).ok()?;
        Self::from_bytes(data)
    }

    pub fn from_bytes(data: Vec<u8>) -> Option<Self> {
        if data.len() < 12 {
            return None;
        }
        let sfnt = u32_be(&data, 0)?;
        // TrueType (0x00010000 or 'true'). Reject CFF/OTF ('OTTO') cleanly.
        if sfnt != 0x0001_0000 && sfnt != 0x7472_7565 {
            return None;
        }
        let num_tables = u16_be(&data, 4)? as usize;
        let mut tables = HashMap::new();
        for i in 0..num_tables {
            let rec = 12 + i * 16;
            if rec + 16 > data.len() {
                break;
            }
            let tag: [u8; 4] = [data[rec], data[rec + 1], data[rec + 2], data[rec + 3]];
            let offset = u32_be(&data, rec + 8)? as usize;
            let length = u32_be(&data, rec + 12)? as usize;
            if offset <= data.len() && length <= data.len() - offset {
                tables.insert(tag, TableRec { offset, length });
            }
        }

        let head = *tables.get(b"head")?;
        let maxp = *tables.get(b"maxp")?;
        let hhea = *tables.get(b"hhea")?;
        let hmtx = *tables.get(b"hmtx")?;
        let loca = *tables.get(b"loca")?;
        let glyf = *tables.get(b"glyf")?;
        let cmap = *tables.get(b"cmap")?;

        let upem = u16_be(&data, head.offset + 18)?;
        if upem == 0 {
            return None;
        }
        let index_to_loc_format = i16_be(&data, head.offset + 50)?;
        let num_glyphs = u16_be(&data, maxp.offset + 4)?;
        let ascent = i16_be(&data, hhea.offset + 4)?;
        let descent = i16_be(&data, hhea.offset + 6)?;
        let line_gap = i16_be(&data, hhea.offset + 8)?;
        let num_hmetrics = u16_be(&data, hhea.offset + 34)?;

        let (cmap_off, cmap_fmt) = select_cmap(&data, cmap)?;
        let kern_pairs = tables
            .get(b"kern")
            .map(|k| parse_kern(&data, *k))
            .unwrap_or_default();

        Some(TtfFont {
            data,
            units_per_em: upem as f32,
            ascent,
            descent,
            line_gap,
            num_glyphs,
            num_hmetrics,
            index_to_loc_format,
            cmap_off,
            cmap_fmt,
            hmtx_off: hmtx.offset,
            loca_off: loca.offset,
            glyf_off: glyf.offset,
            glyf_len: glyf.length,
            kern_pairs,
        })
    }

    pub fn scale_for_px(&self, px: u32) -> f32 {
        (px as f32) / self.units_per_em
    }

    pub fn metrics(&self, px: u32) -> ScaledMetrics {
        let s = self.scale_for_px(px);
        let ascent = ((self.ascent as f32) * s).round().max(1.0) as i32;
        let descent = ((-self.descent as f32) * s).round().max(1.0) as i32;
        let gap = ((self.line_gap as f32) * s).round().max(0.0) as i32;
        let line_h = (ascent + descent + gap).max(((px as f32) * 1.25).round() as i32);
        ScaledMetrics { ascent, descent, line_h }
    }

    pub fn glyph_index(&self, ch: char) -> u16 {
        let cp = ch as u32;
        match self.cmap_fmt {
            4 => lookup_cmap4(&self.data, self.cmap_off, cp),
            12 => lookup_cmap12(&self.data, self.cmap_off, cp),
            _ => 0,
        }
    }

    pub fn kern_px(&self, prev: char, next: char, px: u32) -> i32 {
        if self.kern_pairs.is_empty() {
            return 0;
        }
        let g1 = self.glyph_index(prev);
        let g2 = self.glyph_index(next);
        match self.kern_pairs.get(&(g1, g2)) {
            Some(&val) => ((val as f32) * self.scale_for_px(px)).round() as i32,
            None => 0,
        }
    }

    fn hmetrics(&self, gid: u16) -> (u16, i16) {
        if self.num_hmetrics == 0 {
            return (0, 0);
        }
        let g = gid as usize;
        let n = self.num_hmetrics as usize;
        if g < n {
            let off = self.hmtx_off + g * 4;
            let adv = u16_be(&self.data, off).unwrap_or(0);
            let lsb = i16_be(&self.data, off + 2).unwrap_or(0);
            (adv, lsb)
        } else {
            let last_off = self.hmtx_off + (n - 1) * 4;
            let adv = u16_be(&self.data, last_off).unwrap_or(0);
            let lsb_off = self.hmtx_off + n * 4 + (g - n) * 2;
            let lsb = i16_be(&self.data, lsb_off).unwrap_or(0);
            (adv, lsb)
        }
    }

    fn glyph_range(&self, gid: u16) -> Option<(usize, usize)> {
        if gid >= self.num_glyphs {
            return None;
        }
        let g = gid as usize;
        let (a, b) = if self.index_to_loc_format == 0 {
            let o1 = (u16_be(&self.data, self.loca_off + g * 2)? as usize) * 2;
            let o2 = (u16_be(&self.data, self.loca_off + (g + 1) * 2)? as usize) * 2;
            (o1, o2)
        } else {
            let o1 = u32_be(&self.data, self.loca_off + g * 4)? as usize;
            let o2 = u32_be(&self.data, self.loca_off + (g + 1) * 4)? as usize;
            (o1, o2)
        };
        if a >= b || b > self.glyf_len {
            return None;
        }
        Some((self.glyf_off + a, self.glyf_off + b))
    }

    fn collect_contours(&self, gid: u16, xf: [f32; 6], depth: u8, out: &mut Vec<Vec<(f32, f32, bool)>>) {
        if depth > 8 {
            return;
        }
        let Some((start, end)) = self.glyph_range(gid) else {
            return;
        };
        if start + 10 > end {
            return;
        }
        let num_contours = i16_be(&self.data, start).unwrap_or(0);
        if num_contours >= 0 {
            self.parse_simple_glyph(start, end, num_contours as usize, xf, out);
        } else {
            self.parse_compound_glyph(start + 10, end, xf, depth + 1, out);
        }
    }

    fn parse_simple_glyph(
        &self,
        start: usize,
        end: usize,
        num_contours: usize,
        xf: [f32; 6],
        out: &mut Vec<Vec<(f32, f32, bool)>>,
    ) {
        if num_contours == 0 {
            return;
        }
        let mut pos = start + 10;
        let mut end_pts = Vec::with_capacity(num_contours);
        for _ in 0..num_contours {
            let Some(ep) = u16_be(&self.data, pos) else { return; };
            end_pts.push(ep as usize);
            pos += 2;
        }
        let num_pts = match end_pts.last() {
            Some(&last) => last + 1,
            None => return,
        };
        let Some(instr_len) = u16_be(&self.data, pos) else { return; };
        pos += 2 + instr_len as usize;
        if pos > end {
            return;
        }

        let mut flags = Vec::with_capacity(num_pts);
        while flags.len() < num_pts && pos < end {
            let fl = self.data[pos];
            pos += 1;
            flags.push(fl);
            if fl & 0x08 != 0 && pos < end {
                let rep = self.data[pos] as usize;
                pos += 1;
                for _ in 0..rep {
                    if flags.len() < num_pts {
                        flags.push(fl);
                    }
                }
            }
        }
        if flags.len() < num_pts {
            return;
        }

        let mut xs = vec![0i32; num_pts];
        let mut x = 0i32;
        for i in 0..num_pts {
            let fl = flags[i];
            if fl & 0x02 != 0 {
                if pos >= end { return; }
                let dx = self.data[pos] as i32;
                pos += 1;
                x += if fl & 0x10 != 0 { dx } else { -dx };
            } else if fl & 0x10 == 0 {
                let Some(dx) = i16_be(&self.data, pos) else { return; };
                pos += 2;
                x += dx as i32;
            }
            xs[i] = x;
        }

        let mut ys = vec![0i32; num_pts];
        let mut y = 0i32;
        for i in 0..num_pts {
            let fl = flags[i];
            if fl & 0x04 != 0 {
                if pos >= end { return; }
                let dy = self.data[pos] as i32;
                pos += 1;
                y += if fl & 0x20 != 0 { dy } else { -dy };
            } else if fl & 0x20 == 0 {
                let Some(dy) = i16_be(&self.data, pos) else { return; };
                pos += 2;
                y += dy as i32;
            }
            ys[i] = y;
        }

        let mut c_start = 0usize;
        for &c_end in &end_pts {
            if c_end >= num_pts || c_end < c_start {
                break;
            }
            let mut pts = Vec::with_capacity(c_end - c_start + 1);
            for i in c_start..=c_end {
                let px = xs[i] as f32;
                let py = ys[i] as f32;
                let tx = xf[0] * px + xf[2] * py + xf[4];
                let ty = xf[1] * px + xf[3] * py + xf[5];
                pts.push((tx, ty, (flags[i] & 0x01) != 0));
            }
            if pts.len() >= 2 {
                out.push(pts);
            }
            c_start = c_end + 1;
        }
    }

    fn parse_compound_glyph(
        &self,
        mut pos: usize,
        end: usize,
        parent: [f32; 6],
        depth: u8,
        out: &mut Vec<Vec<(f32, f32, bool)>>,
    ) {
        const ARG_1_AND_2_ARE_WORDS: u16 = 0x0001;
        const ARGS_ARE_XY_VALUES: u16 = 0x0002;
        const WE_HAVE_A_SCALE: u16 = 0x0008;
        const MORE_COMPONENTS: u16 = 0x0020;
        const WE_HAVE_AN_X_AND_Y_SCALE: u16 = 0x0040;
        const WE_HAVE_A_TWO_BY_TWO: u16 = 0x0080;

        loop {
            if pos + 4 > end {
                break;
            }
            let Some(flags) = u16_be(&self.data, pos) else { break; };
            let Some(sub_gid) = u16_be(&self.data, pos + 2) else { break; };
            pos += 4;

            let (dx, dy) = if flags & ARG_1_AND_2_ARE_WORDS != 0 {
                let Some(a1) = i16_be(&self.data, pos) else { break; };
                let Some(a2) = i16_be(&self.data, pos + 2) else { break; };
                pos += 4;
                if flags & ARGS_ARE_XY_VALUES != 0 { (a1 as f32, a2 as f32) } else { (0.0, 0.0) }
            } else {
                if pos + 2 > end { break; }
                let a1 = self.data[pos] as i8 as f32;
                let a2 = self.data[pos + 1] as i8 as f32;
                pos += 2;
                if flags & ARGS_ARE_XY_VALUES != 0 { (a1, a2) } else { (0.0, 0.0) }
            };

            let (mut a, mut b, mut c, mut d) = (1.0f32, 0.0f32, 0.0f32, 1.0f32);
            if flags & WE_HAVE_A_SCALE != 0 {
                let Some(s) = i16_be(&self.data, pos) else { break; };
                pos += 2;
                a = (s as f32) / 16384.0;
                d = a;
            } else if flags & WE_HAVE_AN_X_AND_Y_SCALE != 0 {
                let Some(sx) = i16_be(&self.data, pos) else { break; };
                let Some(sy) = i16_be(&self.data, pos + 2) else { break; };
                pos += 4;
                a = (sx as f32) / 16384.0;
                d = (sy as f32) / 16384.0;
            } else if flags & WE_HAVE_A_TWO_BY_TWO != 0 {
                let Some(m0) = i16_be(&self.data, pos) else { break; };
                let Some(m1) = i16_be(&self.data, pos + 2) else { break; };
                let Some(m2) = i16_be(&self.data, pos + 4) else { break; };
                let Some(m3) = i16_be(&self.data, pos + 6) else { break; };
                pos += 8;
                a = (m0 as f32) / 16384.0;
                b = (m1 as f32) / 16384.0;
                c = (m2 as f32) / 16384.0;
                d = (m3 as f32) / 16384.0;
            }

            let combined = [
                parent[0] * a + parent[2] * b,
                parent[1] * a + parent[3] * b,
                parent[0] * c + parent[2] * d,
                parent[1] * c + parent[3] * d,
                parent[0] * dx + parent[2] * dy + parent[4],
                parent[1] * dx + parent[3] * dy + parent[5],
            ];
            self.collect_contours(sub_gid, combined, depth, out);
            if flags & MORE_COMPONENTS == 0 {
                break;
            }
        }
    }

    pub fn rasterize(&self, ch: char, px: u32) -> RasterGlyph {
        let gid = self.glyph_index(ch);
        let scale = self.scale_for_px(px);
        let (adv_fu, _) = self.hmetrics(gid);
        let adv_x = ((adv_fu as f32) * scale).round() as i32;

        let mut contours = Vec::new();
        self.collect_contours(gid, [1.0, 0.0, 0.0, 1.0, 0.0, 0.0], 0, &mut contours);
        if contours.is_empty() {
            return RasterGlyph { w: 0, h: 0, left: 0, top: 0, adv_x, alpha: Vec::new() };
        }

        // Convert font-space contours (Y-up) into pixel-space line edges (Y-down).
        let mut edges: Vec<(f32, f32, f32, f32)> = Vec::new();
        for c in &contours {
            flatten_contour(c, scale, &mut edges);
        }
        if edges.is_empty() {
            return RasterGlyph { w: 0, h: 0, left: 0, top: 0, adv_x, alpha: Vec::new() };
        }

        let mut min_x = f32::INFINITY;
        let mut max_x = f32::NEG_INFINITY;
        let mut min_y = f32::INFINITY;
        let mut max_y = f32::NEG_INFINITY;
        for &(x0, y0, x1, y1) in &edges {
            min_x = min_x.min(x0).min(x1);
            max_x = max_x.max(x0).max(x1);
            min_y = min_y.min(y0).min(y1);
            max_y = max_y.max(y0).max(y1);
        }

        let ix0 = min_x.floor() as i32;
        let iy0 = min_y.floor() as i32;
        let ix1 = max_x.ceil() as i32;
        let iy1 = max_y.ceil() as i32;
        let w = (ix1 - ix0).max(0) as usize;
        let h = (iy1 - iy0).max(0) as usize;
        if w == 0 || h == 0 || w > 512 || h > 512 {
            return RasterGlyph { w: 0, h: 0, left: 0, top: 0, adv_x, alpha: Vec::new() };
        }

        let mut area = vec![0.0f32; w * h];
        let mut delta = vec![0.0f32; (w + 1) * h];
        let ox = ix0 as f32;
        let oy = iy0 as f32;

        for &(ex0, ey0, ex1, ey1) in &edges {
            rasterize_edge(ex0 - ox, ey0 - oy, ex1 - ox, ey1 - oy, w, h, &mut area, &mut delta);
        }

        let mut alpha = vec![0u8; w * h];
        for row in 0..h {
            let mut winding = 0.0f32;
            let a_row = row * w;
            let d_row = row * (w + 1);
            for col in 0..w {
                winding += delta[d_row + col];
                let cov = (winding + area[a_row + col]).abs().min(1.0);
                // Slight gamma curve for crisp, legible stems on e-ink and LCD
                let lifted = if cov > 0.0 { cov.powf(0.88) } else { 0.0 };
                alpha[a_row + col] = (lifted * 255.0 + 0.5) as u8;
            }
        }

        // `top` follows FreeType convention: pixels above baseline (positive up).
        RasterGlyph { w, h, left: ix0, top: -iy0, adv_x, alpha }
    }
}

fn select_cmap(data: &[u8], cmap: TableRec) -> Option<(usize, u16)> {
    let num = u16_be(data, cmap.offset + 2)? as usize;
    let mut best: Option<(u8, usize, u16)> = None;
    for i in 0..num {
        let rec = cmap.offset + 4 + i * 8;
        let plat = u16_be(data, rec)?;
        let enc = u16_be(data, rec + 2)?;
        let sub_off = cmap.offset + u32_be(data, rec + 4)? as usize;
        let fmt = u16_be(data, sub_off)?;
        let rank = match (plat, enc, fmt) {
            (3, 10, 12) | (0, 4, 12) => 4,
            (3, 1, 4) | (0, 3, 4) => 3,
            (0, _, 12) => 2,
            (0, _, 4) => 1,
            _ => 0,
        };
        if rank > 0 && best.map_or(true, |(br, _, _)| rank > br) {
            best = Some((rank, sub_off, fmt));
        }
    }
    best.map(|(_, off, fmt)| (off, fmt))
}

fn lookup_cmap4(data: &[u8], off: usize, cp: u32) -> u16 {
    if cp > 0xFFFF {
        return 0;
    }
    let c = cp as u16;
    let seg_count = match u16_be(data, off + 6) {
        Some(v) => (v / 2) as usize,
        None => return 0,
    };
    let end_base = off + 14;
    let start_base = end_base + seg_count * 2 + 2;
    let delta_base = start_base + seg_count * 2;
    let range_base = delta_base + seg_count * 2;

    let mut lo = 0usize;
    let mut hi = seg_count;
    while lo < hi {
        let mid = (lo + hi) / 2;
        let end_code = u16_be(data, end_base + mid * 2).unwrap_or(0xFFFF);
        if end_code < c {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if lo >= seg_count {
        return 0;
    }
    let start_code = u16_be(data, start_base + lo * 2).unwrap_or(0xFFFF);
    if c < start_code {
        return 0;
    }
    let id_delta = i16_be(data, delta_base + lo * 2).unwrap_or(0);
    let ro_pos = range_base + lo * 2;
    let range_off = u16_be(data, ro_pos).unwrap_or(0);
    if range_off == 0 {
        (c as i32 + id_delta as i32) as u16
    } else {
        let idx_pos = ro_pos + range_off as usize + ((c - start_code) as usize) * 2;
        let g = u16_be(data, idx_pos).unwrap_or(0);
        if g == 0 { 0 } else { (g as i32 + id_delta as i32) as u16 }
    }
}

fn lookup_cmap12(data: &[u8], off: usize, cp: u32) -> u16 {
    let n = u32_be(data, off + 12).unwrap_or(0) as usize;
    let base = off + 16;
    let mut lo = 0usize;
    let mut hi = n;
    while lo < hi {
        let mid = (lo + hi) / 2;
        let rec = base + mid * 12;
        let end_c = u32_be(data, rec + 4).unwrap_or(0);
        if end_c < cp {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if lo >= n {
        return 0;
    }
    let rec = base + lo * 12;
    let start_c = u32_be(data, rec).unwrap_or(u32::MAX);
    if cp < start_c {
        return 0;
    }
    let start_g = u32_be(data, rec + 8).unwrap_or(0);
    (start_g + (cp - start_c)) as u16
}

fn parse_kern(data: &[u8], kern: TableRec) -> HashMap<(u16, u16), i16> {
    let mut map = HashMap::new();
    let Some(n_tables) = u16_be(data, kern.offset + 2) else { return map; };
    let mut pos = kern.offset + 4;
    let end = kern.offset + kern.length;
    for _ in 0..n_tables {
        if pos + 6 > end {
            break;
        }
        let len = u16_be(data, pos + 2).unwrap_or(0) as usize;
        let cov = u16_be(data, pos + 4).unwrap_or(0);
        let fmt = cov >> 8;
        let horizontal = (cov & 1) != 0 && (cov & 2) == 0;
        if fmt == 0 && horizontal && pos + 14 <= end {
            let n_pairs = u16_be(data, pos + 6).unwrap_or(0) as usize;
            let mut p = pos + 14;
            for _ in 0..n_pairs {
                if p + 6 > end {
                    break;
                }
                if let (Some(l), Some(r), Some(v)) = (u16_be(data, p), u16_be(data, p + 2), i16_be(data, p + 4)) {
                    if v != 0 {
                        map.insert((l, r), v);
                    }
                }
                p += 6;
            }
        }
        if len < 6 {
            break;
        }
        pos += len;
    }
    map
}

fn flatten_contour(pts: &[(f32, f32, bool)], scale: f32, edges: &mut Vec<(f32, f32, f32, f32)>) {
    let n = pts.len();
    if n < 2 {
        return;
    }
    let px = |p: (f32, f32, bool)| (p.0 * scale, -p.1 * scale);

    // Find starting on-curve point (or implied midpoint if all points are off-curve).
    let mut start_idx = None;
    for (i, p) in pts.iter().enumerate() {
        if p.2 {
            start_idx = Some(i);
            break;
        }
    }

    let (start_pt, first_iter) = match start_idx {
        Some(idx) => (px(pts[idx]), idx),
        None => {
            let p0 = px(pts[n - 1]);
            let p1 = px(pts[0]);
            (((p0.0 + p1.0) * 0.5, (p0.1 + p1.1) * 0.5), 0)
        }
    };

    let mut cur = start_pt;
    let mut i = if start_idx.is_some() { 1 } else { 0 };
    while i < n {
        let idx = (first_iter + i) % n;
        let p = pts[idx];
        let pt = px(p);
        if p.2 {
            push_edge(cur, pt, edges);
            cur = pt;
            i += 1;
        } else {
            let next_idx = (first_iter + i + 1) % n;
            let np = pts[next_idx];
            let npt = px(np);
            if np.2 {
                flatten_quad(cur, pt, npt, 0, edges);
                cur = npt;
                i += 2;
            } else {
                let mid = ((pt.0 + npt.0) * 0.5, (pt.1 + npt.1) * 0.5);
                flatten_quad(cur, pt, mid, 0, edges);
                cur = mid;
                i += 1;
            }
        }
    }
    if (cur.0 - start_pt.0).abs() > 1e-4 || (cur.1 - start_pt.1).abs() > 1e-4 {
        push_edge(cur, start_pt, edges);
    }
}

fn push_edge(a: (f32, f32), b: (f32, f32), edges: &mut Vec<(f32, f32, f32, f32)>) {
    if (b.1 - a.1).abs() > 1e-5 {
        edges.push((a.0, a.1, b.0, b.1));
    }
}

fn flatten_quad(
    p0: (f32, f32),
    p1: (f32, f32),
    p2: (f32, f32),
    depth: u8,
    edges: &mut Vec<(f32, f32, f32, f32)>,
) {
    let mx = 0.5 * (p0.0 + p2.0) - p1.0;
    let my = 0.5 * (p0.1 + p2.1) - p1.1;
    if depth >= 6 || (mx * mx + my * my) <= 0.0625 {
        push_edge(p0, p2, edges);
        return;
    }
    let a = ((p0.0 + p1.0) * 0.5, (p0.1 + p1.1) * 0.5);
    let b = ((p1.0 + p2.0) * 0.5, (p1.1 + p2.1) * 0.5);
    let m = ((a.0 + b.0) * 0.5, (a.1 + b.1) * 0.5);
    flatten_quad(p0, a, m, depth + 1, edges);
    flatten_quad(m, b, p2, depth + 1, edges);
}

fn rasterize_edge(
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    w: usize,
    h: usize,
    area: &mut [f32],
    delta: &mut [f32],
) {
    let (dir, ax, ay, bx, by) = if y1 > y0 {
        (1.0f32, x0, y0, x1, y1)
    } else {
        (-1.0f32, x1, y1, x0, y0)
    };
    let dy_total = by - ay;
    if dy_total < 1e-6 {
        return;
    }
    let dx_dy = (bx - ax) / dy_total;
    let row_start = (ay.floor() as i32).max(0) as usize;
    let row_end = (by.ceil() as i32).min(h as i32) as usize;

    for row in row_start..row_end {
        let ry0 = ay.max(row as f32);
        let ry1 = by.min((row + 1) as f32);
        if ry1 <= ry0 {
            continue;
        }
        let sx0 = ax + (ry0 - ay) * dx_dy;
        let sx1 = ax + (ry1 - ay) * dx_dy;
        let sy_span = ry1 - ry0;
        let a_row = row * w;
        let d_row = row * (w + 1);

        let (lx, rx) = if sx0 <= sx1 { (sx0, sx1) } else { (sx1, sx0) };
        let c0 = (lx.floor() as i32).clamp(0, w as i32) as usize;
        let c1 = (rx.floor() as i32).clamp(0, w as i32) as usize;

        if c0 == c1 || (rx - lx) < 1e-5 {
            let signed_h = dir * sy_span;
            if c0 < w {
                let x_mid = 0.5 * (sx0 + sx1);
                let w_right = ((c0 + 1) as f32 - x_mid).clamp(0.0, 1.0);
                area[a_row + c0] += signed_h * w_right;
                delta[d_row + c0 + 1] += signed_h;
            } else {
                delta[d_row + w] += signed_h;
            }
        } else {
            // Segment crosses multiple pixel columns inside this scanline.
            let inv_dx = sy_span / (rx - lx);
            let mut cur_x = lx;
            for col in c0..=c1.min(w) {
                let next_x = rx.min((col + 1) as f32);
                if next_x <= cur_x {
                    continue;
                }
                let sub_h = dir * (next_x - cur_x) * inv_dx;
                if col < w {
                    let x_mid = 0.5 * (cur_x + next_x);
                    let w_right = ((col + 1) as f32 - x_mid).clamp(0.0, 1.0);
                    area[a_row + col] += sub_h * w_right;
                    delta[d_row + col + 1] += sub_h;
                } else {
                    delta[d_row + w] += sub_h;
                }
                cur_x = next_x;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_invalid_and_otf_headers() {
        assert!(TtfFont::from_bytes(vec![]).is_none());
        assert!(TtfFont::from_bytes(b"OTTO\x00\x01\x00\x00\x00\x00\x00\x00".to_vec()).is_none());
        assert!(TtfFont::from_bytes(vec![0; 32]).is_none());
    }

    #[test]
    fn rasterizes_system_ttf_if_present() {
        let candidates = [
            "/usr/share/fonts/TTF/DejaVuSans.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
            "/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf",
            "/usr/share/fonts/noto/NotoSans-Regular.ttf",
            "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
        ];
        if let Some(path) = candidates.iter().find(|p| Path::new(p).exists()) {
            let font = TtfFont::from_file(path).expect("parse system ttf");
            let m = font.metrics(24);
            assert!(m.ascent > 0 && m.line_h >= m.ascent);
            let g = font.rasterize('A', 24);
            assert!(g.w > 0 && g.h > 0 && g.adv_x > 0);
            assert!(g.alpha.iter().any(|&a| a > 128));
        }
    }
}
