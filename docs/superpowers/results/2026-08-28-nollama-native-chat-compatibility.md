# Nollama Native Chat Compatibility Qualification

**Date:** 2026-08-28
**Scope:** Native chat and native generate routed through the shared
in-process chat engine. Lifecycle eviction, context telemetry, model management
and any port cutover remain out of scope and are unchanged.
**Outcome:** Native tools, structured output, Qwen vision, streaming and
unsupported-modality errors qualify. Two gate families remain blocked, each
with a reproducible cause recorded below.

## Identities

Source and image:

~~~text
LocalAI source ref:    v4.9.0
LocalAI source commit: f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e
Image tag:             localai-compat:v4.9.0-ollama-compat
Image ID:              sha256:90e0091b7ccd549741a701e9fef5a618238276eb5e2df59921c998f2dafd9054
Binary version:        v4.9.0-compat
~~~

Pinned runtime and builders, unchanged from the prior staging build:

~~~text
LocalAI runtime:
localai/localai:latest-gpu-nvidia-cuda-12@sha256:9556115962a2efe16511cac2832a3f9b3a14c5fae276b65d6bdea10957986c11

UI builder:  node@sha256:c0753125a3789977aefe869cbebccf70e3cfd7ea84ca48547458f02e4f1d7146
Go builder:  golang@sha256:2a0ba12e116687098780d3ce700f9ce3cb340783779646aafbabed748fa6677c
~~~

The image ID differs from the prior staging image
(`sha256:d0651bce7624…`) because this build carries the native chat patch. The
source commit, runtime digest and builder digests are unchanged, so the only
moving part is the compatibility patch.

Qualification run:

~~~text
Harness run id: 20260828T211433Z
Endpoint:       http://127.0.0.1:11435 (loopback only)
~~~

## Isolation

Staging bound loopback only, with production untouched throughout:

~~~text
LISTEN 0 4096 127.0.0.1:11435   0.0.0.0:*
LISTEN 0 4096   0.0.0.0:11434   0.0.0.0:*
LISTEN 0 4096      [::]:11434      [::]:*

ollama-ollama-1 ollama/ollama:0.32.12 Up
{"version":"0.32.12"}
~~~

`/opt/ollama` was not modified and no consumer configuration was changed.

Before building, 15.4 GiB was reclaimed on the host with explicit approval:
the superseded `localai-compat` image, the docker build cache, a nine-month-old
`open-webui` rollback image, and a three-year-old `paidax/tts_modelscope`
image. No volume, no in-use image and no running container was touched.

## Gate ledger

| Gate | PASS | BLOCKED | Prior PASS | Prior BLOCKED |
| --- | ---: | ---: | ---: | ---: |
| context | 0 | 12 | 0 | 12 |
| discovery | 8 | 1 | 8 | 1 |
| embeddings | 9 | 0 | 9 | 0 |
| errors | 3 | 0 | 3 | 0 |
| framing | 4 | 0 | 4 | 0 |
| show | 6 | 0 | 6 | 0 |
| structured_json | 10 | 10 | 10 | 10 |
| structured_schema | 10 | 10 | 0 | 20 |
| survival | 2 | 1 | 1 | 2 |
| tools | 52 | 0 | 20 | 10 |
| vision | 6 | 0 | 3 | 3 |
| vision_negative | 2 | 0 | 0 | 1 |
| **total** | **112** | **34** | **64** | **59** |

The two ledgers are not row-for-row comparable: this run adds streaming tool
probes on both protocols and both models, and its structured schema uses
`enum` and `const` so a model that merely follows the prompt can no longer
pass a constraint test. Both changes make the gates harder, not easier.

## What now qualifies

**Tools — 52 of 52.** Both models, both protocols, non-streaming first call,
tool-result follow-up, and streaming. Every pass required a structured call:
a name plus JSON arguments in `message.tool_calls` (native) or reassembled
`delta.tool_calls` (OpenAI). Tool markup anywhere in a response body is a
failure, so the previous behavior — a Python-style call returned as prose —
cannot pass.

**Structured output on Qwen — 20 of 20.** Both formats, both protocols, with
the discriminating schema. The prior run could not produce a single schema
pass on either protocol.

**Vision — 6 of 6.** Native Qwen vision passes for colour, OCR and spatial
fixtures. The previous `Invalid uri-encoded base64 value` failure came from
the native handler wrapping already-raw base64 in a data URI; native images
are now normalized exactly once.

**Unsupported modality — 2 of 2.** An image sent to `gpt-oss:20b` returns a
structured 4xx classified `unsupported_modality` on both `/api/chat` and
`/v1/chat/completions`. The shared preflight runs before any backend work, so
this is no longer a backend 5xx.

**Survival — 2 of 3.** Deterministic stop and client cancellation both pass.

## Remaining blockers

**gpt-oss:20b with any JSON grammar — 20 rows, both protocols.**
Reproducible and protocol-independent. The same model answers normally with no
`format`/`response_format` set, and fails the moment a grammar is attached:

~~~text
request:  /api/chat, gpt-oss:20b, format json, no other change
response: {"error":"model inference failed: rpc error: code = Unknown
           desc = Unexpected error in RPC handling"}
control:  same model, same route, no format -> 200, done_reason stop
~~~

The failure is raised by the llama.cpp backend, not by the compatibility
patch, and it reaches both protocols identically. It is a backend/runtime
blocker for this model, not a native chat defect. It needs a separate
grammar/backend trace and is out of scope for this slice.

**Context qualification — 12 rows.** Blocked by design, exactly as before: no
request-correlated effective-context evidence exists, so no row can be turned
into a pass. Deferred to the context telemetry plan.

**Root discovery endpoint — 1 row.** Known harness-shape issue: the root
endpoint returns plain text by design and the gate asserts a JSON shape. Not a
server defect.

**`keep_alive: 0` eviction — 1 row.** Lifecycle eviction is explicitly
deferred and was not implemented in this slice.

## A gate defect found and fixed during qualification

The first run of this image reported 44 blocked rows. Ten of them were a
harness flaw, not a server behavior: the structured gates sent `think:false`
on the native payload but no thinking instruction on the OpenAI payload, so
the two protocols were not being asked the same question.

A JSON grammar admits only JSON, so a model that opens a thinking block can
never emit the closing tag. Qwen produced the constrained object correctly,
but the whole object was attributed to reasoning and the response carried
empty content:

~~~text
OpenAI, no thinking instruction:
  content   ""
  reasoning the constrained object
  finish    stop

OpenAI, reasoning_effort "none":
  content   the constrained object
  reasoning absent
~~~

The gate now sends `reasoning_effort: "none"`, the OpenAI spelling of the
native `think:false` it already used. The ledger above is from the run after
that fix, against the same image.

This interaction is worth carrying forward as a product note: JSON mode and
thinking are mutually exclusive for a grammar-constrained turn, on either
protocol.

## Redaction

This artifact records identities, routes, status classes, response shapes and
blocker codes. It contains no prompts, no generated text, no image payloads,
no token contents beyond counts, and no authorization data. Request and
response bodies stayed in the harness temporary directory and were removed on
exit.

## Stop condition

Production Ollama remains healthy on port 11434 with image
`ollama/ollama:0.32.12`. The staging container was stopped after the run and no
listener remains on 11435. No cutover was performed and none is proposed by
this slice.


---

# Addendum: /api/generate through the shared engine

**Image:** `sha256:90e0091b7ccd549741a701e9fef5a618238276eb5e2df59921c998f2dafd9054`
**Source commit:** unchanged, `f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e`

## Why this was needed

`/api/generate` had **zero rows** in the gate matrix, and it still carried the
defect `/api/chat` was fixed for. It built its canonical request from the
prompt and scalar options only, kept just the raw callback text, and discarded
the canonical choices. Concretely:

- `format` was declared on the request schema and never read once, so every
  structured-output request on the route generated unconstrained;
- there was no `images` field at all, so the route could not do vision;
- there was no `think` field;
- `done_reason` was hardcoded to `stop`, so a max-token truncation reported a
  natural finish.

Nothing detected any of this, because nothing tested the route.

## Result

| Gate | PASS | BLOCKED |
| --- | ---: | ---: |
| context | 0 | 12 |
| discovery | 8 | 1 |
| embeddings | 9 | 0 |
| errors | 3 | 0 |
| framing | 4 | 0 |
| generate | 9 | 2 |
| show | 6 | 0 |
| structured_json | 10 | 10 |
| structured_schema | 10 | 10 |
| survival | 2 | 1 |
| tools | 52 | 0 |
| vision | 6 | 0 |
| vision_negative | 3 | 0 |
| **total** | **122** | **36** |

New `generate` rows, both models: plain completion, system prompt, NDJSON
streaming, JSON mode, constrained schema, and vision through the request-level
`images` array. `vision_negative` gains the native generate row, so an image
sent to a text-only model now returns a structured 4xx on all three of
`/api/chat`, `/v1/chat/completions` and `/api/generate`.

Every `generate` row passes except `gpt-oss:20b` with `json` and `schema` —
the same backend grammar crash already documented above, reproduced
identically on the new route. `/api/generate` behaves exactly as `/api/chat`
does, including where the backend is broken.

## Still unimplemented on /api/generate

Unchanged by this work and not claimed: the `context` continuation array
(declared in the schema, never populated), `suffix`, and `template`.

## A harness defect found during this qualification

The first attempt at this run reported 107 blocked rows. One `qwen3.6:27b`
load failed with CUDA OOM — 17.5 GiB requested on a 24 GiB card that another
workload was still holding — and the server then put that model into a load
cooldown. Every subsequent request failed fast with a message mentioning
neither OOM nor CUDA, so the classifier filed 75 of them as `server_error`
across gates that were never actually exercised.

One environmental fault read as dozens of independent contract failures, which
is the opposite of what the ledger is for. `cooldown` now classifies as
`resource_exhausted`, so a cascade is visible as the single resource problem it
is. The run recorded above was taken on a verified-idle GPU and contains zero
`resource_exhausted` rows.

## Isolation

~~~text
LISTEN 0 4096 0.0.0.0:11434  0.0.0.0:*
LISTEN 0 4096    [::]:11434     [::]:*

localai-compat removed
ollama-ollama-1 up=running restarts=0 image=ollama/ollama:0.32.12
{"version":"0.32.12"}
models=10
GPU 1 MiB
/opt/ollama unchanged
~~~
