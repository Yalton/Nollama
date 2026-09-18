# Nollama Client Fidelity Defects

**Date:** 2026-09-18
**Staging image:** `sha256:94fa956da86ae75b6d209c4bcbe0534fad4b4d6d8c082d26b406ec4a17fa38d4`
**Previous image (rollback):** `localai-compat:rollback-20260830` = `sha256:811998eb…`
**Endpoint:** `192.168.50.210:11435`. Production Ollama on 11434 was read-only probed and not changed.

The 152/22 ledger described a service that was correct for a client that sends
`Content-Type: application/json`, uses exactly the configured model names, and
checks only that an error body *has* an `error` key. The harness is such a
client. Real clients are not, and five defects sat in that gap. Four of them
produced wrong behaviour with no error at all.

## Defects and root causes

| # | Symptom | Root cause |
| --- | --- | --- |
| 1 | `POST /api/chat` without a JSON Content-Type answered as the *resident* model, streaming, ignoring `model` and `stream:false`. `/api/show` and `/api/embed` answered 400. | echo's binder chooses a decoder from the header. A JSON body sent as `application/x-www-form-urlencoded` (the `curl -d` default) binds to nothing; the shared middleware then substitutes the first available model. Ollama decodes JSON unconditionally. |
| 2 | `deepseek-v4-flash:latest` and `nemotron-3.5-lightning:latest` were advertised by `/api/tags` and rejected by `/api/chat` with 404. | `/api/tags` and `/api/ps` append `:latest` to untagged configuration names. `/api/show` had a resolver that undoes this; the inference routes go through LocalAI's shared middleware, which does not. |
| 3 | Unknown model returned `{"error":{"code":404,"message":…,"type":…}}`. | The same shared middleware answers in OpenAI's dialect. Ollama's `error` is a string, and clients render it as one. |
| 4 | `nemotron-3.5-lightning-30b-a3b-q4_0.gguf.part:latest` listed as a model. | LocalAI lists any loose file in the model directory. The file is a 2.3 GB fragment of an 18.9 GB download. |
| 5 | `/api/show` reported `family: llama-cpp`, two `model_info` keys, empty `parameters`; `/api/tags` had no `context_length` or `embedding_length`. | Details were derived from the backend name and the filename only. The GGUF header was never read. |

## Fix

One native middleware, `ResolveRequestedModel`, now runs ahead of the shared
one on `/api/chat`, `/api/generate`, `/api/embed` and `/api/embeddings`. It
decodes the body as JSON whatever the header says, refuses a missing body or
model with Ollama's string error, resolves the `:latest` spelling by the rule
`/api/show` already used, and answers an unknown model with Ollama's 404. The
client's own spelling is restored after configuration lookup so responses echo
what was asked for. `/api/show` and `/api/pull` accept any Content-Type.

Listing routes now read the GGUF header (mmap, large arrays skipped, cached by
path, size and mtime) for architecture, parameter count, quantization,
embedding length and the scalar `model_info` keys. Unfinished downloads are
left out of `/api/tags`.

`context_length` is reported as **min(trained, configured `context_size`)**,
not the trained maximum Ollama reports. The configured size is a hard ceiling
here (`applyOllamaOptions` clamps a larger `num_ctx` down, upstream's guard
against issue #11022), so advertising the trained maximum would invite clients
to fill a window that is then silently truncated.

## Live verification on the new image

| Probe | Before | After |
| --- | --- | --- |
| chat, no Content-Type, `llama3.2:3b`, `stream:false` | streamed as `gpt-oss:20b-32k` | one object, `model: llama3.2:3b`, `done: true` |
| embed, no Content-Type | `input is required` | 1024-dim vector |
| show, `model` key, no Content-Type | `name is required` | `qwen35`, 26.9B, 36 `model_info` keys, 7 parameters |
| every `/api/tags` name on show and on the inference resolver | 2 of 21 rejected | 20 of 20 resolve |
| unknown model | OpenAI error object | `{"error":"model 'nope:latest' not found"}` 404 |
| no model / malformed JSON | served a default / echo error shape | 400 with string error |
| `.part` entries in `/api/tags` | 1 | 0 |

Patch gate: `test-chat-patch.sh` PASS from a fresh checkout (15 new specs).
Harness: new `client_fidelity` gate, seven rows, with self-test fixtures that
prove an OpenAI error object and a `.part` listing are rejected.

## Full ledger: two contended runs, then a clean one

Both full runs collided with a production client (`192.168.50.154`, Nemotron
through `/v1/chat/completions` on 11434) on the shared 24 GB card.

| Run | Start (UTC) | PASS | BLOCKED | Blocks beyond the 22 known gpt-oss rows |
| --- | --- | --- | --- | --- |
| 1 | ~08:10 | 125 | 56 | 21 `qwen3.6:27b` rows `cudaMalloc failed: out of memory`; 12 context rows from a harness defect |
| 2 | 09:21 | 131 | 50 | 27 `qwen3.6:27b` rows, all after production retook the card at 10:05 |

The 12 context rows in run 1 were the harness, not the server: `/api/show` now
keys the context length by architecture (`qwen35.context_length`), as Ollama
does, and `assert_context_alias_config` still read `general.context_length`. It
now accepts either, and run 2 passed all six gpt-oss tier rows. The same
`qwen3.6:27b` that failed late in run 2 passed every structured-output row
earlier in it, so nothing here indicates a regression from the patch. Six of
the seven `client_fidelity` rows passed in both runs; the seventh loads
`qwen3.6:27b` and was one of the out-of-memory rows.

**The runs harmed production.** Waiting for an idle card was not sufficient:
the card was idle only between the client's bursts, and each run then held it
for about fifty minutes. Production logged 86 HTTP 500s for that client (23 in
the 08:00 hour, 58 in 09:00, 5 in 10:00; none before), most timing out at
exactly 15 minutes. A full run needs the card reserved, not merely observed
idle. Note the client sends `keep_alive: -1`, so production holds 18.5 GB
indefinitely once it has been called; an idle check will never pass by waiting.

### Run 3, on a reserved card: 159 PASS / 22 BLOCKED

The production client (the OpenHands bot on `192.168.50.154`) was stopped with
the operator's permission, production's pinned model unloaded, and the card
confirmed empty at 787 MiB before starting. Production logged no inference
request between 18:02:47 and 18:52:10 UTC; the bot was restarted afterwards.

| | Previous ledger (2026-08-30) | This image |
| --- | --- | --- |
| PASS | 152 | **159** |
| BLOCKED | 22 | **22** |
| `resource_exhausted` | 0 | 0 |

The seven additional passes are the seven new `client_fidelity` rows. All 22
blocks are the documented gpt-oss grammar limitation (issue #1): 20
`structured_*` rows and the `json`/`schema` rows of `/api/generate`. No row
that passed on 2026-08-30 fails now, so the change to the shared request path
and the 32768 ceiling on `gpt-oss:20b` are both qualified.

Ledger: `2026-09-18-feature-gates-client-fidelity.tsv`
(`32865dc88673051a7aa0789400b3e01e52c9d8dc097ffbfc7f9be971751980a0`), produced by
`feature-gates.sh` `0753928624b9c0dfe4928d3218ecb088e8ce98b2a5c1a21593acc7af95bd85a3`.

## Production name parity

All 13 production names now exist on staging, load, and generate.

| Name | Source | Result |
| --- | --- | --- |
| `nemotron-lightning:128k` | production blob `sha256-61f87e75…`, symlinked; `num_ctx` 131072 and stop words from its params layer | 201 tok/s, 20.1 of 24.5 GB at 128K, fully resident |
| `hf.co/ggml-org/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-GGUF:Q4_0` | same blob, 32768 | 200 tok/s |
| `nemotron-3.5-lightning` | repointed from the 2.3 GB `.part` to the same blob | 199 tok/s |
| `muse-glimmer:latest` | weights and projector symlinked; sampler values from its params layer | 47 tok/s, thinking intact |

These configurations live on the GPU box only, like the other symlinked models.

## Context ceilings

`gpt-oss:20b` was raised from 8192 to 32768: it is the same weights and options
as the `-32k` alias that passed 12/12 needle recall. `qwen3.6:27b` stays at
8192, because unlike its `-32k` alias it loads the vision projector on the GPU
and its fit at 32768 has not been measured. The other base names are also 8192
and unmeasured.

**Superseded the same day:** this section originally said production's default
was 4096. Production's log shows a VRAM-derived default of 32768 on this card,
so the 8192 ceilings were a regression. They were measured and raised in
`2026-09-18-nollama-context-and-gpt-oss.md`.

## Still open

| Item | Nature |
| --- | --- |
| stale `nemotron-3.5-lightning-30b-a3b-q4_0.gguf.part` (2.3 GB) in the model directory | unreferenced and hidden from `/api/tags`; left for the operator to delete |
| `qwen3-vl:latest` listed but unloadable | issue #2, unchanged |
| gpt-oss with any grammar | issue #1, unchanged |
| per-model context ceilings above 8192 | needs a VRAM fit measurement per model |
