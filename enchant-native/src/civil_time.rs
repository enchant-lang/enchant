use crate::value::{intern_atom, register_shape, ShapeId, Value};
use std::sync::OnceLock;

// ============================================================================
// 5. Civil Calendar Time (`ec.core.time/*`) — Howard Hinnant Algorithm (0 crates)
// ============================================================================

fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    (y, m as u32, d as u32)
}

fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let m = m as u64;
    let d = d as u64;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + (doe as i64) - 719468
}

struct DateTimeShapeCache {
    shape_id: ShapeId,
    kw_datetime: Value,
    kw_year: Value,
    kw_month: Value,
    kw_day: Value,
    kw_hour: Value,
    kw_minute: Value,
    kw_second: Value,
    kw_microsecond: Value,
    kw_unix_s: Value,
}

fn datetime_shape_cache() -> &'static DateTimeShapeCache {
    static CACHE: OnceLock<DateTimeShapeCache> = OnceLock::new();
    CACHE.get_or_init(|| {
        let keys = [
            intern_atom("__type"),
            intern_atom("year"),
            intern_atom("month"),
            intern_atom("day"),
            intern_atom("hour"),
            intern_atom("minute"),
            intern_atom("second"),
            intern_atom("microsecond"),
            intern_atom("unix_s"),
        ];
        DateTimeShapeCache {
            shape_id: register_shape(&keys),
            kw_datetime: Value::keyword("datetime"),
            kw_year: Value::keyword("year"),
            kw_month: Value::keyword("month"),
            kw_day: Value::keyword("day"),
            kw_hour: Value::keyword("hour"),
            kw_minute: Value::keyword("minute"),
            kw_second: Value::keyword("second"),
            kw_microsecond: Value::keyword("microsecond"),
            kw_unix_s: Value::keyword("unix_s"),
        }
    })
}

pub fn datetime_map_from_unix(val: i64, unit: &str) -> Value {
    let (secs, micros) = match unit {
        "second" | "seconds" => (val, 0i64),
        "millisecond" | "milliseconds" => (val.div_euclid(1000), val.rem_euclid(1000) * 1000),
        "microsecond" | "microseconds" => (val.div_euclid(1_000_000), val.rem_euclid(1_000_000)),
        "nanosecond" | "nanoseconds" => {
            (val.div_euclid(1_000_000_000), (val.rem_euclid(1_000_000_000)) / 1000)
        }
        _ => (val, 0),
    };
    let days = secs.div_euclid(86400);
    let rem = secs.rem_euclid(86400);
    let (year, month, day) = civil_from_days(days);
    let hour = rem / 3600;
    let minute = (rem % 3600) / 60;
    let second = rem % 60;
    let c = datetime_shape_cache();
    Value::shape_map(
        c.shape_id,
        vec![
            c.kw_datetime.clone(),
            Value::int(year),
            Value::int(month as i64),
            Value::int(day as i64),
            Value::int(hour),
            Value::int(minute),
            Value::int(second),
            Value::int(micros),
            Value::int(secs),
        ],
    )
}

pub fn datetime_to_unix(dt: &Value, unit: &str) -> i64 {
    let c = datetime_shape_cache();
    let secs = if let Some(s) = dt.map_get(&c.kw_unix_s).as_int() {
        s
    } else {
        let y = dt.map_get(&c.kw_year).as_int().unwrap_or(1970);
        let mo = dt.map_get(&c.kw_month).as_int().unwrap_or(1) as u32;
        let d = dt.map_get(&c.kw_day).as_int().unwrap_or(1) as u32;
        let h = dt.map_get(&c.kw_hour).as_int().unwrap_or(0);
        let mi = dt.map_get(&c.kw_minute).as_int().unwrap_or(0);
        let s = dt.map_get(&c.kw_second).as_int().unwrap_or(0);
        days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + s
    };
    let micros = dt.map_get(&c.kw_microsecond).as_int().unwrap_or(0);
    match unit {
        "millisecond" | "milliseconds" => secs * 1000 + micros / 1000,
        "microsecond" | "microseconds" => secs * 1_000_000 + micros,
        "nanosecond" | "nanoseconds" => secs * 1_000_000_000 + micros * 1000,
        _ => secs,
    }
}

pub fn parse_iso8601(s: &str) -> Result<(Value, i64), String> {
    let s = s.trim();
    if s.len() < 10 {
        return Err("invalid iso8601".into());
    }
    let y: i64 = s[0..4].parse().map_err(|_| "invalid year".to_string())?;
    let mo: u32 = s[5..7].parse().map_err(|_| "invalid month".to_string())?;
    let d: u32 = s[8..10].parse().map_err(|_| "invalid day".to_string())?;
    let (mut h, mut mi, mut sec, mut micros) = (0i64, 0i64, 0i64, 0i64);
    let mut offset_s = 0i64;
    if s.len() >= 19 && (s.as_bytes()[10] == b'T' || s.as_bytes()[10] == b' ') {
        h = s[11..13].parse().map_err(|_| "invalid hour".to_string())?;
        mi = s[14..16].parse().map_err(|_| "invalid min".to_string())?;
        sec = s[17..19].parse().map_err(|_| "invalid sec".to_string())?;
        let mut rest = &s[19..];
        if let Some(r) = rest.strip_prefix('.') {
            let digits: String = r.chars().take_while(|c| c.is_ascii_digit()).collect();
            let padded = format!("{:0<6}", &digits[..digits.len().min(6)]);
            micros = padded.parse().unwrap_or(0);
            rest = &r[digits.len()..];
        }
        if rest.starts_with('+') || rest.starts_with('-') {
            let sign = if rest.starts_with('-') { -1 } else { 1 };
            let t = &rest[1..];
            let oh: i64 = t.get(0..2).and_then(|x| x.parse().ok()).unwrap_or(0);
            let om: i64 = t
                .trim_start_matches(|c: char| c.is_ascii_digit())
                .trim_start_matches(':')
                .get(0..2)
                .and_then(|x| x.parse().ok())
                .unwrap_or(0);
            offset_s = sign * (oh * 3600 + om * 60);
        }
    }
    let unix_s = days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + sec - offset_s;
    let dt = datetime_map_from_unix(unix_s * 1_000_000 + micros, "microsecond");
    Ok((dt, offset_s))
}

pub fn strftime(dt: &Value, fmt: &str) -> String {
    use std::fmt::Write as _;
    let c = datetime_shape_cache();
    let y = dt.map_get(&c.kw_year).as_int().unwrap_or(1970);
    let mo = dt.map_get(&c.kw_month).as_int().unwrap_or(1);
    let d = dt.map_get(&c.kw_day).as_int().unwrap_or(1);
    let h = dt.map_get(&c.kw_hour).as_int().unwrap_or(0);
    let mi = dt.map_get(&c.kw_minute).as_int().unwrap_or(0);
    let s = dt.map_get(&c.kw_second).as_int().unwrap_or(0);
    const MON_SHORT: [&str; 12] = ["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"];
    const MON_LONG: [&str; 12] = ["January","February","March","April","May","June","July","August","September","October","November","December"];
    let mut out = String::with_capacity(fmt.len() + 16);
    let mut chars = fmt.chars();
    while let Some(ch) = chars.next() {
        if ch == '%' {
            match chars.next() {
                Some('Y') => { let _ = write!(out, "{:04}", y); }
                Some('y') => { let _ = write!(out, "{:02}", y.rem_euclid(100)); }
                Some('m') => { let _ = write!(out, "{:02}", mo); }
                Some('d') => { let _ = write!(out, "{:02}", d); }
                Some('e') => { let _ = write!(out, "{:2}", d); }
                Some('H') => { let _ = write!(out, "{:02}", h); }
                Some('M') => { let _ = write!(out, "{:02}", mi); }
                Some('S') => { let _ = write!(out, "{:02}", s); }
                Some('F') => { let _ = write!(out, "{:04}-{:02}-{:02}", y, mo, d); }
                Some('T') => { let _ = write!(out, "{:02}:{:02}:{:02}", h, mi, s); }
                Some('b') => out.push_str(MON_SHORT.get((mo - 1).clamp(0, 11) as usize).unwrap_or(&"Jan")),
                Some('B') => out.push_str(MON_LONG.get((mo - 1).clamp(0, 11) as usize).unwrap_or(&"January")),
                Some('Z') => out.push_str("UTC"),
                Some('%') => out.push('%'),
                Some(o) => { out.push('%'); out.push(o); }
                None => out.push('%'),
            }
        } else {
            out.push(ch);
        }
    }
    out
}
