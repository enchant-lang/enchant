//! `onnx_runtime` — first-party ONNX Runtime NIF for Beam Lisp (`onnx.bl`).
//!
//! # Architecture
//!
//! Two complementary surfaces share one lightweight `ort` (`load-dynamic`) runtime:
//!
//! 1. **Cross-encoder reranking** (`OnnxSession`: `nif_session_open`, `nif_session_close`,
//!    `nif_session_info`, `nif_session_score_pairs`) — owns both the ORT `Session` and
//!    HuggingFace `Tokenizer` on Rust's heap, scoring `(query, passage)` batches in one
//!    `DirtyCpu` NIF call and returning packed little-endian `f32` logits.
//!
//! 2. **Generic tensor graph inference** (`OnnxGraph`: `nif_graph_open`, `nif_graph_close`,
//!    `nif_graph_info`, `nif_graph_run`) — loads any `.onnx` graph without requiring a
//!    text tokenizer (for local CPU vision/OCR models such as Datalab Indra OCR 1.2.0,
//!    layout detectors, or rotation classifiers). Inputs and outputs cross as named
//!    typed tensor descriptors (`f32`, `i64`, `i32`, `u8`) + packed little-endian binaries.
//!
//! # Dynamic Runtime Loading
//!
//! Built with `ort` `load-dynamic` so the crate compiles fast with zero C++ toolchain
//! dependencies and loads `libonnxruntime.so` at runtime via `ORT_DYLIB_PATH` or standard
//! Nix/FHS library paths.

use ort::environment::Environment;
use ort::session::{builder::GraphOptimizationLevel, Session, SessionInputValue};
use ort::value::Tensor;
use rustler::{Binary, Env, Error, NifResult, OwnedBinary, ResourceArc};
use serde::{Deserialize, Serialize};
use std::io::Write;
use std::sync::{Mutex, OnceLock};
use tokenizers::{PaddingParams, PaddingStrategy, Tokenizer, TruncationParams, TruncationStrategy};

fn err(msg: impl std::fmt::Display) -> Error {
    Error::Term(Box::new(format!("{msg}")))
}

static ORT_ENV: OnceLock<Result<Environment, String>> = OnceLock::new();

fn ort_env() -> NifResult<&'static Environment> {
    let res = ORT_ENV.get_or_init(|| {
        let builder = match std::env::var("ORT_DYLIB_PATH") {
            Ok(p) if !p.trim().is_empty() => ort::init_from(p.trim())
                .map_err(|e| format!("failed to load ORT_DYLIB_PATH: {e}"))?,
            _ => ort::init(),
        };
        builder
            .with_name("enchant-onnx")
            .build()
            .map_err(|e| format!("failed to initialize ORT environment: {e}"))
    });
    res.as_ref().map_err(|m| err(m))
}

#[derive(Debug, Deserialize, Default)]
struct OpenOpts {
    #[serde(default = "default_threads")]
    threads: usize,
    #[serde(default = "default_max_tokens")]
    max_tokens: usize,
}

fn default_threads() -> usize {
    2
}
fn default_max_tokens() -> usize {
    512
}

// ── Cross-encoder session (tokenizer + ORT session) ─────────────────────────

pub struct OnnxSession {
    session: Mutex<Option<Session>>,
    tokenizer: Mutex<Tokenizer>,
    has_token_type_ids: bool,
    model_path: String,
    default_max_tokens: usize,
}

#[rustler::resource_impl]
impl rustler::Resource for OnnxSession {}

impl std::panic::RefUnwindSafe for OnnxSession {}

/// `nif_session_open(model_path, tokenizer_path, opts_json)` -> `ResourceArc<OnnxSession>`
#[rustler::nif(schedule = "DirtyIo")]
pub fn nif_session_open(
    model_path: String,
    tokenizer_path: String,
    opts_json: String,
) -> NifResult<ResourceArc<OnnxSession>> {
    let opts: OpenOpts = serde_json::from_str(&opts_json).unwrap_or_default();
    if !std::path::Path::new(&model_path).is_file() {
        return Err(err(format!("ONNX model file not found: {model_path}")));
    }
    if !std::path::Path::new(&tokenizer_path).is_file() {
        return Err(err(format!("tokenizer.json not found: {tokenizer_path}")));
    }

    let mut tokenizer = Tokenizer::from_file(&tokenizer_path)
        .map_err(|e| err(format!("failed to load tokenizer {tokenizer_path}: {e}")))?;
    let _ = tokenizer.with_truncation(Some(TruncationParams {
        max_length: opts.max_tokens.max(32),
        strategy: TruncationStrategy::LongestFirst,
        ..Default::default()
    }));
    tokenizer.with_padding(Some(PaddingParams {
        strategy: PaddingStrategy::BatchLongest,
        ..Default::default()
    }));

    let env = ort_env()?;
    let session = Session::builder(env)
        .map_err(|e| err(format!("ORT session builder failed: {e}")))?
        .with_optimization_level(GraphOptimizationLevel::Level3)
        .map_err(|e| err(format!("ORT opt level failed: {e}")))?
        .with_intra_threads(opts.threads.clamp(1, 8))
        .map_err(|e| err(format!("ORT thread config failed: {e}")))?
        .commit_from_file(&model_path)
        .map_err(|e| err(format!("failed to load ONNX model {model_path}: {e}")))?;

    let has_token_type_ids = session
        .inputs()
        .iter()
        .any(|inp| inp.name() == "token_type_ids");

    Ok(ResourceArc::new(OnnxSession {
        session: Mutex::new(Some(session)),
        tokenizer: Mutex::new(tokenizer),
        has_token_type_ids,
        model_path,
        default_max_tokens: opts.max_tokens.max(32),
    }))
}

/// `nif_session_close(handle)` -> `:ok`
#[rustler::nif]
pub fn nif_session_close(handle: ResourceArc<OnnxSession>) -> NifResult<rustler::Atom> {
    let mut guard = handle
        .session
        .lock()
        .map_err(|_| err("ONNX session mutex poisoned"))?;
    *guard = None;
    Ok(rustler::types::atom::ok())
}

/// `nif_session_info(handle)` -> JSON string
#[rustler::nif]
pub fn nif_session_info(handle: ResourceArc<OnnxSession>) -> NifResult<String> {
    let guard = handle
        .session
        .lock()
        .map_err(|_| err("ONNX session mutex poisoned"))?;
    let open = guard.is_some();
    Ok(serde_json::json!({
        "open": open,
        "model_path": handle.model_path,
        "has_token_type_ids": handle.has_token_type_ids,
        "default_max_tokens": handle.default_max_tokens,
    })
    .to_string())
}

/// `nif_session_score_pairs(handle, query, texts, max_tokens)` -> packed little-endian f32 binary
#[rustler::nif(schedule = "DirtyCpu")]
pub fn nif_session_score_pairs<'a>(
    env: Env<'a>,
    handle: ResourceArc<OnnxSession>,
    query: String,
    texts: Vec<String>,
    max_tokens: usize,
) -> NifResult<Binary<'a>> {
    if texts.is_empty() {
        let out = OwnedBinary::new(0).ok_or_else(|| err("out of memory"))?;
        return Ok(out.release(env));
    }

    let pairs: Vec<(String, String)> = texts.into_iter().map(|t| (query.clone(), t)).collect();
    let batch_len = pairs.len();

    let encodings = {
        let mut tok = handle
            .tokenizer
            .lock()
            .map_err(|_| err("tokenizer mutex poisoned"))?;
        let limit = if max_tokens > 0 {
            max_tokens
        } else {
            handle.default_max_tokens
        };
        let _ = tok.with_truncation(Some(TruncationParams {
            max_length: limit.max(32),
            strategy: TruncationStrategy::LongestFirst,
            ..Default::default()
        }));
        tok.encode_batch(pairs, true)
            .map_err(|e| err(format!("tokenization failed: {e}")))?
    };

    let seq_len = encodings.iter().map(|e| e.len()).max().unwrap_or(1);
    let total = batch_len * seq_len;
    let mut input_ids = vec![0i64; total];
    let mut attention_mask = vec![0i64; total];
    let mut token_type_ids = vec![0i64; total];

    for (row, enc) in encodings.iter().enumerate() {
        let base = row * seq_len;
        for (col, &id) in enc.get_ids().iter().enumerate() {
            input_ids[base + col] = id as i64;
        }
        for (col, &m) in enc.get_attention_mask().iter().enumerate() {
            attention_mask[base + col] = m as i64;
        }
        for (col, &tt) in enc.get_type_ids().iter().enumerate() {
            token_type_ids[base + col] = tt as i64;
        }
    }

    let mut guard = handle
        .session
        .lock()
        .map_err(|_| err("ONNX session mutex poisoned"))?;
    let session = guard
        .as_mut()
        .ok_or_else(|| err("ONNX session has been closed"))?;

    let shape = [batch_len, seq_len];
    let t_ids =
        Tensor::from_array((shape, input_ids)).map_err(|e| err(format!("input_ids tensor: {e}")))?;
    let t_mask = Tensor::from_array((shape, attention_mask))
        .map_err(|e| err(format!("attention_mask tensor: {e}")))?;

    let outputs = if handle.has_token_type_ids {
        let t_types = Tensor::from_array((shape, token_type_ids))
            .map_err(|e| err(format!("token_type_ids tensor: {e}")))?;
        session
            .run(ort::inputs![
                "input_ids" => t_ids,
                "attention_mask" => t_mask,
                "token_type_ids" => t_types
            ])
            .map_err(|e| err(format!("ORT inference failed: {e}")))?
    } else {
        session
            .run(ort::inputs![
                "input_ids" => t_ids,
                "attention_mask" => t_mask
            ])
            .map_err(|e| err(format!("ORT inference failed: {e}")))?
    };

    let (out_shape, data) = outputs[0]
        .try_extract_tensor::<f32>()
        .map_err(|e| err(format!("failed to extract f32 logits: {e}")))?;

    let cols = if out_shape.len() >= 2 {
        out_shape[1] as usize
    } else {
        1
    };

    let mut out = OwnedBinary::new(batch_len * 4).ok_or_else(|| err("out of memory"))?;
    {
        let mut slice = out.as_mut_slice();
        for row in 0..batch_len {
            let logit = if cols == 1 {
                data[row]
            } else if cols == 2 {
                data[row * 2 + 1] - data[row * 2]
            } else {
                data[row * cols + (cols - 1)]
            };
            slice
                .write_all(&logit.to_le_bytes())
                .map_err(|e| err(format!("pack f32 failed: {e}")))?;
        }
    }
    Ok(out.release(env))
}

// ── Generic tensor graph session (OCR / vision / layout / embeddings) ───────

pub struct OnnxGraph {
    session: Mutex<Option<Session>>,
    model_path: String,
    input_names: Vec<String>,
    output_names: Vec<String>,
}

#[rustler::resource_impl]
impl rustler::Resource for OnnxGraph {}

impl std::panic::RefUnwindSafe for OnnxGraph {}

#[derive(Debug, Deserialize)]
struct TensorInputSpec {
    name: String,
    dtype: String,
    shape: Vec<usize>,
}

#[derive(Debug, Serialize)]
struct TensorOutputMeta {
    name: String,
    dtype: String,
    shape: Vec<i64>,
}

/// `nif_graph_open(model_path, opts_json)` -> `ResourceArc<OnnxGraph>`
#[rustler::nif(schedule = "DirtyIo")]
pub fn nif_graph_open(
    model_path: String,
    opts_json: String,
) -> NifResult<ResourceArc<OnnxGraph>> {
    let opts: OpenOpts = serde_json::from_str(&opts_json).unwrap_or_default();
    if !std::path::Path::new(&model_path).is_file() {
        return Err(err(format!("ONNX model file not found: {model_path}")));
    }
    let env = ort_env()?;
    let session = Session::builder(env)
        .map_err(|e| err(format!("ORT session builder failed: {e}")))?
        .with_optimization_level(GraphOptimizationLevel::Level3)
        .map_err(|e| err(format!("ORT opt level failed: {e}")))?
        .with_intra_threads(opts.threads.clamp(1, 8))
        .map_err(|e| err(format!("ORT thread config failed: {e}")))?
        .commit_from_file(&model_path)
        .map_err(|e| err(format!("failed to load ONNX graph {model_path}: {e}")))?;

    let input_names = session
        .inputs()
        .iter()
        .map(|i| i.name().to_string())
        .collect();
    let output_names = session
        .outputs()
        .iter()
        .map(|o| o.name().to_string())
        .collect();

    Ok(ResourceArc::new(OnnxGraph {
        session: Mutex::new(Some(session)),
        model_path,
        input_names,
        output_names,
    }))
}

/// `nif_graph_close(handle)` -> `:ok`
#[rustler::nif]
pub fn nif_graph_close(handle: ResourceArc<OnnxGraph>) -> NifResult<rustler::Atom> {
    let mut guard = handle
        .session
        .lock()
        .map_err(|_| err("ONNX graph mutex poisoned"))?;
    *guard = None;
    Ok(rustler::types::atom::ok())
}

/// `nif_graph_info(handle)` -> JSON string
#[rustler::nif]
pub fn nif_graph_info(handle: ResourceArc<OnnxGraph>) -> NifResult<String> {
    let guard = handle
        .session
        .lock()
        .map_err(|_| err("ONNX graph mutex poisoned"))?;
    Ok(serde_json::json!({
        "open": guard.is_some(),
        "model_path": handle.model_path,
        "inputs": handle.input_names,
        "outputs": handle.output_names,
    })
    .to_string())
}

fn shape_elems(shape: &[usize]) -> NifResult<usize> {
    shape.iter().try_fold(1usize, |acc, &d| {
        acc.checked_mul(d)
            .ok_or_else(|| err("tensor shape overflow"))
    })
}

fn decode_tensor_input(
    spec: &TensorInputSpec,
    bytes: &[u8],
) -> NifResult<SessionInputValue<'static>> {
    let n = shape_elems(&spec.shape)?;
    let shape = spec.shape.clone();
    match spec.dtype.as_str() {
        "f32" => {
            if bytes.len() != n * 4 {
                return Err(err(format!(
                    "input {}: expected {} f32 bytes, got {}",
                    spec.name,
                    n * 4,
                    bytes.len()
                )));
            }
            let vals: Vec<f32> = bytes
                .chunks_exact(4)
                .map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]]))
                .collect();
            let t = Tensor::from_array((shape, vals))
                .map_err(|e| err(format!("input {} tensor: {e}", spec.name)))?;
            Ok(SessionInputValue::from(t))
        }
        "i64" => {
            if bytes.len() != n * 8 {
                return Err(err(format!(
                    "input {}: expected {} i64 bytes, got {}",
                    spec.name,
                    n * 8,
                    bytes.len()
                )));
            }
            let vals: Vec<i64> = bytes
                .chunks_exact(8)
                .map(|c| i64::from_le_bytes([c[0], c[1], c[2], c[3], c[4], c[5], c[6], c[7]]))
                .collect();
            let t = Tensor::from_array((shape, vals))
                .map_err(|e| err(format!("input {} tensor: {e}", spec.name)))?;
            Ok(SessionInputValue::from(t))
        }
        "i32" => {
            if bytes.len() != n * 4 {
                return Err(err(format!(
                    "input {}: expected {} i32 bytes, got {}",
                    spec.name,
                    n * 4,
                    bytes.len()
                )));
            }
            let vals: Vec<i32> = bytes
                .chunks_exact(4)
                .map(|c| i32::from_le_bytes([c[0], c[1], c[2], c[3]]))
                .collect();
            let t = Tensor::from_array((shape, vals))
                .map_err(|e| err(format!("input {} tensor: {e}", spec.name)))?;
            Ok(SessionInputValue::from(t))
        }
        "u8" => {
            if bytes.len() != n {
                return Err(err(format!(
                    "input {}: expected {} u8 bytes, got {}",
                    spec.name,
                    n,
                    bytes.len()
                )));
            }
            let t = Tensor::from_array((shape, bytes.to_vec()))
                .map_err(|e| err(format!("input {} tensor: {e}", spec.name)))?;
            Ok(SessionInputValue::from(t))
        }
        other => Err(err(format!(
            "unsupported input dtype '{other}' (expected f32|i64|i32|u8)"
        ))),
    }
}

fn pack_output_value<'a>(
    env: Env<'a>,
    name: &str,
    val: &ort::value::DynValue,
) -> NifResult<(TensorOutputMeta, Binary<'a>)> {
    if let Ok((shape, data)) = val.try_extract_tensor::<f32>() {
        let mut out = OwnedBinary::new(data.len() * 4).ok_or_else(|| err("out of memory"))?;
        {
            let mut slice = out.as_mut_slice();
            for &x in data {
                slice
                    .write_all(&x.to_le_bytes())
                    .map_err(|e| err(format!("pack f32: {e}")))?;
            }
        }
        let meta = TensorOutputMeta {
            name: name.to_string(),
            dtype: "f32".to_string(),
            shape: shape.iter().copied().collect(),
        };
        return Ok((meta, out.release(env)));
    }
    if let Ok((shape, data)) = val.try_extract_tensor::<i64>() {
        let mut out = OwnedBinary::new(data.len() * 8).ok_or_else(|| err("out of memory"))?;
        {
            let mut slice = out.as_mut_slice();
            for &x in data {
                slice
                    .write_all(&x.to_le_bytes())
                    .map_err(|e| err(format!("pack i64: {e}")))?;
            }
        }
        let meta = TensorOutputMeta {
            name: name.to_string(),
            dtype: "i64".to_string(),
            shape: shape.iter().copied().collect(),
        };
        return Ok((meta, out.release(env)));
    }
    if let Ok((shape, data)) = val.try_extract_tensor::<i32>() {
        let mut out = OwnedBinary::new(data.len() * 4).ok_or_else(|| err("out of memory"))?;
        {
            let mut slice = out.as_mut_slice();
            for &x in data {
                slice
                    .write_all(&x.to_le_bytes())
                    .map_err(|e| err(format!("pack i32: {e}")))?;
            }
        }
        let meta = TensorOutputMeta {
            name: name.to_string(),
            dtype: "i32".to_string(),
            shape: shape.iter().copied().collect(),
        };
        return Ok((meta, out.release(env)));
    }
    if let Ok((shape, data)) = val.try_extract_tensor::<u8>() {
        let mut out = OwnedBinary::new(data.len()).ok_or_else(|| err("out of memory"))?;
        out.as_mut_slice().copy_from_slice(data);
        let meta = TensorOutputMeta {
            name: name.to_string(),
            dtype: "u8".to_string(),
            shape: shape.iter().copied().collect(),
        };
        return Ok((meta, out.release(env)));
    }
    Err(err(format!(
        "output '{name}' has unsupported tensor dtype (expected f32|i64|i32|u8)"
    )))
}

/// `nif_graph_run(handle, input_specs_json, input_bins)` -> `{output_meta_json, output_bins}`
#[rustler::nif(schedule = "DirtyCpu")]
pub fn nif_graph_run<'a>(
    env: Env<'a>,
    handle: ResourceArc<OnnxGraph>,
    input_specs_json: String,
    input_bins: Vec<Binary<'a>>,
) -> NifResult<(String, Vec<Binary<'a>>)> {
    let specs: Vec<TensorInputSpec> = serde_json::from_str(&input_specs_json)
        .map_err(|e| err(format!("invalid input_specs_json: {e}")))?;
    if specs.len() != input_bins.len() {
        return Err(err(format!(
            "input spec count ({}) != binary count ({})",
            specs.len(),
            input_bins.len()
        )));
    }

    let mut pairs: Vec<(String, SessionInputValue<'static>)> = Vec::with_capacity(specs.len());
    for (spec, bin) in specs.iter().zip(input_bins.iter()) {
        let val = decode_tensor_input(spec, bin.as_slice())?;
        pairs.push((spec.name.clone(), val));
    }

    let mut guard = handle
        .session
        .lock()
        .map_err(|_| err("ONNX graph mutex poisoned"))?;
    let session = guard
        .as_mut()
        .ok_or_else(|| err("ONNX graph has been closed"))?;

    let outputs = session
        .run(pairs)
        .map_err(|e| err(format!("ORT graph inference failed: {e}")))?;

    let mut metas = Vec::with_capacity(handle.output_names.len());
    let mut bins = Vec::with_capacity(handle.output_names.len());
    for name in &handle.output_names {
        let val = &outputs[name.as_str()];
        let (meta, bin) = pack_output_value(env, name, val)?;
        metas.push(meta);
        bins.push(bin);
    }
    let meta_json =
        serde_json::to_string(&metas).map_err(|e| err(format!("serialize meta: {e}")))?;
    Ok((meta_json, bins))
}

/// The marker `vm.native/available?` calls to tell a loaded NIF from its unloaded stub.
#[rustler::nif]
pub fn __nif_loaded__() -> bool {
    true
}

rustler::init!("Elixir.BeamLisp.Native.Onnx");
