# Nollama

An Ollama-compatible local inference service, built as a compatibility patch
against LocalAI v4.9.0. It serves the Ollama API and the OpenAI API on one
port, so a client speaking either protocol can use it without changes.

The repository carries no vendored upstream source. Everything is a single
unified patch applied to a pinned LocalAI checkout.

## Layout

~~~text
deploy/localai/compat/
  patches/localai-v4.9.0-ollama-compat.patch   the entire source change
  build-patched-image.sh                        clone, verify, patch, build
  start-compat.sh                               guarded start with identity checks
  test-chat-patch.sh                            apply to a clean checkout, run focused tests
  feature-gates.sh                              black-box conformance harness
  docker-compose.yml                            staging service definition
docs/superpowers/                               designs, plans and qualification results
~~~

## Pinned identities

~~~text
LocalAI source:  v4.9.0 @ f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e
Runtime:         localai/localai:latest-gpu-nvidia-cuda-12
Backend:         local-ai-backends latest-gpu-nvidia-cuda-12-llama-cpp
~~~

## Verify the patch

Applies the patch to a fresh checkout of the pinned commit and runs the
focused Go packages. This is the correctness boundary for any change:

~~~bash
bash deploy/localai/compat/test-chat-patch.sh
bash deploy/localai/compat/feature-gates.sh --self-test
~~~

## What it serves

Both surfaces on the same port:

| Ollama | OpenAI |
| --- | --- |
| `/api/chat`, `/api/generate` | `/v1/chat/completions` |
| `/api/embed`, `/api/embeddings` | `/v1/embeddings` |
| `/api/tags`, `/api/show`, `/api/ps`, `/api/version` | `/v1/models` |
| `/api/pull` (opt-in, from registry.ollama.ai) | |

`push`, `create`, `copy`, `delete` and blob upload answer a structured 501:
models are provisioned by the operator, not mutated over the API.

## Operator knobs

All default to the safe side; the build test asserts the defaults.

| Variable | Default | Purpose |
| --- | --- | --- |
| `LOCALAI_OLLAMA_ENABLE_PULL` | `false` | serve `/api/pull` |
| `LOCALAI_MODELS_MOUNT_MODE` | `ro` | writable model directory, required by pull |
| `LOCALAI_COMPAT_BIND` | `127.0.0.1` | listen address |
| `LOCALAI_MAX_ACTIVE_BACKENDS` | `1` | resident models; agent clients need 2 |
| `LOCALAI_MAX_CONCURRENT_BACKEND_REQUESTS` | `1` | clients send paired requests per turn |
| `LOCALAI_OLLAMA_VERSION` | `0.32.12` | version reported to clients |
| `LOCALAI_OLLAMA_REGISTRY` | `https://registry.ollama.ai` | pull source |

Model configs additionally accept `tools_supported`, `thinking_supported` and
`grammar_supported`, which declare capabilities that are otherwise only
detectable once a model is resident.

## State

See `docs/superpowers/results/` for qualification ledgers and the record of
what real clients have exercised. Known limits are listed there. The former
hard blocker, structured output on gpt-oss, is resolved: the model needs its
grammar to open the harmony final channel, which is one line of model
configuration (`function.grammar.prefix`). The latest ledger is 181 PASS / 0 BLOCKED.
`qwen3-vl`, whose GGUF targets Ollama's own engine, is not served.
