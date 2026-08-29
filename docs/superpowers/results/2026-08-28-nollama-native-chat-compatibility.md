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

---

# Addendum: drop-in metadata, keep_alive, and model management

**Image:** `sha256:3d2cee5f089392a4d4afaa3c3d7e47413acc1863d2e361a1102f583010f4d54f`
**Source commit:** unchanged, `f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e`
**Harness run id:** `20260828T224913Z`

Three gaps that stood between this service and an unnoticed substitution for
Ollama, in the order they affect clients.

## Metadata fidelity

`/api/tags` and `/api/ps` described every model with `size: 0`, a digest that
hashed only the model name, and `modified_at` set to the time of the call. A
client could not display a size, could not sort by age, and could never detect
that a model had changed, because the digest was constant for the life of the
name.

They now report the weights file's real size and modification time, with the
digest derived from the file identity so it moves when the file does:

~~~text
{"name":"qwen3.6:27b-8k","size":19095766304,
 "digest":"sha256:5e4b8577db99…","modified_at":"2026-08-27T19:39:13.461565721Z"}
~~~

The digest is deliberately not a content hash. Hashing a multi-gigabyte GGUF
on every listing would make `/api/tags` unusable, and change detection is the
use the digest actually serves.

`/api/version` reported `0.9.0` regardless of what this server implements, so
clients feature-gated away capabilities that are present. It is now an
operator knob, `LOCALAI_OLLAMA_VERSION`, defaulting to `0.32.12` — the version
of the production server being replaced, so the substitution is invisible to a
client fleet that already works against it.

## keep_alive

`keep_alive` appeared in no request schema and was read by nothing, so a
client asking the server to free the GPU was silently ignored.

Zero is now honored exactly: the model is unloaded once the response is fully
written, so freeing memory can never truncate what the client received. A
positive window is honored as "keep resident" rather than as a per-request
TTL, because this server has one idle policy for all models and cannot promise
to drop a model at exactly the requested moment. That limit is deliberate and
recorded here rather than papered over.

## Model management

`pull`, `push`, `create`, `copy`, `delete` and the blob routes were
unregistered, so they answered 404. A client reads 404 as the wrong server and
retries; it cannot distinguish a missing feature from a missing host.

They now answer 501 in the Ollama error shape, stating that the route is
understood and deliberately unavailable, so a client can disable the feature
and keep using what works. `HEAD /api/blobs/:digest` reports absence, which is
both true and the answer that stops an upload before it starts.

This server does not download or mutate models over the API by design: models
are provisioned by the operator.

## Ledger

| Gate | PASS | BLOCKED |
| --- | ---: | ---: |
| context | 0 | 12 |
| discovery | 8 | 1 |
| embeddings | 9 | 0 |
| errors | 3 | 0 |
| framing | 4 | 0 |
| generate | 9 | 2 |
| management | 7 | 0 |
| metadata | 5 | 0 |
| show | 6 | 0 |
| structured_json | 10 | 10 |
| structured_schema | 10 | 10 |
| survival | 3 | 0 |
| tools | 52 | 0 |
| vision | 6 | 0 |
| vision_negative | 3 | 0 |
| **total** | **135** | **35** |

`survival` is now complete: the `keep_alive: 0` row passes, having been
blocked in every previous run.

Every one of the 35 blocked rows is accounted for and none is unexplained:

- 22 — `gpt-oss:20b` with any JSON grammar, the backend crash documented
  above, on `/api/chat`, `/v1/chat/completions` and `/api/generate` alike;
- 12 — context qualification, blocked by design pending request-correlated
  evidence;
- 1 — the root discovery endpoint, a known harness-shape issue.

## A real bug the new gates caught

The `keep_alive` gate failed on its first run even though eviction worked —
the GPU returned to 1 MiB and the model was gone. `/api/tags` and `/api/ps`
built their entry slice with `var`, so an empty result marshalled as
`"models": null`. Ollama always sends an array, and a client iterating that
field without a null check breaks against an idle server.

That was an edge case before and is the common case now: `keep_alive: 0`
unloads the model as soon as the response is written, so the very next
`/api/ps` sees nothing loaded. Both endpoints now answer `{"models":[]}`.

Three faults in the new gates were fixed alongside it: `request()` issued
`DELETE` and `HEAD` probes as `POST`; the `modified_at` check used jq's
`fromdateiso8601`, which rejects the fractional seconds the server correctly
reports; and `/api/ps` gained the row asserting the list is an array.

## Isolation

~~~text
LISTEN 0 4096 0.0.0.0:11434  0.0.0.0:*
LISTEN 0 4096    [::]:11434     [::]:*

localai-compat removed
ollama-ollama-1 up=running restarts=0 image=ollama/ollama:0.32.12
{"version":"0.32.12"} models=10
GPU 1 MiB
/opt/ollama unchanged
~~~

## What still separates this from a full drop-in

- `gpt-oss:20b` cannot use JSON grammars at all — a backend blocker needing a
  grammar/llama.cpp trace, not a compatibility-patch fix;
- context qualification has no request-correlated evidence;
- `/api/generate` does not implement the `context` continuation array,
  `suffix`, or `template`;
- model transfer and mutation are answered, not served;
- a positive `keep_alive` window is retention, not a per-request TTL.

---

# Addendum: closing out the drop-in gap list

**Image:** `sha256:e61fbdd45a0525d50e51f9916cf0980017da26215c60a48a8790b326c8e1e9cc`
**Source commit:** unchanged, `f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e`
**Harness run id:** `20260828T235528Z`
**Ledger:** 139 PASS / 35 BLOCKED

## gpt-oss and grammars: a backend limit, established by elimination

Every constrained-output request to `gpt-oss:20b` fails. The cause was narrowed
on staging until one variable remained:

| probe | result |
| --- | --- |
| gpt-oss + trivial grammar `root ::= "OK"` | fails |
| gpt-oss + JSON mode, and + JSON schema | fails |
| gpt-oss + grammar, `reasoning_effort: none` | fails |
| gpt-oss + grammar, harmony jinja template disabled | fails |
| gpt-oss, no grammar | succeeds |
| qwen3.6:27b + the identical trivial grammar | succeeds |

It is not the schema, JSON mode, thinking, the harmony template, or the
protocol. The pinned llama.cpp backend cannot apply any GBNF grammar to this
model. `JSONBNF` is a fixed constant, so both models receive byte-identical
grammar text.

**There is no newer backend to move to.** The pinned digest
`cc8c4c4945715d…` is the only `linux/amd64` manifest under the current
`latest-gpu-nvidia-cuda-12-llama-cpp` tag, so this deployment already runs the
newest published build. The pin is unchanged and the limitation is live
upstream.

What was fixed is how the limit presents. Such a request previously ran a full
generation and returned `Unexpected error in RPC handling` after roughly ninety
seconds, naming nothing the client could change. A `grammar_supported` model
config field now lets an operator declare the limit, turning those requests
into an immediate refusal that names the feature to drop; and a constrained
request that does reach the backend and fail now says so while preserving the
backend's own message.

The gpt-oss YAMLs on the staging host were **not** changed. Declaring the flag
is an operator decision about live configuration.

## Context qualification cannot be closed here

The 12 blocked context rows demand request-correlated evidence of the context
a request actually received. That evidence does not exist and cannot be
produced from this side:

- `LoadModel` returns only success or failure;
- `Status` returns memory usage;
- `Reply` carries token counts, timings and chat deltas.

No RPC reports the allocated `n_ctx`, and `ContextSize` appears only in
`ModelOptions` — what LocalAI *asks for*, not what the backend allocated.
Producing this evidence requires a change inside the pinned backend image,
which this work deliberately does not modify. The rows stay blocked for a
documented reason rather than an open question.

## What was implemented

**`/api/pull`, served from the gallery.** Drives LocalAI's gallery installer
and reports progress in Ollama's shape, streaming NDJSON by default and
answering once for `stream:false`. It is opt-in behind
`LOCALAI_OLLAMA_ENABLE_PULL` and answers the same structured 501 as its
siblings until an operator sets it, because pulling writes multi-gigabyte
files to the model directory on a client's say-so. Anything other than an
explicit `true` leaves it refused. A request that cannot succeed — no model
name, or no gallery configured, which is this deployment's posture — is
rejected before anything is queued.

**A real `keep_alive` window.** A positive value now becomes that model's own
idle window via per-model timeouts in the watchdog, so a client asking for five
minutes gets five minutes instead of the server-wide default. A negative value
asks to keep the model indefinitely and is approximated by a window no idle
period reaches; the watchdog evicts on a window rather than supporting "never",
and that approximation is named in the code. A request stating no `keep_alive`
clears any window a previous request set, matching Ollama, so one client's
window cannot silently govern every later caller.

**`context`, `suffix` and `template` refused by name.** None is faked. `context`
could be round-tripped through tokenize and detokenize, but the token IDs would
not be the model's KV state and feeding them back would re-tokenize text rather
than restore anything — a plausible-looking fake, which is the failure this
work has been removing everywhere else. `suffix` needs model-specific
fill-in-middle tokens this server does not emit. `template` would return output
formatted differently than the client asked for. Each refusal names what to
change; upstream directs continuation to `/api/chat` anyway.

## Ledger

| Gate | PASS | BLOCKED |
| --- | ---: | ---: |
| context | 0 | 12 |
| discovery | 8 | 1 |
| embeddings | 9 | 0 |
| errors | 3 | 0 |
| framing | 4 | 0 |
| generate | 13 | 2 |
| management | 7 | 0 |
| metadata | 5 | 0 |
| show | 6 | 0 |
| structured_json | 10 | 10 |
| structured_schema | 10 | 10 |
| survival | 3 | 0 |
| tools | 52 | 0 |
| vision | 6 | 0 |
| vision_negative | 3 | 0 |
| **total** | **139** | **35** |

All 35 blocked rows are the two documented causes plus one known harness-shape
issue: 22 the gpt-oss grammar limit, 12 context qualification, 1 the root
discovery endpoint. Nothing is unexplained.

## Isolation

~~~text
LISTEN 0 4096 0.0.0.0:11434  0.0.0.0:*
LISTEN 0 4096    [::]:11434     [::]:*

localai-compat removed
production up=running restarts=0 image=ollama/ollama:0.32.12
{"version":"0.32.12"} models=10
GPU 1 MiB
/opt/ollama unchanged
~~~

Build detritus from this session's repeated builds was pruned on the host
(dangling images and 18.5 GB of buildx cache), leaving 67 GB free. No tagged
image, volume or running container was touched.

## Remaining, in full

- `gpt-oss:20b` cannot use grammars; needs an upstream backend fix, and this
  deployment already runs the newest published backend;
- context qualification needs the backend to report allocated `n_ctx`;
- `/api/pull` is implemented but unexercised here, because this deployment
  configures no gallery; `push`, `create`, `copy`, `delete` and blob uploads
  remain deliberately unserved;
- `context`, `suffix` and `template` on `/api/generate` are refused by design;
- the root discovery gate row asserts a JSON shape against an endpoint that
  returns plain text by design.

---

# Addendum: pulling from the Ollama registry

**Date:** 2026-08-29
**Image:** `sha256:5e500aa7fc6b83bce1692ab68bd04b8779a4523268429deeb3b07dd30f7877c7`
**Source commit:** unchanged, `f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e`
**Harness run id:** `20260829T050710Z`
**Ledger:** 139 PASS / 35 BLOCKED, zero resource-exhausted rows

## Correcting the previous entry

The `/api/pull` recorded in the previous addendum did not do what a client
needs. It passed the requested name to LocalAI's gallery installer, which
matches exactly (`gallery.go:252-266`) against its own element names. Clients
send `llama3.2:3b`; LocalAI galleries use ids like `llama-3.2-3b-instruct`.
Nothing a client asked for could ever have matched. The route was wired
correctly to the wrong catalogue.

## Pulling from the registry clients actually mean

`registry.ollama.ai` is a public Docker Registry v2 API. A model's manifest
lists a `application/vnd.ollama.image.model` layer carrying the GGUF, plus
small `params` and `projector` layers. `/api/pull` now fetches from it.

Verified end to end against the live registry, not a test double:

~~~text
POST /api/pull {"model":"llama3.2:1b","stream":true}
  {"status":"pulling manifest"}
  {"status":"pulling 74701a8c35f6","digest":"sha256:74701a8c…","total":1321082688}
  … {"completed":1321082688,"total":1321082688}
  {"status":"writing manifest"}
  {"status":"success"}

installed: library-llama3.2-1b.gguf   1321082688 bytes
/api/tags: {"name":"llama3.2:1b","size":1321082688,"digest":"sha256:8a8c9110…"}
/api/generate llama3.2:1b -> {"response":"OK","done_reason":"stop"}
~~~

The pulled model was removed afterwards; the staged set is back to four GGUFs.

**The template layer is deliberately not consumed.** It is a Go text/template
in Ollama's dialect and translating it into this server's template
configuration is lossy. Modern GGUFs embed their own chat template, which the
backend renders when `use_jinja` is set, so the weights carry the correct
template with no translation step.

**The synthesized configuration stays small on purpose.** Context size, thread
count and GPU offload are host decisions this server already derives from the
hardware at load time; writing guesses would override that tuning with values
chosen by whoever packaged the model.

**Downloads are staged and verified.** Content is written to a temporary file
while hashing and moved into place only once the digest matches the manifest,
so an interrupted or tampered download cannot leave something loadable. A disk
guard refuses a pull the models filesystem cannot take.

**Two switches, both defaulting to the safe side**, and both asserted by the
build test so neither drifts open unnoticed: `LOCALAI_OLLAMA_ENABLE_PULL`
leaves the route refused, and `LOCALAI_MODELS_MOUNT_MODE` leaves `/models`
read-only. Pull writes into `/models`, so enabling one without the other gives
a pull that fails after the download. `LOCALAI_OLLAMA_REGISTRY` points at a
mirror. This qualification ran in the default posture: pull refused, mount
read-only.

## A defect only the live registry exposed

The first real pull emitted **81,969** NDJSON progress lines for one 1.3 GB
model. The HTTP body arrives in reads far smaller than the copy buffer, and
progress was reported on every read. The test double served correct content
too promptly to expose it.

Progress is now reported at most every 250ms. The same pull emits **71** lines
and the final one still reaches `total` exactly:

~~~text
{"completed":1321082688,"total":1321082688}
~~~

## Ledger

| Gate | PASS | BLOCKED |
| --- | ---: | ---: |
| context | 0 | 12 |
| discovery | 8 | 1 |
| embeddings | 9 | 0 |
| errors | 3 | 0 |
| framing | 4 | 0 |
| generate | 13 | 2 |
| management | 7 | 0 |
| metadata | 5 | 0 |
| show | 6 | 0 |
| structured_json | 10 | 10 |
| structured_schema | 10 | 10 |
| survival | 3 | 0 |
| tools | 52 | 0 |
| vision | 6 | 0 |
| vision_negative | 3 | 0 |
| **total** | **139** | **35** |

All 35 blocked rows are the two documented causes plus the known harness-shape
issue: 22 the gpt-oss grammar limit, 12 context qualification, 1 the root
discovery endpoint. Nothing unexplained, and no resource-exhausted rows.

## Note on GPU contention

An earlier attempt at this run reported 109 blocked. The card was holding
production Ollama with a model loaded plus two other workloads, leaving the
staging container almost no VRAM. The cooldown classifier added earlier did its
job: 88 rows read as `resource_exhausted` rather than as fabricated contract
failures, so the cause was legible immediately.

The qualifying run above was taken with the card clear. A TTS container holding
5.4 GB was stopped for the duration with the operator's approval and restarted
afterwards; it came back running with its `unless-stopped` policy intact and a
restart count of zero.

## Isolation

~~~text
LISTEN 0 4096 0.0.0.0:11434  0.0.0.0:*
LISTEN 0 4096    [::]:11434     [::]:*

localai-compat removed
production up=running restarts=0 image=ollama/ollama:0.32.12
{"version":"0.32.12"} models=10
chatterbox-tts status=running restartPolicy=unless-stopped restarts=0
staged models: 4 GGUFs, unchanged
~~~
