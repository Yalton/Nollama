# Nollama: Ollama-Compatible Local Inference Design

**Date:** 2026-08-27

**Status:** Proposed — awaiting implementation approval

## Goal

Build Nollama, a Dockerized local inference service that can replace the
Ollama endpoint for clients that use its native HTTP API, while retaining the
existing OpenAI-compatible API. The first release targets the inference and
discovery contracts used by this deployment; it does not claim to implement
every Ollama model-management operation until those operations have their own
tests.

Nollama must be safe to qualify beside production Ollama and must not require
client changes when a verified deployment is eventually moved to port 11434.

## Current evidence

The staged LocalAI v4.9.0 image already passes model discovery, embeddings,
basic framing, cancellation, and the existing `/api/show` compatibility
patch. The remaining failures are concentrated at the native chat adapter:

- Native `/api/chat` builds an OpenAI request from model, messages, stream,
  context, cancellation, and scalar options, but does not copy native
  `tools` or `format` into that request.
- Native non-streaming chat captures only plain generated text, so structured
  choices and tool calls produced by the common inference code are discarded.
- Native image handling enters a different preprocessing path from the
  passing OpenAI path and currently fails before useful inference.
- Native `format` therefore has no constrained-decoding effect. A prose
  answer that happens to resemble JSON is not a structured-output pass.
- `keep_alive` is absent from the native request schema, while the service
  already has a concurrency-safe model shutdown primitive that can support it.
- Context qualification is not yet trustworthy because request-correlated
  effective-context and allocation evidence is missing.

The production service remains `ollama-ollama-1` on
`192.168.50.210:11434`. Nollama qualification remains isolated on port
`11435` until all required gates pass.

## Compatibility promise

Nollama uses explicit compatibility tiers so a published image does not imply
that an untested Ollama route is supported.

### Tier 1: inference compatibility

Required for the first publishable candidate:

- `POST /api/chat`, including streaming and non-streaming responses;
- `POST /api/generate` for the request forms used by the deployment;
- `POST /api/embed` and legacy scalar `POST /api/embeddings`;
- `POST /v1/chat/completions` and `POST /v1/embeddings`;
- native tools, follow-up tool messages, JSON mode, JSON schema mode, Qwen
  vision, stop sequences, cancellation, and `keep_alive` behavior;
- OpenAI tools, structured output, vision, SSE framing, finish reasons, and
  usage fields.

### Tier 2: discovery compatibility

Required for the first candidate:

- `GET /`, `GET /api/version`, `GET /api/tags`, `POST /api/show`,
  `GET /api/ps`, and `GET /v1/models`;
- tagged model aliases resolve consistently through `/api/show` whether the
  client sends `name` or `model`;
- unknown models, malformed JSON, unsupported image modalities, and backend
  failures return stable structured errors with the correct HTTP class.

### Tier 3: model management

`/api/pull`, `/api/push`, `/api/create`, `/api/copy`, `/api/delete`, and blob
transfer endpoints are a separate release slice. Until implemented and
tested, the image and documentation must label them unsupported rather than
silently pretending that a request succeeded. Static GGUF files and Nollama
model configuration are the supported provisioning path for the first
candidate.

## Design decisions

### One canonical chat execution engine

Both HTTP protocols must enter one internal chat execution path:

```text
Ollama request ──┐
                 ├─> native request translator ─┐
OpenAI request ──┘                               │
                                                 v
                                  canonical chat execution engine
                                  (grammar, tools, images, backend)
                                                 │
                 ┌───────────────────────────────┴────────────────┐
                 v                                                v
       Ollama response serializer                         OpenAI serializer
       NDJSON /api/chat                                    SSE /v1/chat
```

The engine returns a protocol-neutral result or event stream containing:

- assistant text and reasoning channels when available;
- structured tool calls with type, stable ID, function name, and JSON
  arguments;
- usage counts and the actual termination reason;
- structured backend or validation errors;
- request correlation metadata for runtime qualification.

The native route must not call the OpenAI HTTP handler over localhost. That
would add a second network boundary, make cancellation and streaming fragile,
and prevent the service from sharing request-scoped state cleanly. Instead,
the existing OpenAI handler's lower-level preparation, grammar, tool parsing,
and `ComputeChoices` behavior should be extracted or reused in-process. The
OpenAI route must keep its current wire behavior after the extraction.

### Native request translation

The translator converts the native request into the canonical request once:

- `messages` preserve role, name, text, prior tool calls, and tool results;
- `tools` use the existing shared function/tool types rather than a second
  parser;
- `format: "json"` becomes JSON-object response formatting;
- an Ollama schema object becomes the canonical JSON-schema response format;
- generation options map to the existing temperature, top-p, top-k,
  repetition, max-token, seed, and stop fields;
- images are normalized exactly once into the representation expected by the
  canonical engine. Raw base64 and data URIs must not be successively wrapped
  or stripped;
- `think`, cancellation, and streaming mode retain their native semantics;
- `keep_alive` is parsed into a request-scoped model-retention policy.

The translator rejects malformed tools, invalid schemas, unsupported image
modalities, and invalid legacy embedding requests before backend execution.

### Native response translation

For non-streaming `/api/chat`, the serializer emits one Ollama completion
object with `message.tool_calls` when a tool call is returned. It must not turn
a structured call into Python, XML, or prose text. It preserves usage fields,
reasoning where supported, `done`, and the actual `done_reason`.

For streaming `/api/chat`, the serializer emits Ollama NDJSON chunks and a
final done object. The OpenAI serializer continues to emit SSE. A disconnect
must cancel the same underlying request in either protocol.

### Lifecycle semantics

Add `keep_alive` to the native request contract without changing the default
idle policy. `keep_alive: 0` means the exact model used by that request is
released after the response is fully flushed. A positive duration overrides
the request's retention deadline; a negative duration requests retention until
normal process shutdown if that behavior is supported by the scheduler.

Shutdown must happen in a deferred request lifecycle hook, after streaming
completion and after cancellation cleanup. It must be concurrency-safe and
must never unload a model that another request acquired after this request
started. Qualification checks the model list, backend process, and GPU memory;
filtering `/api/ps` alone is not acceptable.

`options.stop` is treated separately from lifecycle. The engine must stop at
the requested sequence and report a termination reason based on the actual
cause, not a hardcoded native value. A deterministic probe places a unique
marker after the stop sequence and fails if that marker leaks.

### Runtime evidence

Every qualification request receives a correlation ID. Structured logs or a
test-only diagnostics endpoint record, without prompts or generated content:

- protocol, route, model alias, and request ID;
- requested and effective context size;
- backend instance/PID and load/unload timestamps;
- GPU offload, allocation, CPU spill, and fit-down status;
- cancellation, stop, keep-alive, and termination reason.

The context gate passes only when the evidence belongs to the tested request.
If the runtime cannot prove the requested context or GPU envelope, the row is
`BLOCKED` or `OUTSIDE-ENVELOPE`, never a guessed pass.

## Implementation slices

The work is deliberately staged so each behavior has a reversible boundary.

1. **Contract fixtures and shared engine seam.** Add unit fixtures for native
   request translation and response serialization, then extract the smallest
   in-process canonical chat seam from the OpenAI handler. Preserve existing
   OpenAI tests before changing native behavior.
2. **Native chat compatibility.** Route native chat through that seam. Cover
   tools and follow-up tool results, JSON/schema formats, Qwen images, native
   NDJSON, cancellation, error classes, and the GPT-OSS unsupported-vision
   response.
3. **Lifecycle and stop.** Implement `keep_alive`, actual model eviction, and
   deterministic stop probes with bounded polling and process/GPU evidence.
4. **Context observability.** Add correlation-aware runtime telemetry and run
   the 8K, 10K, and 32K qualification tiers for Qwen3.6 and GPT-OSS.
5. **Nollama packaging.** Rename the distribution-facing image and CLI
   metadata, document supported tiers, add a healthcheck, pin source/runtime
   identities, and provide staging and cutover Compose examples. Keep the
   LocalAI compatibility patch reproducible until Nollama has an independent
   release process.
6. **Model management, only if needed.** Implement and test provisioning and
   mutation routes as a separate scope. Do not expand the first candidate
   merely to reproduce Ollama's registry service.

The first coding stop condition is reached when the native tools, structured
output, vision, streaming, and error tests either pass or produce a concrete
backend/runtime blocker. At that point the image is not cut over while the
next cause is investigated.

## Verification matrix

The staged feature harness must prove:

- both Qwen3.6 and GPT-OSS pass five native and five OpenAI tool attempts,
  including a follow-up tool result, with valid names, IDs, and JSON args;
- both models pass JSON and schema modes through both protocols five times,
  using constraints such as `const` or `enum` that prompt compliance alone
  cannot satisfy reliably;
- Qwen vision passes three fixtures through native images and OpenAI
  `image_url`; GPT-OSS returns a structured unsupported-modality 4xx;
- stop suppresses the marker in five deterministic attempts and reports the
  real termination reason;
- `keep_alive: 0` unloads the exact model and returns resources within a
  bounded interval;
- 8K and 10K context rows prove exact requested context with no CPU spill or
  fit-down; 32K either passes inside the 24 GiB envelope or is explicitly
  outside it;
- existing embeddings, tagged show, discovery, framing, cancellation, and
  error gates remain passing;
- production Ollama's container, image, port 11434, model store, and
  configuration are unchanged before and after staging.

The result ledger records `PASS`, `BLOCKED`, `OUTSIDE-ENVELOPE`, or
`NOT-IMPLEMENTED` per assertion. “The model answered” is not sufficient for a
compatibility pass when the protocol shape or constraint was not honored.

## Deployment and rollback

Nollama is built and tested as a Docker image. The staging Compose project
binds only `127.0.0.1:11435`, uses the pinned CUDA runtime/backend, mounts the
dedicated Nollama model root read-only, and preserves the one-backend/one-slot
GPU policy. The stable Ollama container remains the front door on
`192.168.50.210:11434` throughout qualification.

After a full pass, cutover is still a separate operator decision. It consists
of stopping or rebinding Ollama, binding the verified Nollama image to
11434, and immediately rerunning discovery, embeddings, native chat, and
OpenAI chat checks. Rollback is stopping Nollama and restoring the preserved
Ollama Compose service and `/opt/ollama`; it must not require redownloading
models.

## Publication requirements

Before publishing a public Nollama repository or image:

- include a compatibility table with tested routes and explicitly unsupported
  routes;
- publish reproducible source, runtime, and model-config identities;
- include the conformance harness and redacted example requests/responses;
- document model provisioning, GPU/context envelope, security exposure, and
  rollback;
- avoid claiming that Nollama is Ollama or that all Ollama behavior is
  identical; describe it as an Ollama-compatible service;
- run the full matrix from a clean checkout and record the result artifact.

## Acceptance criteria

This design is implemented when the first publishable candidate satisfies the
Tier 1 and Tier 2 matrix above, has no unresolved native/OpenAI divergence in
the tested behaviors, reports unsupported Tier 3 operations honestly, and
passes the production-isolation and rollback checks. Until then, the current
Ollama service remains authoritative.
