//! Single-request CPU worker for ec.compute.onnx. Model files stay local.
use base64::{engine::general_purpose::STANDARD, Engine};
use ort::session::{builder::GraphOptimizationLevel, Session, SessionInputValue};
use ort::value::Tensor;
use serde::Deserialize;
use serde_json::{json, Value};
use tokenizers::{PaddingParams, PaddingStrategy, Tokenizer, TruncationParams, TruncationStrategy};

type Result<T> = std::result::Result<T, String>;
fn err(msg: impl std::fmt::Display) -> String {
    msg.to_string()
}

#[derive(Deserialize)]
struct Request {
    op: String,
    model_path: String,
    #[serde(default)]
    tokenizer_path: String,
    #[serde(default)]
    query: String,
    #[serde(default)]
    texts: Vec<String>,
    #[serde(default)]
    inputs: Vec<TensorInputSpec>,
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

fn open(opts: &Request) -> Result<Session> {
    let model_path = &opts.model_path;
    if !std::path::Path::new(model_path).is_file() {
        return Err("ONNX model file not found".into());
    }
    let builder = match std::env::var("ORT_DYLIB_PATH") {
        Ok(path) if !path.is_empty() => ort::init_from(path).map_err(err)?,
        _ => ort::init(),
    };
    let env = builder.with_name("enchant-onnx").build().map_err(err)?;
    let session = Session::builder(&env)
        .map_err(|e| err(format!("ORT session builder failed: {e}")))?
        .with_optimization_level(GraphOptimizationLevel::Level3)
        .map_err(|e| err(format!("ORT opt level failed: {e}")))?
        .with_intra_threads(opts.threads.clamp(1, 8))
        .map_err(|e| err(format!("ORT thread config failed: {e}")))?
        .commit_from_file(&model_path)
        .map_err(|e| err(format!("failed to load ONNX model {model_path}: {e}")))?;

    Ok(session)
}

fn score_pairs(opts: Request, mut session: Session) -> Result<Value> {
    let tokenizer_path = opts.tokenizer_path;
    let query = opts.query;
    let texts = opts.texts;
    if texts.is_empty() {
        return Ok(json!({"scores":[]}));
    }
    let mut tokenizer = Tokenizer::from_file(&tokenizer_path)
        .map_err(|e| err(format!("failed to load tokenizer {tokenizer_path}: {e}")))?;
    tokenizer
        .with_truncation(Some(TruncationParams {
            max_length: opts.max_tokens.max(32),
            strategy: TruncationStrategy::LongestFirst,
            ..Default::default()
        }))
        .map_err(err)?;
    tokenizer.with_padding(Some(PaddingParams {
        strategy: PaddingStrategy::BatchLongest,
        ..Default::default()
    }));

    let has_token_type_ids = session
        .inputs()
        .iter()
        .any(|inp| inp.name() == "token_type_ids");

    let pairs: Vec<(String, String)> = texts.into_iter().map(|t| (query.clone(), t)).collect();
    let batch_len = pairs.len();

    let encodings = tokenizer.encode_batch(pairs, true).map_err(err)?;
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

    let shape = [batch_len, seq_len];
    let t_ids = Tensor::from_array((shape, input_ids))
        .map_err(|e| err(format!("input_ids tensor: {e}")))?;
    let t_mask = Tensor::from_array((shape, attention_mask))
        .map_err(|e| err(format!("attention_mask tensor: {e}")))?;

    let outputs = if has_token_type_ids {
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

    if cols == 0 || batch_len.checked_mul(cols) != Some(data.len()) {
        return Err("unexpected classifier output shape".into());
    }
    let scores: Vec<_> = data
        .chunks_exact(cols)
        .map(|row| {
            if cols == 2 {
                row[1] - row[0]
            } else {
                row[cols - 1]
            }
        })
        .collect();
    if !scores.iter().all(|x| x.is_finite()) {
        return Err("non-finite classifier output".into());
    }
    Ok(json!({"scores":scores}))
}

#[derive(Debug, Deserialize)]
struct TensorInputSpec {
    data: String,
    name: String,
    dtype: String,
    shape: Vec<usize>,
}

fn shape_elems(shape: &[usize]) -> Result<usize> {
    shape.iter().try_fold(1usize, |acc, &d| {
        acc.checked_mul(d)
            .ok_or_else(|| err("tensor shape overflow"))
    })
}

fn decode_tensor_input(spec: &TensorInputSpec, bytes: &[u8]) -> Result<SessionInputValue<'static>> {
    let n = shape_elems(&spec.shape)?;
    let shape = spec.shape.clone();
    match spec.dtype.as_str() {
        "f32" => {
            if n.checked_mul(4) != Some(bytes.len()) {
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
            if n.checked_mul(8) != Some(bytes.len()) {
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
            if n.checked_mul(4) != Some(bytes.len()) {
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

fn execute(opts: Request) -> Result<Value> {
    let mut session = open(&opts)?;
    match opts.op.as_str() {
        "score_pairs" => score_pairs(opts, session),
        "graph_info" => Ok(json!({
            "inputs": session.inputs().iter().map(|v|v.name()).collect::<Vec<_>>(),
            "outputs": session.outputs().iter().map(|v|v.name()).collect::<Vec<_>>(),
            "model_path": opts.model_path,
        })),
        "run_graph" => {
            let mut pairs = Vec::new();
            for spec in opts.inputs {
                let data = STANDARD.decode(&spec.data).map_err(err)?;
                let input = decode_tensor_input(&spec, &data)?;
                pairs.push((spec.name, input));
            }
            let outputs = session.run(pairs).map_err(err)?;
            let mut result = Vec::new();
            for (name, val) in outputs.iter() {
                macro_rules! pack {
                    ($t:ty) => {
                        if let Ok((shape, data)) = val.try_extract_tensor::<$t>() {
                            let bytes: Vec<u8> = data.iter().flat_map(|x|x.to_le_bytes()).collect();
                            result.push(json!({"name": name, "dtype": stringify!($t),
                                "shape": shape.iter().copied().collect::<Vec<_>>(),
                                "data": STANDARD.encode(bytes)}));
                            continue;
                        }
                    };
                }
                pack!(f32);
                pack!(i64);
                pack!(i32);
                pack!(u8);
                return Err(format!("unsupported tensor output {name}"));
            }
            Ok(json!({"outputs":result}))
        }
        _ => Err("unknown ONNX operation".into()),
    }
}

fn main() {
    let response = serde_json::from_reader(std::io::stdin().lock())
        .map_err(err)
        .and_then(execute);
    println!(
        "{}",
        response.unwrap_or_else(|message| json!({"error":message}))
    );
}
