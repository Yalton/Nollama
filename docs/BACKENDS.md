# Backends and model support

The compatibility layer serves the Ollama and OpenAI APIs. What models it can
actually run is decided by the inference backend underneath, and that is where
the real limits are.

## The released backend is a year behind

LocalAI v4.9.0, released 2026-08-20, pins llama.cpp at commit `60addddf` —
build **b6122, published 2025-08-09**. Upstream is past **b10689**. Every model
architecture added to llama.cpp in that year is unsupported by the released
backend.

That single pin explains failures that look unrelated:

| Symptom | Actual cause |
| --- | --- |
| `qwen3-vl` fails with `key not found in model: qwen3vl.rope.dimension_sections` | architecture newer than b6122 |
| gpt-oss rejects every GBNF grammar with an opaque RPC error | backend limitation for that model |
| DeepSeek-V4-Flash cannot load at all | `deepseek_v4` did not exist in b6122 |

LocalAI's `master` branch already pins a current llama.cpp. The backend is a
separate gRPC process from the server, so a master-built backend serves a
v4.9.0 server without touching the compatibility patch.

## Building a current backend

~~~bash
bash deploy/localai/compat/backends/build-llama-cpp-backend.sh
# then point the service at it
LOCALAI_BACKENDS_PATH=/opt/localai/backends-new
~~~

Roughly 45 minutes, mostly CUDA kernels.

Two things learned the hard way:

**Do not pair a new llama.cpp with the v4.9.0 shim.** Bumping `LLAMA_VERSION`
in a v4.9.0 checkout fails in `grpc-server.cpp` after about 26 minutes. The
shim and the pin must come from the same tree, which is why the script builds
from master rather than patching the release.

**Match the CUDA minor version to the released backend, not to the default.**
The build defaults to CUDA 13, whose published backends need a newer driver
than many hosts run. The released backend bundles `libcublas.so.12.8.5.5`, so
CUDA 12.8 is known to work wherever the released one does.

## What the current backend changes

| Model | Released backend | Current backend |
| --- | --- | --- |
| DeepSeek-V4-Flash | cannot load | **runs** |
| `qwen3-vl` | fails | still fails, see below |
| gpt-oss grammars | fails | still fails |

`qwen3-vl` fails identically on a llama.cpp from 2026-08-28, which points at
the GGUF rather than the backend: Ollama serves that model with its own engine,
and its GGUF appears to target that engine rather than llama.cpp.

## DeepSeek-V4-Flash

Runs on the current backend, through llama.cpp, with no special engine.

~~~text
model     unsloth/DeepSeek-V4-Flash-0731-GGUF, UD-IQ1_S, 3 shards, 82.5 GB
plus      dspark-...-Q8_0.gguf, 10.9 GB, the multi-token-prediction head
config    gpu_layers: 0, weights memory-mapped, page cache holds ~115 GB
observed  0.78 tok/s, correct arithmetic reasoning
~~~

It is a 256-expert mixture with 6 experts active per token, so the weights are
large but per-token compute is small — the case CPU offload exists for. It
needs a machine with enough RAM to hold the working set; 125 GB was comfortable.

### The ds4 backend is not the route

LocalAI ships a `ds4` backend (antirez/ds4), a DeepSeek-V4-Flash-specific
engine. It was tried first and rejected these GGUFs twice: `deepseek4.vocab_size`
missing, and then `token_embd.weight` missing, the latter because it does not
appear to follow a multi-shard split. Its published GPU builds are CUDA 13 only.
llama.cpp reads the same files without modification, so ds4 is unnecessary here.
