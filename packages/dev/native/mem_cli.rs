//! Bounded Linux process sampling and in-process retention probes.
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};
type Metrics = BTreeMap<&'static str, i64>;

fn identity(pid: u32) -> Result<(u64, i64), String> {
    let bytes = fs::read(format!("/proc/{pid}/stat")).map_err(|e| format!("pid {pid}: {e}"))?;
    let text = String::from_utf8_lossy(&bytes);
    // comm may contain spaces and closing parentheses. Tail starts at field 3.
    let mut fields = text
        .rsplit_once(") ")
        .ok_or("invalid stat")?
        .1
        .split_whitespace();
    let faults = fields
        .nth(9)
        .and_then(|v| v.parse().ok())
        .ok_or("missing majflt")?;
    let start = fields
        .nth(9)
        .and_then(|v| v.parse().ok())
        .ok_or("missing starttime")?;
    Ok((start, faults))
}

fn sample(pid: u32, start: u64, local: bool) -> Result<Metrics, String> {
    let mut m = Metrics::new();
    let bytes = fs::read(format!("/proc/{pid}/status")).map_err(|e| format!("pid {pid}: {e}"))?;
    let status = String::from_utf8_lossy(&bytes);
    for (field, key) in [
        ("VmRSS:", "rss-kib"),
        ("VmHWM:", "hwm-kib"),
        ("VmSwap:", "swap-kib"),
        ("RssAnon:", "anon-kib"),
        ("VmData:", "data-kib"),
    ] {
        let val = status
            .lines()
            .find_map(|s| s.strip_prefix(field))
            .and_then(|s| s.split_whitespace().next()?.parse().ok())
            .ok_or_else(|| format!("pid {pid}: missing {field}"))?;
        m.insert(key, val);
    }
    let (now, faults) = identity(pid)?;
    if now != start {
        return Err(format!("pid {pid} reused"));
    }
    m.insert("major-faults", faults);
    if local {
        m.extend(crate::value::retention_stats());
    }
    // Optional system context. Never attribute host-wide stalls or swap IO to this PID.
    if let Ok(text) = fs::read_to_string("/proc/vmstat") {
        for (field, key) in [
            ("pswpin ", "host-swapin-pages"),
            ("pswpout ", "host-swapout-pages"),
        ] {
            if let Some(n) = text
                .lines()
                .find_map(|l| l.strip_prefix(field)?.trim().parse().ok())
            {
                m.insert(key, n);
            }
        }
    }
    if let Ok(text) = fs::read_to_string("/proc/pressure/memory") {
        for (field, key) in [("some ", "host-psi-some-us"), ("full ", "host-psi-full-us")] {
            if let Some(n) = text
                .lines()
                .find_map(|l| l.strip_prefix(field)?.split_once("total=")?.1.parse().ok())
            {
                m.insert(key, n);
            }
        }
    }
    Ok(m)
}

fn number(key: &str, s: &str, min: u32, max: u32) -> Result<u32, String> {
    s.parse()
        .ok()
        .filter(|v| (min..=max).contains(v))
        .ok_or_else(|| format!("usage: {key} expects {min}..{max}"))
}
fn json(m: &Metrics) -> String {
    format!(
        "{{{}}}",
        m.iter()
            .map(|(k, v)| format!("\"{k}\":{v}"))
            .collect::<Vec<_>>()
            .join(",")
    )
}
pub fn run(args: &[String], core: &Path, paths: &[PathBuf]) -> Result<(), String> {
    let (mut pid, mut probe, mut samples, mut interval, mut warmup, mut iterations) =
        (None, None, 1, None, None, None);
    let mut limits = BTreeMap::new();
    let mut input = args.iter();
    let mut machine = false;
    let mut collect = false;
    while let Some(k) = input.next() {
        if k == "--collect" {
            collect = true;
            continue;
        }
        if k == "--json" {
            machine = true;
            continue;
        }
        let a = input
            .next()
            .ok_or_else(|| format!("usage: missing value for {k}"))?;
        match k.as_str() {
            "--pid" => pid = Some(number(k, a, 1, u32::MAX)?),
            "--probe" => probe = Some(Path::new(a)),
            "--samples" => samples = number(k, a, 1, 1000000)?,
            "--interval-ms" => interval = Some(number(k, a, 1, 60000)?),
            "--warmup" => warmup = Some(number(k, a, 0, 1000000)?),
            "--iterations" => iterations = Some(number(k, a, 1, 1000000)?),
            "--max-growth" => {
                let (name, n) = a
                    .split_once('=')
                    .ok_or("usage: --max-growth metric=limit")?;
                if limits
                    .insert(name, number(k, n, 0, u32::MAX)? as i64)
                    .is_some()
                {
                    return Err("usage: duplicate limit".into());
                }
            }
            _ => return Err(format!("usage: unknown mem option {k}")),
        }
    }
    if pid.is_some() == probe.is_some()
        || (pid.is_some() && (collect || warmup.is_some() || iterations.is_some()))
        || (probe.is_some() && interval.is_some())
    {
        return Err("usage: mem (--pid PID [--interval-ms N] | --probe FILE [--collect] [--warmup N] [--iterations N]) [--samples N] [--max-growth KEY=N] [--json]".into());
    }
    let local = probe.is_some();
    let pid = pid.unwrap_or_else(std::process::id);
    let start = identity(pid)?.0;
    let available = sample(pid, start, local)?;
    for k in limits.keys() {
        if !available.contains_key(k) {
            return Err(format!("usage: unavailable metric {k}"));
        }
    }
    let mut runner = if let Some(path) = probe {
        let mut rt = crate::macro_eval::EvalRuntime::new(machine);
        if let Some(root) = core.parent().and_then(Path::parent) {
            rt.add_builtin_paths(root, true);
            rt.add_load_path(root.join("bootstrap"));
        }
        rt.boot_standard_env(core)?;
        if let Some(p) = path.parent() {
            rt.add_load_path(p.into());
        }
        for p in paths.iter().rev() {
            rt.add_load_path(p.clone());
        }
        let step = rt.eval_source(&crate::literate::load_source_bytes(path)?)?;
        for _ in 0..warmup.unwrap_or(1) {
            rt.apply_value(&step, &[])?;
        }
        Some((rt, step))
    } else {
        None
    };
    if collect {
        crate::value::collect_atom_cycles();
    }
    let base = sample(pid, start, local)?;
    if base.keys().ne(available.keys()) {
        return Err("memory counters changed during warmup".into());
    }
    let mut peak = base.clone();
    let mut end = base.clone();
    let clock = Instant::now();
    for _ in 0..samples {
        if let Some((rt, step)) = &mut runner {
            for _ in 0..iterations.unwrap_or(1) {
                rt.apply_value(step, &[])?;
            }
        } else {
            std::thread::sleep(Duration::from_millis(interval.unwrap_or(100) as u64));
        }
        if collect {
            crate::value::collect_atom_cycles();
        }
        end = sample(pid, start, local)?;
        if end.keys().ne(base.keys()) {
            return Err("memory counters changed during sampling".into());
        }
        for (k, v) in &end {
            let p = peak.get_mut(k).unwrap();
            *p = (*p).max(*v);
        }
    }
    let elapsed = clock.elapsed().as_micros();
    let mut failed = Metrics::new();
    let mut growth = Metrics::new();
    for (&k, v) in &peak {
        let delta = v - base[k];
        growth.insert(k, delta);
        if let Some(&limit) = limits.get(k) {
            if delta > limit {
                failed.insert(k, limit);
            }
        }
    }
    if machine {
        println!(
            r#"{{"schema":"ec.mem.v1","pid":{pid},"start_ticks":{start},"samples":{samples},"collect":{collect},"elapsed_us":{elapsed},"baseline":{},"end":{},"peak":{},"growth":{},"exceeded":{}}}"#,
            json(&base),
            json(&end),
            json(&peak),
            json(&growth),
            json(&failed)
        );
    } else {
        println!("pid {pid} | {samples} windows | {elapsed} us");
        println!(
            "{:20} {:>12} {:>12} {:>12} {:>12}",
            "metric", "baseline", "end", "peak", "growth"
        );
        for k in base.keys() {
            println!(
                "{k:20} {:12} {:12} {:12} {:12} {}",
                base[k],
                end[k],
                peak[k],
                growth[k],
                if failed.contains_key(k) { "OVER" } else { "" }
            );
        }
    }
    if failed.is_empty() {
        Ok(())
    } else {
        Err(format!("memory growth exceeded limits {failed:?}"))
    }
}
