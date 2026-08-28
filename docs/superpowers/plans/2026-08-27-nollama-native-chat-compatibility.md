# Nollama Native Chat Compatibility Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Route Ollama-native chat requests through the same in-process LocalAI chat semantics used by OpenAI requests, preserving tools, structured output, images, streaming, and error contracts.

**Architecture:** Extend the pinned LocalAI compatibility patch with a pure Ollama-to-canonical-request translator, a reusable OpenAI-package chat preparation/execution seam, and native Ollama serializers. The native handler will never call the OpenAI HTTP endpoint or duplicate backend inference; it will translate into the shared engine and serialize the engine's protocol-neutral choices/events back to Ollama NDJSON.

**Tech Stack:** Go 1.x, Echo v4, Ginkgo/Gomega, LocalAI v4.9.0, llama.cpp CUDA backend, Bash, curl, jq, Docker Compose.

**Spec:** `docs/superpowers/specs/2026-08-27-nollama-design.md`

## Global Constraints

- Build only from LocalAI source commit `f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e`.
- Keep the existing embedding and tagged `/api/show` patch behavior passing.
- Keep production Ollama on `192.168.50.210:11434` unchanged; qualify only on loopback port `11435`.
- Preserve the one-active-backend and one-request-slot GPU policy.
- Use `/opt/localai/compat-models` as the only staged model root; do not modify `/opt/ollama`.
- Do not implement lifecycle eviction, context telemetry, model management, or port cutover in this slice.
- Native image payloads are normalized to raw base64 exactly once; OpenAI image handling remains unchanged.
- A tool call is valid only when its name and JSON arguments are structured in the response; model-emitted tool text is not a pass.
- Tests must not persist prompts, images, generated content, authorization headers, or full response bodies.
- Every patch change must be represented in `deploy/localai/compat/patches/localai-v4.9.0-ollama-compat.patch`; the repository does not vendor the upstream LocalAI tree.

---

## File map

The implementation repository stores a unified patch, so the paths below refer
to files created or modified inside the clean LocalAI v4.9.0 checkout when the
patch is applied.

Repository files:

- Create `deploy/localai/compat/test-chat-patch.sh`: clone the pinned source,
  apply the complete compatibility patch, run focused Go tests, and remove
  the temporary checkout.
- Modify `deploy/localai/compat/patches/localai-v4.9.0-ollama-compat.patch`:
  carry all upstream source and test changes below.
- Modify `deploy/localai/compat/feature-gates.sh`: validate native tool-call
  streaming, constrained schema fields, and native unsupported-modality errors.
- Create `docs/superpowers/results/2026-08-28-nollama-native-chat-compatibility.md`
  after staging verification; retain the existing baseline ledger unchanged.

Patched LocalAI files:

- Create `core/http/endpoints/ollama/chat_translate.go`: pure native request
  translation and choice/message serialization.
- Create `core/http/endpoints/ollama/chat_translate_test.go`: translator and
  serializer contract tests with no model load.
- Modify `core/http/endpoints/ollama/chat.go`: call the shared engine and emit
  Ollama non-streaming and NDJSON responses.
- Modify `core/http/endpoints/ollama/helpers.go`: retain only generic Ollama
  response helpers; remove the lossy image conversion from the chat path.
- Modify `core/schema/ollama.go`: represent native `think`, native
  `thinking`, tool-result metadata, and the Ollama tool-call wire shape needed
  for round trips.
- Create `core/http/endpoints/openai/chat_engine.go`: shared in-process chat
  preparation, grammar setup, inference invocation, and choice finalization.
- Create `core/http/endpoints/openai/chat_engine_test.go`: canonical engine
  format, tool, and choice tests.
- Modify `core/http/endpoints/openai/chat.go` and
  `core/http/endpoints/openai/chat_stream_workers.go`: use the shared seam for
  common preparation/inference while retaining OpenAI HTTP serialization and
  MCP behavior.
- Create `core/http/endpoints/ollama/chat_wire_test.go`: native response and
  error serializer tests using Echo recorders and no model load.

## Interfaces

The canonical seam has these exact responsibilities and names:

~~~go
type ChatExecution struct {
	Choices    []schema.Choice
	Usage      backend.TokenUsage
	ChatDeltas []*pb.ChatDelta
}

type UnsupportedModalityError struct {
	Model    string
	Modality string
}

func (e *UnsupportedModalityError) Error() string {
	return fmt.Sprintf("unsupported modality %q for model %q", e.Modality, e.Model)
}

func IsUnsupportedModalityError(err error) bool {
	var target *UnsupportedModalityError
	return errors.As(err, &target)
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

The native translator has these exact pure helpers:

~~~go
func translateOllamaChatRequest(input *schema.OllamaChatRequest) (*schema.OpenAIRequest, error)
func ollamaMessagesToOpenAI(messages []schema.OllamaMessage) ([]schema.Message, error)
func ollamaFormatToOpenAI(format any) (any, error)
func choiceToOllamaMessage(choice schema.Choice) (schema.OllamaMessage, error)
~~~

`Prepare` owns response-format grammar setup, modality preflight, and the
shared function list. `Execute` owns `ComputeChoices`, autoparser/tool-call
finalization, reasoning separation, usage, and backend errors. HTTP handlers
own only request binding, protocol framing, and protocol-specific
serialization.

## Task 1: Add a clean patch test driver

**Files:**

- Create: `deploy/localai/compat/test-chat-patch.sh`
- Test: the script itself and the existing LocalAI focused packages

- [ ] **Step 1: Write the failing test driver.** Create a strict Bash script
  that clones the exact source ref into a `mktemp -d` directory, verifies the
  resulting commit, applies `patches/localai-v4.9.0-ollama-compat.patch`, and
  runs the focused packages:

~~~bash
#!/usr/bin/env bash
set -euo pipefail

readonly SOURCE_REF="v4.9.0"
readonly SOURCE_COMMIT="f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e"
readonly SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
source_dir="$(mktemp -d)"
trap 'rm -rf "$source_dir"' EXIT

git clone --branch "$SOURCE_REF" --depth 1 https://github.com/mudler/LocalAI.git "$source_dir"
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$SOURCE_COMMIT" ]]
git -C "$source_dir" apply --check "$SCRIPT_DIR/patches/localai-v4.9.0-ollama-compat.patch"
git -C "$source_dir" apply "$SCRIPT_DIR/patches/localai-v4.9.0-ollama-compat.patch"
git -C "$source_dir" diff --check
(cd "$source_dir" && go test ./core/http/endpoints/ollama ./core/http/endpoints/openai)
~~~

- [ ] **Step 2: Run the driver before new behavior exists.** Run:
  `bash deploy/localai/compat/test-chat-patch.sh`

  Expected: the current embedding/show tests pass and the command exits
  non-zero only if the clean checkout cannot compile the existing patch. This
  establishes the repeatable test boundary before adding native chat code.

- [ ] **Step 3: Check the script and patch syntax.** Run:

~~~bash
bash -n deploy/localai/compat/test-chat-patch.sh
git diff --check -- deploy/localai/compat/test-chat-patch.sh deploy/localai/compat/patches/localai-v4.9.0-ollama-compat.patch
~~~

- [ ] **Step 4: Commit the test boundary.** Run:

~~~bash
git add AI/LocalModelTest/deploy/localai/compat/test-chat-patch.sh
git commit -m "test(localai): add clean chat patch runner"
~~~

## Task 2: Add and test native request translation

**Files:**

- Create inside patch: `core/http/endpoints/ollama/chat_translate.go`
- Create inside patch: `core/http/endpoints/ollama/chat_translate_test.go`
- Modify inside patch: `core/schema/ollama.go`
- Modify inside patch: `core/http/endpoints/ollama/helpers.go`

**Interfaces:**

- Consumes: `schema.OllamaChatRequest`, `schema.OllamaMessage`, and native
  `tools`, `format`, `images`, `think`, and tool-result JSON.
- Produces: `schema.OpenAIRequest` with `Messages`, `Tools`, `Functions`,
  `ResponseFormat`, `Seed`, generation options, raw `StringImages`, and
  request metadata for thinking.

- [ ] **Step 1: Write translator tests first.** Add Ginkgo tests covering the
  exact wire cases:

~~~go
It("maps tools, format, thinking, options, and raw images", func() {
	input := &schema.OllamaChatRequest{
		Model: "qwen3.6:27b",
		Think: ptr(false),
		Format: map[string]any{
			"type": "object",
			"properties": map[string]any{"answer": map[string]any{"enum": []any{"OK"}}},
			"required": []any{"answer"},
		},
		Options: &schema.OllamaOptions{Seed: ptr(7), NumPredict: ptr(32)},
		Messages: []schema.OllamaMessage{{
			Role: "user", Content: "inspect this", Images: []string{"AQI="},
		}},
		Tools: []any{{"type": "function", "function": map[string]any{
			"name": "get_weather",
			"parameters": map[string]any{"type": "object"},
		}}},
	}

	request, err := translateOllamaChatRequest(input)
	Expect(err).NotTo(HaveOccurred())
	Expect(request.Model).To(Equal("qwen3.6:27b"))
	Expect(request.Messages[0].StringImages).To(Equal([]string{"AQI="}))
	Expect(request.Seed).To(HaveValue(Equal(7)))
	Expect(request.Metadata).To(HaveKeyWithValue("enable_thinking", "false"))
	Expect(request.Functions).To(HaveLen(1))
	Expect(request.ResponseFormat).To(MatchAllKeys(Keys{
		"type": Equal("json_schema"), "json_schema": Not(BeNil()),
	}))
})

It("round-trips native tool messages and rejects malformed format", func() {
	toolMessage := schema.OllamaMessage{
		Role: "assistant",
		ToolCalls: []any{map[string]any{
			"function": map[string]any{"name": "get_weather", "arguments": map[string]any{"city": "Madison"}},
		}},
	}
	messages, err := ollamaMessagesToOpenAI([]schema.OllamaMessage{toolMessage})
	Expect(err).NotTo(HaveOccurred())
	Expect(messages[0].ToolCalls[0].FunctionCall.Name).To(Equal("get_weather"))
	Expect(messages[0].ToolCalls[0].FunctionCall.Arguments).To(MatchJSON(`{"city":"Madison"}`))
	_, err = ollamaFormatToOpenAI(42)
	Expect(err).To(MatchError(ContainSubstring("format")))
})
~~~

  Use a small local `ptr` helper in the test file so the test does not add a
  dependency. Add cases for raw base64, `data:image/...;base64,` stripping,
  empty tool arguments, invalid tool JSON, and `format: "json"`.

- [ ] **Step 2: Run the focused tests to verify the expected failure.** Run:

~~~bash
bash deploy/localai/compat/test-chat-patch.sh
~~~

  Expected: compile failure naming the missing translator or schema fields.

- [ ] **Step 3: Implement the minimal translator.** Add `Think *bool` to
  `OllamaChatRequest`, add native response/request fields (`Thinking`, `Name`,
  and `ToolCallID`) to `OllamaMessage`, and implement the four helpers with
  these rules:

  1. Marshal native `Tools` into `[]functions.Tool`, copy them to
     `OpenAIRequest.Tools`, and append each `Function` to
     `OpenAIRequest.Functions`.
  2. Preserve raw native image strings in `Message.StringImages`; strip a
     `data:*;base64,` prefix once with the existing utility, and never wrap a
     raw value in a second data URI.
  3. Map `format: "json"` to `{"type":"json_object"}`. Map a schema object
     to `{"type":"json_schema","json_schema":{"name":"nollama_response","strict":true,"schema":<object>}}`.
  4. Map `think:false` and `think:true` to
     `Metadata["enable_thinking"]` with string values `false` and `true`;
     leave metadata absent when `think` is omitted.
  5. Copy `Temperature`, `TopP`, `TopK`, `RepeatPenalty`,
     `RepeatLastN`, `NumPredict`, `Seed`, and `Stop` into the canonical
     request.
  6. Convert tool-call arguments from an object to its compact JSON string;
     reject invalid argument types instead of emitting text fallback.

- [ ] **Step 4: Run translator tests to verify the implementation.** Run:

~~~bash
bash deploy/localai/compat/test-chat-patch.sh
~~~

  Expected: the new translator tests and the existing Ollama/OpenAI package
  tests pass.

- [ ] **Step 5: Commit the translator.** Run:

~~~bash
git add AI/LocalModelTest/deploy/localai/compat/patches/localai-v4.9.0-ollama-compat.patch
git commit -m "feat(localai): translate native chat requests"
~~~

## Task 3: Extract the canonical in-process chat seam

**Files:**

- Create inside patch: `core/http/endpoints/openai/chat_engine.go`
- Create inside patch: `core/http/endpoints/openai/chat_engine_test.go`
- Modify inside patch: `core/http/endpoints/openai/chat.go`
- Modify inside patch: `core/http/endpoints/openai/chat_stream_workers.go`

**Interfaces:**

- Consumes: translated or native-independent `schema.OpenAIRequest`, model
  config, evaluator, loader, and the existing `ComputeChoices` function.
- Produces: `ChatExecution` with canonical choices, token usage, and chat
  deltas; the existing OpenAI response serializers consume it unchanged.

- [ ] **Step 1: Write pure preparation and choice-finalization tests.** Cover
  JSON-object grammar, schema grammar with an `enum`, tool-call extraction
  from `ChatDeltas`, and fallback extraction from a JSON tool-call string.
  Assert that a tool call is a `schema.ToolCall` with JSON arguments and is
  never left in `Message.Content` as `<function=...>` text.

- [ ] **Step 2: Run the new tests before implementation.** Run:

~~~bash
bash deploy/localai/compat/test-chat-patch.sh
~~~

  Expected: compile failure for the missing `ChatEngine` seam and its test
  fixtures.

- [ ] **Step 3: Implement `ChatEngine.Prepare`.** Move the response-format
  mapping and grammar setup currently in `openai.ChatEndpoint` into
  `Prepare`, preserve the existing `functions.Functions` and
  `config.ShouldUseFunctions()` rules, and call
  `e.Evaluator.TemplateMessages` with the same function list and boolean used
  by the current OpenAI path. Copy request metadata into
  `cfg.RequestMetadata` and apply `req.ReasoningEffort` before templating.
  Inspect every message's `StringImages` before templating; return a typed
  `UnsupportedModalityError` when images are present and
  `cfg.VisionSupported()` is false, so both HTTP protocols can emit a 400.

- [ ] **Step 4: Implement `ChatEngine.Execute`.** Call `ComputeChoices` once
  with the supplied token callback, then reuse the existing autoparser and
  function parsing helpers to produce canonical choices. Preserve the current
  retry behavior for empty responses, max-token `length`, reasoning-only
  responses, and C++ `ChatDeltas`. Return backend errors unchanged so each
  protocol can select its HTTP error serializer.

- [ ] **Step 5: Replace direct common-path calls.** Update the OpenAI handler's
  non-MCP preparation and worker calls to use `ChatEngine.Prepare` and
  `ChatEngine.Execute`; thread the same `*ChatEngine` through
  `processStream` and `processStreamWithTools`. Leave MCP
  discovery/execution and SSE serialization in `chat.go` and
  `chat_stream_workers.go`. Map `UnsupportedModalityError` to HTTP 400 before
  the OpenAI handler's generic 500 path. The resulting OpenAI JSON/SSE output
  must remain byte-shape compatible apart from fixes already required by the
  canonical result.

- [ ] **Step 6: Run canonical tests and the existing OpenAI tests.** Run:

~~~bash
bash deploy/localai/compat/test-chat-patch.sh
~~~

  Expected: all focused OpenAI and Ollama package tests pass, including the
  pre-existing streaming, reasoning, and tool tests.

- [ ] **Step 7: Commit the seam.** Run:

~~~bash
git add AI/LocalModelTest/deploy/localai/compat/patches/localai-v4.9.0-ollama-compat.patch
git commit -m "refactor(localai): share chat execution path"
~~~

## Task 4: Wire native chat responses and modality errors

**Files:**

- Modify inside patch: `core/http/endpoints/ollama/chat.go`
- Modify inside patch: `core/http/endpoints/ollama/chat_translate.go`
- Create inside patch: `core/http/endpoints/ollama/chat_wire_test.go`

**Interfaces:**

- Consumes: `translateOllamaChatRequest`, `ChatEngine.Prepare`, and
  `ChatEngine.Execute`.
- Produces: Ollama one-object JSON for non-streaming requests and newline-
  delimited Ollama chunks for streaming requests.

- [ ] **Step 1: Write serializer tests first.** Use an Echo recorder to test
  these exact outcomes without a backend:

  - a normal canonical choice becomes `message.role=assistant` with string
    content;
  - a canonical tool choice becomes
    `message.tool_calls[0].function.name` and an object-valued
    `arguments`, with no tool markup in content;
  - reasoning is retained in the native reasoning field when present;
  - an image request against a config where `VisionSupported()` is false
    returns HTTP 400 and an `error` field;
  - a stream writes valid NDJSON, never SSE `data:` lines, and ends with
    `.done == true`.

- [ ] **Step 2: Run the handler tests before implementation.** Run:

~~~bash
bash deploy/localai/compat/test-chat-patch.sh
~~~

  Expected: failure for the missing native serializer behavior.

- [ ] **Step 3: Implement non-streaming native chat.** Replace the direct
  `ComputeChoices` call in `handleOllamaChatNonStream` with translation,
  preparation, and execution, passing the `useFunctions` result from
  `Prepare` into `Execute`. Select the first canonical choice, map its finish
  reason, and return an Ollama response with usage counts. Convert
  `schema.ToolCall.FunctionCall.Arguments` from JSON text to an object before
  placing it in `OllamaMessage.ToolCalls`; return HTTP 500 with a structured
  error when a canonical tool call cannot be serialized.

- [ ] **Step 4: Implement streaming native chat.** Pass an `onToken` callback
  to the engine that writes text/reasoning chunks through `writeNDJSON`.
  After execution, emit any deferred canonical tool calls as native chunks,
  then emit one final done object with usage and the mapped finish reason. On
  a client disconnect, use the request context/cancel function already
  installed by `setOllamaChatRequestContext` and do not write a misleading
  success chunk.

- [ ] **Step 5: Verify shared modality preflight.** Confirm the native handler
  maps `UnsupportedModalityError` to HTTP 400 with an error message containing
  `unsupported modality`, while backend errors remain HTTP 500. The OpenAI
  handler uses the same typed error from `ChatEngine.Prepare`; this makes
  GPT-OSS image rejection deterministic while Qwen with its projector
  continues to the backend.

- [ ] **Step 6: Run focused tests and patch validation.** Run:

~~~bash
bash deploy/localai/compat/test-chat-patch.sh
~~~

  Expected: native serializer, translator, OpenAI, and existing compatibility
  tests pass.

- [ ] **Step 7: Commit native wiring.** Run:

~~~bash
git add AI/LocalModelTest/deploy/localai/compat/patches/localai-v4.9.0-ollama-compat.patch
git commit -m "feat(localai): expose native chat choices"
~~~

## Task 5: Strengthen black-box feature gates

**Files:**

- Modify: `deploy/localai/compat/feature-gates.sh`
- Modify: `deploy/localai/compat/test-chat-patch.sh` only when a new helper
  command is required by the clean test run

- [ ] **Step 1: Add discriminator assertions before changing payloads.** Add
  shell assertions that:

  - scan native streaming NDJSON for a structured `message.tool_calls`
    entry;
  - reject any native or OpenAI content containing `<function=` or
    equivalent tool markup;
  - require schema responses to contain exactly `answer="OK"` and
    `count=42`, with the schema using `enum:["OK"]` and `const:42`;
  - require native GPT-OSS image input to return a 4xx structured error whose
    classified error is `unsupported_modality`.

- [ ] **Step 2: Run the harness self-test before the behavior change.** Run:

~~~bash
bash deploy/localai/compat/feature-gates.sh --self-test
~~~

  Expected: the existing self-test remains passing before the new black-box
  probes are wired into the live gate.

- [ ] **Step 3: Add streaming tool probes.** For each of `qwen3.6:27b` and
  `gpt-oss:20b`, issue native and OpenAI tool requests with `stream:true`,
  parse their native NDJSON or OpenAI SSE, and require a structured call name
  and JSON arguments. Keep the existing non-streaming first-call/follow-up
  checks so the matrix covers both modes.

- [ ] **Step 4: Make the schema probe discriminating.** Change the shared
  schema to:

~~~json
{"type":"object","properties":{"answer":{"type":"string","enum":["OK"]},"count":{"type":"integer","const":42}},"required":["answer","count"],"additionalProperties":false}
~~~

  Keep JSON mode as a separate prompt and require the same exact parsed object.

- [ ] **Step 5: Add native GPT-OSS negative vision coverage.** Send the same
  red fixture through `/api/chat` and `/v1/chat/completions`; both must
  return HTTP 4xx with an error field and `unsupported_modality`
  classification.

- [ ] **Step 6: Run shell validation.** Run:

~~~bash
bash -n deploy/localai/compat/feature-gates.sh
bash deploy/localai/compat/feature-gates.sh --self-test
~~~

- [ ] **Step 7: Commit the gate changes.** Run:

~~~bash
git add AI/LocalModelTest/deploy/localai/compat/feature-gates.sh
git commit -m "test(localai): gate native chat contracts"
~~~

## Task 6: Build and qualify the candidate in staging

**Files:**

- Modify: `docs/superpowers/results/2026-08-28-nollama-native-chat-compatibility.md`
- No production files or consumer configuration

- [ ] **Step 1: Run local static checks and the clean source tests.** Run:

~~~bash
bash -n deploy/localai/compat/build-patched-image.sh
bash -n deploy/localai/compat/start-compat.sh
bash -n deploy/localai/compat/feature-gates.sh
bash deploy/localai/compat/feature-gates.sh --self-test
bash deploy/localai/compat/test-chat-patch.sh
~~~

- [ ] **Step 2: Build the pinned image on `mlbox`.** Run the existing builder
  from `/home/yalt/Documents/Docker/LocalAI`, preserving the recorded exact
  source, UI-builder, Go-builder, runtime, and backend identities. Verify the
  produced image ID and `/local-ai --version` before starting it.

- [ ] **Step 3: Start staging only through the guarded wrapper.** Use
  `deploy/localai/compat/start-compat.sh` with the recorded env file and
  confirm that the container binds only `127.0.0.1:11435`, reaches healthy,
  and does not alter the production container or port 11434.

- [ ] **Step 4: Run the black-box matrix.** Run the feature harness against a
  loopback tunnel to `11435`. Record every row as `PASS`, `BLOCKED`, or
  `OUTSIDE-ENVELOPE`; do not turn an existing context-evidence block into a
  pass. Compare native and OpenAI tool, structured, vision, discovery,
  embedding, framing, cancellation, and error rows with the prior ledger.

- [ ] **Step 5: Write the redacted result artifact.** Record image/source
  identities, route/status/shape assertions, and remaining blocker codes;
  omit prompts, generated text, images, tokens beyond counts, and auth data.

- [ ] **Step 6: Stop staging and verify isolation.** Tear down only the
  compatibility Compose project, verify no listener remains on 11435, and
  check that `ollama-ollama-1` remains healthy on 11434 with the same image,
  restart count, model inventory, and `/opt/ollama` storage.

- [ ] **Step 7: Commit the qualification artifact.** Run:

~~~bash
git add AI/LocalModelTest/docs/superpowers/results/2026-08-28-nollama-native-chat-compatibility.md
git commit -m "docs(localai): record native chat qualification"
~~~

## Task 7: Review and stop condition

- [ ] **Step 1: Review the patch as a read-only reviewer.** Send the complete
  diff and focused test evidence to Terra after all edits are complete. Terra
  must specifically inspect request translation, tool-call serialization,
  image normalization, OpenAI regression risk, error status selection, and
  production isolation.

- [ ] **Step 2: Address only review findings in scope.** Fix findings that
  affect the first slice and rerun the affected unit or staging gate. Record
  any lifecycle/context/model-management finding as a follow-on item in the
  result artifact instead of expanding this slice.

- [ ] **Step 3: Stop at the evidence boundary.** The slice is complete only
  when the native tools, structured output, Qwen vision, streaming, and
  unsupported-modality gates either pass or identify a reproducible backend
  blocker, while existing embeddings/discovery and production-isolation gates
  remain intact. Do not cut over to port 11434 from this plan.
