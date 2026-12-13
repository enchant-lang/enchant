# Native port executables

Port executables have a versioned message protocol and a process lifetime.
Their crates live below this directory, separate from the direct `runtime/extensions/*`
NIF crates and their shared-library ABI declarations.

`formal_worker` serves the typed formal DAG protocol for Z3 and OxiZ. Its
independent SDK product is declared in `nix/formal-worker.nix`; language-facing
ownership and deadlines live in `formal.backend`. It is not loaded into the
BEAM as a NIF.

## ONNX inference

Build with `cargo build --locked --release --manifest-path runtime/extensions/ports/onnx_worker/Cargo.toml`.
Set `ENCHANT_ONNX_WORKER` to the resulting absolute path to `ec-onnx-worker`
or put it on PATH. Set `ORT_DYLIB_PATH` to an ABI-compatible ONNX Runtime
shared library. Run `bash tests/scripts/onnx_worker.sh` from the checkout.

Each process reads one JSON request from stdin and writes one JSON reply.
`graph_info` inspects the model, `run_graph` transports named little-endian
tensors using base64, and `score_pairs` tokenizes and scores a query batch.
The worker reloads the model per request and releases its memory on exit.
