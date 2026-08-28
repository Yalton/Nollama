# Nollama Native Chat Compatibility Handoff

**Date:** 2026-08-27  
**Status:** Investigation complete; implementation intentionally not started  
**Next action:** Resume from the approved design and implementation plan in a fresh chat

## User goal

Build Nollama as a Dockerized, Ollama-compatible local inference service so
existing programs can keep using the Ollama connection and routes. The eventual
candidate should be able to replace the current service on port 11434 without
client changes for the verified API surface.

The user also wants newer generation models retained (Qwen3.8/Qwen3.6 and
GPT-OSS), embedding models retained, and obsolete model stragglers cleaned up
only through an explicitly approved, reversible process. No model cleanup or
production cutover is part of the current Nollama implementation slice.

## Safety state at handoff

Production is healthy and unchanged on 192.168.50.210:

- Container: ollama-ollama-1
- Image: ollama/ollama:0.32.12
- API: /api/version reports 0.32.12
- Host port: 11434, bound on IPv4 and IPv6
- The compatibility container is stopped and removed
- No listener remains on port 11435
- The temporary SSH tunnel was stopped
- /opt/ollama was not modified
- No port cutover occurred

The last remote verification returned:

~~~text
ollama-ollama-1 ollama/ollama:0.32.12
LISTEN 0 4096 0.0.0.0:11434
LISTEN 0 4096 [::]:11434
{"version":"0.32.12"}
~~~

Do not use destructive Git commands. The monorepo contains unrelated user
changes; preserve them.

## Repository state

Repository root:

~~~text
/data/fast/Projects/Tech
~~~

Project directory:

~~~text
/data/fast/Projects/Tech/AI/LocalModelTest
~~~

The design and plan were committed on master:

~~~text
2dc54e4 docs(nollama): add native chat design plan
~~~

The repository is currently on master, not an isolated worktree. Before code
implementation, create an isolated worktree. The project-local .worktrees
directory was not ignored when checked. Follow the worktree skill: inspect the
root .gitignore, add .worktrees/ if appropriate, commit only that ignore
change, then create a branch/worktree such as:

~~~bash
cd /data/fast/Projects/Tech
git check-ignore -v .worktrees
git worktree add .worktrees/nollama-native-chat -b nollama/native-chat
~~~

Do not copy or reset the existing dirty workspace into the worktree.

## Read these first in the next chat

1. This handoff document:
   docs/superpowers/handoffs/2026-08-27-nollama-native-chat.md
2. Approved design:
   docs/superpowers/specs/2026-08-27-nollama-design.md
3. Implementation plan:
   docs/superpowers/plans/2026-08-27-nollama-native-chat-compatibility.md
4. Existing baseline result:
   docs/superpowers/results/2026-08-27-ollama-compatibility-feature-gates.md
5. Current compatibility patch:
   deploy/localai/compat/patches/localai-v4.9.0-ollama-compat.patch
6. Staging files:
   deploy/localai/compat/docker-compose.yml
   deploy/localai/compat/build-patched-image.sh
   deploy/localai/compat/start-compat.sh
   deploy/localai/compat/feature-gates.sh

## Existing staging artifacts

Remote host: 192.168.50.210, user yalt  
Remote project: /home/yalt/Documents/Docker/LocalAI

Compatibility image:

~~~text
Tag: localai-compat:v4.9.0-ollama-compat
Image ID: sha256:d0651bce76242ee9b130f892cf2242117fa46a778aaea8b0e3e8e0add804779e
Source commit: f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e
Version output: v4.9.0-compat
~~~

Pinned runtime/backend identities:

~~~text
LocalAI runtime:
localai/localai:latest-gpu-nvidia-cuda-12@sha256:9556112a2efe16511cac2832a3f9b3a14c5fae276b65d6bdea10957986c11

llama.cpp backend:
oci://quay.io/go-skynet/local-ai-backends:latest-gpu-nvidia-cuda-12-llama-cpp@sha256:cc8c4c4945715d6d70f172a217691f973c2eabd81140476d992c047a418cfad8
~~~

Staged paths:

~~~text
/opt/localai/compat-models
/opt/localai/compat-data
/opt/localai/compat-configuration
/opt/localai/backends
~~~

The staged model aliases include Qwen3.6-27B, GPT-OSS-20B, and
mxbai-embed-large, with context variants. The compatibility service is
configured for one active backend and one request slot because the RTX 4090 is
shared with other workloads.

## Baseline feature evidence

The existing 123-row feature run was deliberately fail-closed:

~~~text
Gate              PASS  BLOCKED
context              0       12
discovery            8        1
embeddings           9        0
errors               3        0
framing              4        0
show                 6        0
structured_json     10       10
structured_schema    0       20
survival             1        2
tools               20       10
vision               3        3
vision_negative      0        1
total               64       59
~~~

The result is a staging baseline, not a cutover approval.

Observed protocol failures:

- Native Qwen tools returned plain text such as a Python-style function call
  instead of message.tool_calls.
- Native GPT-OSS tool requests returned an empty assistant message after
  backend retries.
- Native structured schema requests ignored format and returned prose.
- Native Qwen vision requests failed with Invalid uri-encoded base64 value.
- OpenAI vision passed for Qwen, localizing vision trouble to the native path.
- OpenAI tools passed the existing tests.
- Native JSON mode was not proof of constraint enforcement; prompt compliance
  can look like a JSON pass.
- Structured schema was blocked for both protocols and needs a separate
  mapping/grammar/backend trace.
- keep_alive:0 did not implement request-specific eviction.
- Stop behavior was not yet deterministic enough to call complete.
- Context gates correctly remained blocked because no request-correlated
  effective-context/allocation evidence existed.
- The root discovery block was a harness-shape bug: the root endpoint returns
  plain text by design.
- GPT-OSS image rejection was classified correctly but used the wrong HTTP
  status class.

## Root cause and architecture decision

The read-only planner (Sol/Banach) confirmed the main root cause:

LocalAI v4.9.0 native /api/chat builds an OpenAI request from model, messages,
stream, cancellation, and scalar options, but drops native tools and format.
Its non-streaming callback captures only raw text and discards the canonical
choices/tool calls. Its image conversion also differs from the passing OpenAI
middleware path.

The approved architecture is:

~~~text
Ollama HTTP request
        |
        v
native request translator
        |
        v
shared in-process chat engine
(grammar, tools, images, inference, canonical choices)
        |
        +--> Ollama JSON/NDJSON serializer
        |
        +--> OpenAI JSON/SSE serializer
~~~

Do not solve this by making /api/chat call the OpenAI HTTP endpoint over
localhost. That creates an unnecessary network boundary and makes streaming,
cancellation, and request state fragile. Do not duplicate the OpenAI tool and
grammar parser in the Ollama handler.

The first implementation should add a reusable OpenAI-package seam with these
interfaces, as specified in the plan:

~~~go
type ChatExecution struct {
	Choices    []schema.Choice
	Usage      backend.TokenUsage
	ChatDeltas []*pb.ChatDelta
}

type ChatEngine struct {
	ModelConfigLoader *config.ModelConfigLoader
	ModelLoader       *model.ModelLoader
	Evaluator         *templates.Evaluator
	ApplicationConfig *config.ApplicationConfig
}

func (e *ChatEngine) Prepare(
	req *schema.OpenAIRequest,
	cfg *config.ModelConfig,
) (prompt string, funcs functions.Functions, useFunctions bool, err error)

func (e *ChatEngine) Execute(
	req *schema.OpenAIRequest,
	cfg *config.ModelConfig,
	prompt string,
	funcs functions.Functions,
	useFunctions bool,
	onToken func(string, backend.TokenUsage) bool,
) (ChatExecution, error)
~~~

The native translator should provide:

~~~go
func translateOllamaChatRequest(input *schema.OllamaChatRequest) (*schema.OpenAIRequest, error)
func ollamaMessagesToOpenAI(messages []schema.OllamaMessage) ([]schema.Message, error)
func ollamaFormatToOpenAI(format any) (any, error)
func choiceToOllamaMessage(choice schema.Choice) (schema.OllamaMessage, error)
~~~

Native image values must stay raw base64 after one normalization. The current
compatibility patch wraps raw native base64 in a data URI; the canonical
ComputeChoices path expects raw base64 and rejects that form.

## Implementation scope for the next chat

Implement only the first slice from the plan:

1. Add a clean patch test driver that clones LocalAI v4.9.0, verifies the exact
   source commit, applies the compatibility patch, and runs focused Go tests.
2. Add pure native request translation tests and implementation for tools,
   tool-result messages, format JSON/schema, think metadata, generation
   options, and raw image normalization.
3. Extract and test the canonical in-process chat preparation/execution seam.
4. Route native non-streaming and streaming chat through that seam, preserving
   Ollama JSON/NDJSON framing and structured tool calls.
5. Add shared modality preflight so GPT-OSS image requests return a structured
   4xx while Qwen vision reaches the backend.
6. Strengthen black-box gates with streaming tool probes and discriminating
   enum/const schema constraints.
7. Build and test only on staging port 11435, record a redacted result, stop the
   staging container, and verify production isolation.
8. Send the final patch to Terra for read-only review before declaring this
   slice complete.

Explicitly defer to a later plan:

- keep_alive lifecycle and real model eviction;
- request-correlated context telemetry and 8K/10K/32K qualification;
- Ollama model-management routes;
- model cleanup;
- any port 11434 cutover;
- public image/repository release packaging beyond documenting the current
  compatibility surface.

## Suggested first commands

After creating the worktree:

~~~bash
cd /data/fast/Projects/Tech/AI/LocalModelTest
git status --short --untracked-files=all
sed -n '1,260p' docs/superpowers/plans/2026-08-27-nollama-native-chat-compatibility.md
bash -n deploy/localai/compat/build-patched-image.sh
bash -n deploy/localai/compat/start-compat.sh
bash -n deploy/localai/compat/feature-gates.sh
~~~

The plan's first implementation deliverable is
deploy/localai/compat/test-chat-patch.sh. It does not exist yet.

Keep every upstream source change inside the unified compatibility patch.
After each non-trivial implementation segment, run the clean source compile
test and focused Go tests. Once code is changed, Terra must review the diff;
do not run an editing agent concurrently with that reviewer.

## Resume criteria

The next chat should not claim Nollama is a final Ollama replacement. The
correct outcome for this slice is either:

- native tools, structured output, Qwen vision, streaming, and modality errors
  pass while existing gates remain green; or
- one or more of those behaviors has a reproducible backend/runtime blocker
  recorded in a redacted result artifact.

Either outcome must leave production Ollama on port 11434 healthy and the
staging service stopped.

