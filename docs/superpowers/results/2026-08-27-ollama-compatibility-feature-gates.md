# Ollama compatibility and feature-gate result

**Run:** `20260828-compat-path-fix-20260828T030506Z`
**Host:** `192.168.50.210` (`mlbox`)
**Status:** **BLOCKED for cutover; embedding and discovery gates pass**

## Executive result

The model-root remediation worked. LocalAI accepted all nine YAMLs after the
model and projector files were placed under `/opt/localai/compat-models` and
referenced by safe relative filenames. The compatibility container started
healthy, exposed all nine expected aliases, and passed the smoke suite.

The service is not yet a complete Ollama drop-in for the tested feature set:

- Modern and legacy embedding contracts pass, including strict singular
  `/api/embeddings` behavior and all five invalid-input cases.
- Tagged `/api/show` resolution through both `name` and `model` passes for
  Qwen3.6 and GPT-OSS; unknown non-`:latest` tags remain 404.
- OpenAI tool calls pass for both models; native Ollama tool calls fail the
  structured-call contract for all ten attempts.
- Native JSON mode passes for both models; OpenAI JSON mode passes for neither
  model, and all schema-mode rows are blocked.
- OpenAI Qwen vision passes all three fixtures; native Qwen vision fails all
  three. The GPT-OSS negative control returned an unsupported-modality error
  classification but did not meet the required accepted 4xx condition.
- Cancellation survives, but stop and `keep_alive: 0` eviction do not pass.
- Context qualification remains deliberately fail-closed: all twelve rows are
  `BLOCKED/request_association_unavailable`. No context tier is claimed as
  verified or outside the 24 GiB envelope.

The compatibility service was stopped after testing. Production Ollama stayed
on `11434`; no port cutover occurred.

## Identity and staging

| Item | Verified value |
| --- | --- |
| LocalAI source commit | `f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e` |
| Runtime image | `localai/localai:latest-gpu-nvidia-cuda-12@sha256:9556115962a2efe16511cac2832a3f9b3a14c5fae276b65d6bdea10957986c11` |
| Compatibility image tag | `localai-compat:v4.9.0-ollama-compat` |
| Compatibility image ID | `sha256:d0651bce76242ee9b130f892cf2242117fa46a778aaea8b0e3e8e0add804779e` |
| UI builder | `node@sha256:c0753125a3789977aefe869cbebccf70e3cfd7ea84ca48547458f02e4f1d7146` |
| Go builder | `golang@sha256:2a0ba12e116687098780d3ce700f9ce3cb340783779646aafbabed748fa6677c` |
| llama.cpp backend | `oci://quay.io/go-skynet/local-ai-backends:latest-gpu-nvidia-cuda-12-llama-cpp@sha256:cc8c4c4945715d6d70f172a217691f973c2eabd81140476d992c047a418cfad8` |
| Container identity | `localai-compat` used the exact compatibility image ID |
| Port | `127.0.0.1:11435 -> 8080`; no `11434` mapping |
| Compose policy | one service, `pull_policy: never`, model/backend mounts read-only |

Remote model-root validation reported nine YAMLs, ten model references, zero
path failures, and exact alias discovery. The three fresh generation files
and projector are same-filesystem hardlinks, not copies:

| Artifact | Size | SHA-256 | Compatibility inode |
| --- | ---: | --- | ---: |
| `Qwen3.6-27B-Q4_K_M.gguf` | 19,095,766,304 | `65b753ea835627f7b511143c6ceb976525c7f21f5df8c664bc0a9c23d1c49921` | `6820319` |
| `gpt-oss-20b-MXFP4.gguf` | 12,109,566,624 | `27cd6c432c7672cb812a92f611cf3ba7bbc35928262bb1e1253ff4ee6ae35901` | `6820321` |
| `mmproj-Qwen3.6-27B-BF16.gguf` | 931,145,984 | `65582658c19c23ce991818985ecddf3a403fd31c9307b229c9ea0da4cb78d260` | `6820322` |
| `mxbai-embed-large.gguf` | 669,603,712 | `819c2adf5ce6df2b6bd2ae4ca90d2a69f060afeb438d0c171db57daa02e39c3d` | `1969682` |

All sources and `/opt/localai/compat-models` were on device `64768`. The
remote pre-change YAML/Compose backup is:

```text
/home/yalt/Documents/Docker/LocalAI/verification/20260828-compat-path-fix-prechange
```

The complete redacted run evidence is:

```text
/home/yalt/Documents/Docker/LocalAI/verification/20260828-compat-path-fix-20260828T030506Z
```

It contains the preflight, validation, startup, smoke, redacted feature TSV
and JSON, production comparisons, teardown, and final checks. The JSON summary
was regenerated from the preserved redacted TSV after the serializer fix; the
original malformed serializer output remains as
`compat-feature-gates-20260828T024903Z.json.pre-serializer-fix`.

## Feature-gate totals

The redacted feature harness produced 123 rows:

| Gate | PASS | BLOCKED | OUTSIDE-ENVELOPE |
| --- | ---: | ---: | ---: |
| `context` | 0 | 12 | 0 |
| `discovery` | 8 | 1 | 0 |
| `embeddings` | 9 | 0 | 0 |
| `errors` | 3 | 0 | 0 |
| `framing` | 4 | 0 | 0 |
| `show` | 6 | 0 | 0 |
| `structured_json` | 10 | 10 | 0 |
| `structured_schema` | 0 | 20 | 0 |
| `survival` | 1 | 2 | 0 |
| `tools` | 20 | 10 | 0 |
| `vision` | 3 | 3 | 0 |
| `vision_negative` | 0 | 1 | 0 |
| **Total** | **64** | **59** | **0** |

### Contract and capability details

- `/api/embed`: scalar and two-item batch both passed with 1024-dimensional
  vectors.
- `/api/embeddings`: scalar passed with exactly one top-level `embedding`
  field; missing, empty, numeric, array, and supplied-`input` requests all
  returned accepted 4xx errors.
- `/v1/embeddings`: scalar passed with a 1024-dimensional vector.
- `/api/tags` and `/v1/models`: each exposed the exact nine aliases with name
  hash `adc0758857daf3394045b95d5910bacbe9ade1842ac1fc35aad1906227fb1160`.
- `/api/show`: six positive tagged name/model lookups passed, and both unknown
  non-`:latest` tag checks passed as 404.
- Framing: native non-stream/NDJSON and OpenAI non-stream/SSE checks passed.
- Error survival: unknown model, malformed JSON, and invalid modern embedding
  input passed; cancellation followed by root health also passed.
- The feature harness's root discovery row was blocked because `/` was not a
  JSON object, although the smoke suite accepted the root health response.

## Production boundary

Production Ollama smoke passed before and after the compatibility probes. The
following remained unchanged:

- container `ollama-ollama-1` ID
  `e79134e4fdfa5868bb6120d04acca3da242c6ab17a184069dda0adb8f8fcbc623`;
- image `ollama/ollama:0.32.12`, ID
  `sha256:94daab080b53ed3fe1c2b765c1dc81a27b1ffa8eeb8bb1ee047c0564cb8a23f1`;
- start time `2026-08-28T00:37:16.227996118Z`, restart count `0`;
- port `11434` bindings;
- ten-model count and canonical model-name SHA
  `3c4c5346e2307a884438929cb1caa09ad07561c0ce9a65c33bea0be5425b6658`.

Root availability was 55,192,464 KiB before startup and 55,191,792 KiB at
final check, above the 40 GiB phase floor. The final GPU snapshot was idle
after teardown with 1 MiB used; no compatibility container or 11435 listener
remained. No Ollama model, blob, image, consumer configuration, or production
Compose file was modified.

## Decision

Do not cut over `11434` yet. The implementation now has a viable Dockerized
Ollama-compatible endpoint for discovery and embeddings, but native Ollama
tool calls and several capability/survival gates remain unverified or failed.
The next bounded work should target the native tool/structured/vision and
survival failures, then add a separately attributable context test. Keep the
compatibility service stopped and retain Ollama as the active front door.
