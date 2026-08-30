# Deployment

This directory stages the Nollama compatibility service beside an existing
Ollama instance. Ollama keeps host port `11434`; the compatibility service
listens on `11435`.

> **History.** An earlier revision of this file described a different approach:
> running stock LocalAI v4.9.0 against GGUFs hard-linked from Ollama's blob
> store. That attempt failed most of the Ollama contract — `/api/show` 404'd on
> tagged names, native tool calls and structured output did not work, thinking
> was not separated, images were rejected, and `/api/embeddings` returned the
> wrong shape. Those findings motivated the compatibility patch in `compat/`,
> which fixes all of them. The old instructions are gone because following them
> would reproduce the failures.

## Current approach

Everything lives in [`compat/`](compat/): a single unified patch against a
pinned LocalAI commit, the scripts that build and run it, and the conformance
harness. Nothing upstream is vendored.

~~~bash
# Prove the patch still applies and compiles against the pinned commit
bash compat/test-chat-patch.sh

# Build the image (clones, verifies the commit, applies, builds, checks identity)
bash compat/build-patched-image.sh --env-file /tmp/compat-image.env

# Start it, with image identity verified against the env file
bash compat/start-compat.sh --env-file /tmp/compat-image.env

# Conformance harness
bash compat/feature-gates.sh --self-test
bash compat/feature-gates.sh http://127.0.0.1:11435
~~~

Model configurations live under `/opt/localai/compat-models` on the host and
are provisioned by the operator. Models can also be fetched from the Ollama
registry through `/api/pull` once `LOCALAI_OLLAMA_ENABLE_PULL` is set.

## Status

See [`docs/superpowers/results/`](../../docs/superpowers/results/) for the
qualification ledgers. The most recent full run is 139 PASS / 35 BLOCKED, and
every blocked row falls into one of two causes, both outside this layer:

- **gpt-oss with any GBNF grammar** (22 rows). The pinned llama.cpp backend
  cannot apply a grammar to this model. Established by elimination: a trivial
  `root ::= "OK"` fails, while the same grammar succeeds on qwen against the
  same backend. The pinned digest is already the only `linux/amd64` manifest
  under the current backend tag, so there is nothing newer to move to.
- **Context qualification** (12 rows). The gates require request-correlated
  evidence of the context a request actually received. No backend RPC reports
  allocated `n_ctx`: `LoadModel` returns success or failure, `Status` returns
  memory, and `Reply` carries token counts and timings. Producing that evidence
  needs a change inside the pinned backend image.

## Cutover

Not attempted. The blocker is provisioning rather than compatibility: only
three of the ten model names served by the production instance exist here, so a
port swap would break every client referencing the other seven. Either pull the
missing models, cut over with a curated subset and update client configs, or
keep both services running side by side.
