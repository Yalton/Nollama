# Ollama Compatibility Adapter and Model Feature Gates Design

**Date:** 2026-08-27

**Status:** Approved for implementation planning

## Goal

Make the staged LocalAI service compatible with the legacy Ollama embedding
endpoint, then measure tools, structured output, vision, and context behavior
using fresh Qwen3.6 and GPT-OSS artifacts. Keep production Ollama unchanged
until the evidence supports a later cutover decision.

## Evidence and constraints

- `ollama-ollama-1` remains the production service on
  `192.168.50.210:11434`, using Ollama `0.32.12` and `/opt/ollama`.
- LocalAI `v4.9.0` with the pinned CUDA 12 llama.cpp backend has been tested
  on loopback port `11435`.
- Fresh, checksum-verified GGUFs for Qwen3.6-27B Q4_K_M and GPT-OSS-20B MXFP4
  both load and answer through LocalAI using the aliases `qwen3.6:27b` and
  `gpt-oss:20b`.
- LocalAI's current Ollama handler uses the plural `embeddings` response for
  both `/api/embed` and `/api/embeddings`; the [Ollama API contract](https://github.com/ollama/ollama/blob/main/docs/api.md#generate-embedding)
  defines the deprecated `/api/embeddings` route as a scalar request returning
  singular `embedding`.
- The 4090 has 24 GiB of VRAM and is shared with other workloads. LocalAI must
  keep one active backend and one request slot, and the host must retain at
  least 40 GiB of free root storage.
- The existing repository and host contain unrelated user changes. Only files
  in the LocalAI deployment and migration documentation paths are in scope.

## Scope

### In scope

1. Patch the LocalAI Ollama HTTP adapter at the pinned `v4.9.0` source commit.
2. Give `/api/embed` and `/api/embeddings` separate request and response
   contracts while sharing the embedding computation.
3. Correct tagged-alias lookup for `/api/show` using either the `name` or
   `model` request field.
4. Build and run a digest-pinned patched LocalAI image only in staging.
5. Add deterministic unit, integration, and feature-gate coverage for the
   fresh model artifacts.

### Out of scope

- Changing or deleting production Ollama containers, manifests, blobs, or
  consumer configuration.
- Replacing `/api/embed`'s modern batch response.
- Treating a model that silently fits down from a requested context as a pass.
- Treating GPT-OSS rejection of image input as a failure; GPT-OSS is a text
  model and is not a vision target.
- Port cutover, the seven-day rollback soak, or further model cleanup.

## Decision and alternatives

### Selected: patched LocalAI adapter

The response-shape mismatch belongs at the HTTP adapter boundary. A small
source patch keeps the compatibility behavior inside the service, avoids
client-specific changes, and leaves every non-legacy route untouched. The
patched binary will be built from a pinned LocalAI source commit and run with
the already pinned CUDA image/backend. The upstream image and the production
Ollama compose project remain available for immediate rollback.

### Rejected for this phase: front-door response proxy

A sidecar could rewrite only `/api/embeddings` without rebuilding LocalAI, but
it would add another permanent process, another stream/error-handling boundary,
and a second place to solve tagged model lookup. It remains a fallback only if
the pinned LocalAI source cannot be built reproducibly.

### Rejected: change clients to `/api/embed`

That would abandon the plug-and-play requirement for programs that still call
the legacy route. Client migration can happen later, but it is not a
replacement for server compatibility.

## Adapter contracts

The patch must preserve the following route behavior:

| Route | Request contract | Response contract | Invalid input |
| --- | --- | --- | --- |
| `/api/embed` | `model` plus scalar `input` or string-array `input` | LocalAI/Ollama modern `{ "embeddings": [[...]] }` | Existing structured 4xx behavior |
| `/api/embeddings` | `model` plus one scalar string `prompt` | `{ "embedding": [...] }` with no `embeddings` key | Empty, missing, non-string, or batch input returns 4xx |
| `/v1/embeddings` | OpenAI embedding request | Existing OpenAI `data[].embedding` shape | Existing structured 4xx behavior |

The legacy handler must never flatten a batch by selecting its first vector.
It returns one vector with the same dimensionality produced by the embedding
model, currently 1024 dimensions for `mxbai-embed-large`. Upstream backend
errors preserve their status and structured error body. Prompts, vectors,
authorization headers, and request bodies are not logged by the adapter.

The `/api/show` resolver must resolve a configured alias containing a tag, such
as `qwen3.6:27b`, when the request supplies either `{ "name": ... }` or
`{ "model": ... }`. It must return model details and capabilities without
altering `/api/tags` or `/v1/models` identifiers.

## Runtime architecture

```text
existing clients
      |
      +--> 192.168.50.210:11434  Ollama production / rollback
      |
      +--> 127.0.0.1:11435       patched LocalAI staging
                                    |
                                    +--> pinned llama.cpp backend
                                    +--> fresh GGUFs and embedding model
```

The patched LocalAI container uses the existing staging resource policy:

- pinned LocalAI CUDA image and pinned llama.cpp backend;
- `LOCALAI_MAX_ACTIVE_BACKENDS=1`;
- `LOCALAI_MAX_CONCURRENT_BACKEND_REQUESTS=1`;
- 12 runtime threads;
- three-minute idle watchdog;
- `/opt/localai/compat-models` mounted read-only as the sole `/models` root;
- every `parameters.model` and `mmproj` value is a safe relative filename
  resolved beneath `/models`. Pinned LocalAI v4.9.0 rejects absolute paths and
  parent traversal before checking whether a referenced file exists;
- no authentication or automatic gallery/backend upgrades.

The immutable fresh artifacts and any matching vision projector remain under
the separate `fresh-models` source directory and are exposed to the test
container by same-filesystem hardlinks in `/opt/localai/compat-models`. This
adds model-root directory entries without copying model data. They are not
hard-linked into `/opt/ollama` and do not replace retained Ollama blobs.

## Implementation and verification units

The implementation plan will keep these responsibilities separate:

1. **Adapter patch:** legacy embedding response type/handler and tagged model
   resolver, with focused Go tests.
2. **Pinned image build:** reproducible source pin, patch application, binary
   build, image identity, and runtime command.
3. **Staging configuration:** test-only aliases for fresh models, context-size
   variants, and any required Qwen vision projector.
4. **Compatibility harness:** redacted route checks and feature gates. Tests
   report status, response keys, field types, vector dimensions, token counts,
   effective context, latency, VRAM, and error class without saving prompts or
   generated content.

## Feature-gate matrix

### Embeddings

Run scalar and batch tests for `/api/embed`, the scalar legacy
`/api/embeddings`, and `/v1/embeddings`. Require 200 responses, valid JSON,
1024-dimensional vectors, and the exact singular legacy field. Send invalid
and batch requests to `/api/embeddings` and require a clear 4xx response.

### Tools

For both `qwen3.6:27b` and `gpt-oss:20b`, run five repetitions through native
`/api/chat` and OpenAI `/v1/chat/completions`. Each response must contain a
structured function call with the requested function name, valid JSON
arguments, and a stable call identifier where the protocol supplies one. A
second request containing the tool result must complete normally. Literal XML
or text such as `<function=...>` is a failure.

### Structured output

For both models, run five repetitions using an Ollama JSON schema in native
`format` and the equivalent OpenAI `response_format` schema. Parse the returned
content as JSON and require the exact required fields and types, no Markdown
fences, and no extra properties. JSON mode is tested separately from schema
mode when the route supports both.

### Vision

Use a model/projector pair that is explicitly compatible with the LocalAI
llama.cpp backend. Test a small color fixture, an OCR fixture, and a spatial
fixture through native image input and OpenAI `image_url` input. Require the
expected answer and a normal completion for Qwen. Test GPT-OSS with image
input only to confirm it returns a clear unsupported-modality error rather than
crashing or silently ignoring the image.

### Context

Create separate test aliases at 8,192, 10,240, and 32,768 tokens. Each request
contains tokenizer-measured filler and three unique sentinel strings placed at
approximately 5%, 50%, and 95% of the prompt. Require all three sentinels in
the response, a successful completion, and backend logs showing the requested
effective context. Any OOM, CPU spill, automatic fit-down, or missing needle
blocks that context tier but does not invalidate lower tiers.

The 32K test is a qualification gate against the 24 GiB VRAM envelope, not an
assumption. Results are recorded separately for Qwen3.6 and GPT-OSS.

### Discovery and error behavior

Test `/`, `/api/version`, `/api/tags`, `/api/show`, `/api/ps`, and `/v1/models`
with both aliases. Test tagged aliases through both `/api/show` request keys,
unknown models, malformed JSON, cancellation, stop sequences, and
`keep_alive: 0`. A route that responds 200 with a different shape is a
failure, even when generation itself succeeds.

## Rollout and rollback

1. Build the patched image and start it only on `127.0.0.1:11435`.
2. Verify the image digest, source commit, container health, GPU visibility,
   and Ollama health on `11434`.
3. Run unit tests, embedding contract tests, and the feature matrix.
4. Stop the temporary LocalAI container after testing; retain the image,
   staging configs, and fresh artifacts for reproducibility.
5. Do not change the stable port or remove any model as part of this design.

Rollback is stopping/removing the staging LocalAI container and continuing to
use the untouched Ollama container on `11434`. No rollback requires rebuilding,
redownloading, or modifying Ollama data.

## Acceptance criteria

This phase is successful when:

1. `/api/embeddings` returns singular `embedding` for scalar `prompt` input,
   rejects batches, and preserves the modern `/api/embed` response.
2. Tagged aliases resolve through `/api/show` using both request fields.
3. Both fresh models pass native and OpenAI chat, streaming, discovery, and
   error-shape checks.
4. Tool and structured-output results meet their exact validation criteria.
5. Qwen vision passes with its matching projector and GPT-OSS rejects images
   clearly.
6. 8K and 10K context results are measured; 32K is either a verified pass or
   explicitly recorded as outside the 24 GiB deployment envelope.
7. Ollama remains healthy on `11434`, its model store is unchanged, and no
   unapproved model or consumer configuration is modified.
