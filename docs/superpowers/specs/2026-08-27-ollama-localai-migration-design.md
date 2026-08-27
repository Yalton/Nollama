# Ollama-to-LocalAI Migration Design

**Date:** 2026-08-27

**Status:** Approved for staged implementation

## Goal

Replace the Dockerized Ollama service on `192.168.50.210` with LocalAI backed by llama.cpp while preserving the existing Ollama and OpenAI API contracts for all verified consumers. Reclaim storage by removing only explicitly approved, unused model tags after the migration has a rollback soak period.

## Current state

- Host: `mlbox`, Ubuntu 22.04, Docker, RTX 4090 with 24 GiB VRAM, approximately 125 GiB RAM.
- Ollama: container `ollama-ollama-1`, version `0.32.12`, host port `11434`.
- Ollama data: `/opt/ollama`, approximately 120 GiB of model blobs, with approximately 70 GiB free on the root filesystem.
- GPU policy: one loaded model, one request at a time, three-minute idle retention because the GPU is shared with other services.
- Consumers use both native Ollama routes (`/api/chat`, `/api/embed`, `/api/show`) and OpenAI routes under `/v1`.
- The current live inventory shows recent use of `qwen3.8:27b`, `qwen3.6:27b`, `gpt-oss:20b`, `mxbai-embed-large:latest`, `qwen3:14b`, and `qwen3:32b-ctx10k`.

## Architecture

The migration uses an expand/verify/cutover/contract sequence:

```text
existing consumers
        |
        v
192.168.50.210:11434  Ollama-compatible front door
        |
        +-- staging: LocalAI on 11435
        +-- rollback: Ollama on 11434 until cutover
```

LocalAI is deployed beside Ollama first. No consumer configuration changes are required during staging. After the compatibility gates pass, LocalAI takes host port `11434`; the original Ollama compose project and model store remain available for rollback.

LocalAI model files live in a dedicated directory and use checksum-verified selected GGUF artifacts. Ollama manifests are not treated as LocalAI configuration. Existing blobs may be hard-linked or reflinked when that preserves the checksum and does not consume another full copy of the model.

## Runtime configuration

- Pin the LocalAI CUDA 12 image by immutable digest.
- Use the llama.cpp backend for GGUF models.
- Set `LOCALAI_MAX_ACTIVE_BACKENDS=1`.
- Enable the idle watchdog with a three-minute timeout.
- Set chat model context to 32,768 tokens for the initial migration.
- Keep LocalAI staging on private port `11435`; only the eventual front door may bind the verified LAN address `192.168.50.210:11434`.
- Do not enable LocalAI authentication during this functional migration; current consumers have mixed authentication behavior. Authentication is a separate change.

Initial staged aliases cover every retained Ollama tag so a later port swap does
not silently remove a currently discoverable model:

- `qwen3.8:27b`, `qwen3.6:27b`, `qwen3-coder:30b`, and `gpt-oss:20b`
- `mxbai-embed-large:latest`, `qwen3:14b`, `qwen3:32b`, and
  `qwen3:32b-ctx10k`
- `qwen3-vl:latest` and `llava:latest`

The two approved Qwen2.5 Coder cleanup tags are intentionally excluded. No
model is deleted during staging.

## Verification contract

The baseline is captured from the live Ollama service before any cutover. The LocalAI service must be tested on `11435` for:

- `/`, `/api/version`, `/api/tags`, `/api/show`, and `/api/ps`.
- `/api/chat` in streaming and non-streaming modes.
- Native tools, structured JSON through `format`, Qwen thinking behavior, images, stop handling, cancellation, and `keep_alive` requests.
- `/api/generate` with the request forms used by existing clients.
- `/api/embed` and `/api/embeddings` with scalar and batch inputs, including the expected 1024-dimensional embedding output.
- `/v1/models`, `/v1/chat/completions`, and `/v1/embeddings`, including SSE framing, tool calls, finish reasons, usage, errors, and exact model identifiers.

The verification uses real consumer smoke tests for SlopSuite, Omnoculi, SiliconDragon, Weltbon, AutoResearcher, AI Tinder, Airistotle, and OpenTruth where available. A route that exists but returns a different response shape, loses a tool call, loses reasoning separation, changes embedding dimensions, or loses context is not considered compatible.

Performance gates for each retained generation model are 100% GPU offload, no out-of-memory event, no material CPU spill, warm generation throughput at least 80% of the Ollama baseline, and warm p95 latency no more than 125% of baseline. Embeddings must preserve vector dimensions and pass representative retrieval checks before any vector-backed consumer is switched.

## Cutover and rollback

Cutover occurs only after all required tests pass and no batch GPU workload is running:

1. Stop or rebind Ollama so host port `11434` is available.
2. Bind LocalAI to host port `11434` with the same LAN-only exposure.
3. Verify root health, model discovery, embeddings, and one native and one OpenAI chat request.
4. Monitor errors, latency, GPU memory, and model load behavior.

Rollback restores the preserved Ollama compose configuration and `/opt/ollama` model store, verifies `/api/version` and `/api/tags`, and returns the service to port `11434`. If a staged or cutover test fails, restore Ollama before investigating LocalAI.

The Ollama rollback path remains intact for at least seven days after full cutover. No model deletion occurs during that window.

## Model cleanup policy

Retain:

- `qwen3.8:27b`, `qwen3.6:27b`, `qwen3-coder:30b`, and `gpt-oss:20b`.
- `mxbai-embed-large:latest`.
- `qwen3:14b`, because it is actively used and referenced by multiple applications.
- `qwen3:32b` and `qwen3:32b-ctx10k`, because the tags remain part of the live
  Ollama inventory and the latter has recent observed use.
- `qwen3-vl:latest` and `llava:latest` until the vision replacement is verified.

Approved cleanup target after staging and the rollback soak:

- `qwen2.5-coder:32b`
- `qwen2.5-coder:32b-ctx12k`

These two tags share one approximately 19.85 GB model blob and had no observed loads in the 30-day audit. They are removed together through Ollama's supported model-removal command, never by manually deleting blob files. After removal, verify retained tags, blob references, disk recovery, and the LocalAI model files.

`llava:latest` is not part of this deletion pass. It remains a future candidate only after Qwen3.8 vision behavior and all vision consumers have been verified.

## Acceptance criteria

The migration is complete only when:

1. LocalAI survives restart and serves the verified API contract on port `11434`.
2. Required native and OpenAI consumers pass their smoke tests.
3. The shared GPU remains bounded to one active backend and does not regress batch workloads.
4. Ollama can be restored without rebuilding or redownloading retained models.
5. The approved `qwen2.5-coder` tags are removed and the recovered disk space is measured.
6. No unapproved model, manifest, consumer configuration, Open WebUI data, or unrelated repository file is changed.
