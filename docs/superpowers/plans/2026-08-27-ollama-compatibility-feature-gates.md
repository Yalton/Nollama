# Ollama Compatibility Adapter and Feature Gates Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (- [ ]) syntax for tracking.

**Goal:** Build a reproducible LocalAI v4.9.0 compatibility image that preserves the modern /api/embed contract, restores the legacy Ollama /api/embeddings contract, fixes tagged /api/show discovery, and measures tools, structured output, vision, and 8K/10K/32K context behavior against fresh Qwen3.6 and GPT-OSS artifacts.

**Architecture:** A unified diff is applied to LocalAI source commit f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e and compiled into a small custom image whose runtime layer is the already-tested LocalAI CUDA 12 image. A separate localai-compat Compose project runs only on 127.0.0.1:11435, mounts the dedicated `/opt/localai/compat-models` directory as the read-only `/models` root, and shares the existing pinned llama.cpp backend. Fresh artifacts are exposed there through same-filesystem hardlinks, while every YAML uses a safe relative basename that LocalAI resolves beneath `/models`. A shell harness records only redacted statuses, response shapes, vector dimensions, token counts, effective context, latency, VRAM, and error classes.

**Tech Stack:** Go 1.26, LocalAI v4.9.0, Docker BuildKit, Docker Compose, CUDA 12, pinned llama.cpp backend, GGUF, Bash, curl, jq, ImageMagick, and NVIDIA Container Toolkit.

**Spec:** docs/superpowers/specs/2026-08-27-ollama-compatibility-feature-gates-design.md

## Global Constraints

- Leave production Ollama ollama-ollama-1, host port 11434, /home/yalt/Documents/Docker/Ollama/docker-compose.yml, /opt/ollama, its manifests, and its blobs unchanged.
- Leave the existing deploy/localai/docker-compose.yml and its baseline model mappings unchanged; the compatibility test uses deploy/localai/compat/docker-compose.yml and container name localai-compat.
- Never bind the compatibility container to host port 11434; bind only 127.0.0.1:11435:8080.
- Keep at least 40 GiB free on the inference host root filesystem before, during, and after staging. Stop before downloading/building if the floor cannot be maintained.
- Do not manually delete anything under /opt/ollama/models/blobs; do not remove models or tags in this phase.
- Keep one active LocalAI backend, one concurrent backend request, 12 runtime threads, and the three-minute idle watchdog.
- Disable gallery autoload, gallery model downloads, backend autoload, and backend upgrades. Do not add authentication or change consumer configuration.
- Do not log prompts, generated content, embedding vectors, authorization headers, or raw request bodies. Temporary response bodies may exist only in a mktemp directory and must be deleted on exit.
- Fresh artifact inputs are immutable test inputs:
  - Qwen3.6-27B Q4_K_M: /home/yalt/Documents/Docker/LocalAI/fresh-models/Qwen3.6-27B-Q4_K_M.gguf, 19,095,766,304 bytes, SHA-256 65b753ea835627f7b511143c6ceb976525c7f21f5df8c664bc0a9c23d1c49921.
  - GPT-OSS-20B MXFP4: /home/yalt/Documents/Docker/LocalAI/fresh-models/gpt-oss-20b-MXFP4.gguf, 12,109,566,624 bytes, SHA-256 27cd6c432c7672cb812a92f611cf3ba7bbc35928262bb1e1253ff4ee6ae35901.
  - Matching Qwen3.6 projector to acquire from ggml-org/Qwen3.6-27B-GGUF revision 4c8d89a3b10d66695ded02bacee44f9dcf64848b: mmproj-Qwen3.6-27B-BF16.gguf, 931,145,984 bytes, SHA-256 65582658c19c23ce991818985ecddf3a403fd31c9307b229c9ea0da4cb78d260.
- The compatibility phase ends with the test service stopped. It does not cut over port 11434, begin the seven-day soak, or perform model cleanup.
- Do not stage or commit unrelated files from the dirty monorepo.

---

### Task 1: Create the pinned adapter patch and its focused tests

**Files:**

- Create: deploy/localai/compat/patches/localai-v4.9.0-ollama-compat.patch
- Upstream files modified by that patch in the temporary source checkout:
  - core/schema/ollama.go
  - core/schema/ollama_test.go
  - core/services/routing/piiadapter/ollama.go
  - core/services/routing/piiadapter/ollama_test.go
  - core/http/endpoints/ollama/embed.go
  - core/http/endpoints/ollama/models.go
  - core/http/endpoints/ollama/models_test.go
  - core/http/routes/ollama.go

**Interfaces:**

- Consumes: LocalAI source commit f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e.
- Produces: one reviewable patch that can be applied with git apply --check and tested without touching the repository checkout.

- [ ] **Step 1: Create the temporary source fixture at the exact commit**

Use a temporary directory, not the workspace, so source exploration and patch construction cannot overwrite unrelated user work:

~~~bash
source_tmp=$(mktemp -d /tmp/localai-compat-source.XXXXXX)
git clone --depth 1 --branch v4.9.0 \
  https://github.com/mudler/LocalAI.git "$source_tmp/localai"
test "$(git -C "$source_tmp/localai" rev-parse HEAD)" = \
  f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e
~~~

Confirm the unpatched route layout before editing: core/http/routes/ollama.go currently registers the same ollama.EmbedEndpoint for /api/embed and /api/embeddings, and core/http/endpoints/ollama/models.go currently strips the tag before its config lookup.

- [ ] **Step 2: Add strict legacy request and response types**

Add a dedicated OllamaLegacyEmbeddingsRequest in the upstream schema with Model, Prompt any, Input json.RawMessage, and Options *OllamaOptions. It must implement LocalAIRequest and expose a scalar validator with these semantics:

~~~go
func (r *OllamaLegacyEmbeddingsRequest) ScalarPrompt() (string, bool) {
	if len(r.Input) != 0 {
		return "", false
	}
	prompt, ok := r.Prompt.(string)
	return prompt, ok && prompt != ""
}

type OllamaLegacyEmbeddingsResponse struct {
	Embedding []float32 `json:"embedding"`
}
~~~

The validator must reject a missing prompt, null, an empty string, numbers/objects/booleans, a prompt array, and any supplied input field. The response type must marshal exactly one top-level key, embedding; it must never expose embeddings.

- [ ] **Step 3: Split the routes while sharing the embedding computation**

Refactor core/http/endpoints/ollama/embed.go so the existing modern handler still accepts scalar or string-array input/prompt and returns OllamaEmbedResponse{Embeddings: ...}. Extract the backend loop into a private helper that both handlers call. Add a separate legacy handler that:

1. validates model and the scalar prompt before loading a model;
2. calls the shared helper with exactly one string;
3. returns OllamaLegacyEmbeddingsResponse{Embedding: vectors[0]};
4. maps invalid request input to 400 and backend failures to the same structured Ollama error behavior as the modern handler; and
5. does not log the prompt or vector.

Wire the routes independently in core/http/routes/ollama.go:

~~~go
app.POST("/api/embed", modernEmbedHandler, modernEmbedMiddleware...)
app.POST("/api/embeddings", legacyEmbedHandler, legacyEmbedMiddleware...)
~~~

Both routes retain node-header, usage, trace, model-selection, and PII middleware. The legacy route’s model initializer must be new(schema.OllamaLegacyEmbeddingsRequest), and the PII adapter must scan/apply its scalar Prompt without weakening the existing modern adapter.

- [ ] **Step 4: Fix exact tagged model lookup**

Add a private resolver in core/http/endpoints/ollama/models.go that tries the configured name exactly first. Only an untagged name or a :latest spelling may fall back to the base name; an unknown non-:latest tag must remain a 404. Use this resolver in both /api/show and the metadata path used by /api/tags.

The resolver must make all of these cases explicit:

~~~text
configured qwen3.6:27b + request name qwen3.6:27b -> found
configured qwen3.6:27b + request model qwen3.6:27b -> found
configured embed + request name embed:latest -> found
configured embed + request name embed:other -> 404
~~~

Do not rewrite the identifier emitted by /api/tags or /v1/models.

- [ ] **Step 5: Add red tests before integration testing**

Add focused tests in the upstream files named above:

- schema tests unmarshal scalar, array, empty, missing, non-string, and input cases and assert ScalarPrompt results;
- JSON tests marshal the legacy response and assert jq-equivalent exact keys { "embedding" };
- PII tests prove the legacy prompt is scanned and applied while the modern input and prompt behavior remains unchanged;
- show-handler tests configure a tagged name and call the handler with both {"name": ...} and {"model": ...};
- show-handler tests preserve :latest fallback and reject an unknown non-latest tag.

The tests must not load a real GGUF or call a network endpoint.

- [ ] **Step 6: Validate the patch in the temporary source fixture**

Apply and test the patch before any Docker build:

~~~bash
repo_root=$(pwd)
git -C "$source_tmp/localai" apply --check \
  "$repo_root/deploy/localai/compat/patches/localai-v4.9.0-ollama-compat.patch"
git -C "$source_tmp/localai" apply \
  "$repo_root/deploy/localai/compat/patches/localai-v4.9.0-ollama-compat.patch"
git -C "$source_tmp/localai" diff --check
make -C "$source_tmp/localai" protogen-go
go test -count=1 \
  ./core/schema \
  ./core/services/routing/piiadapter \
  ./core/http/endpoints/ollama \
  ./core/http/routes
~~~

Expected: patch application is clean, all focused tests pass, and the unmodified source tree in the repository is unchanged.

---

### Task 2: Build a reproducible compatibility image and isolated Compose project

**Files:**

- Create: deploy/localai/compat/Dockerfile
- Create: deploy/localai/compat/build-patched-image.sh
- Create: deploy/localai/compat/start-compat.sh
- Create: deploy/localai/compat/test-build-patched-image.sh
- Create: deploy/localai/compat/test-start-compat.sh
- Create: deploy/localai/compat/docker-compose.yml

**Interfaces:**

- Consumes: the patch from Task 1 and the pinned LocalAI CUDA runtime image localai/localai:latest-gpu-nvidia-cuda-12@sha256:9556115962a2efe16511cac2832a3f9b3a14c5fae276b65d6bdea10957986c11.
- Produces: a local runnable image tag plus a recorded immutable image ID in an env file, and a test-only service on loopback port 11435.

- [ ] **Step 1: Add a two-stage patched-image Dockerfile**

Use the upstream source checkout as the Docker build context. Resolve the UI and Go builder images to immutable repo digests in the build script and pass them as build arguments. The Dockerfile must have this shape:

~~~dockerfile
# syntax=docker/dockerfile:1.7
ARG UI_IMAGE
ARG GO_IMAGE
ARG RUNTIME_IMAGE=localai/localai:latest-gpu-nvidia-cuda-12@sha256:9556115962a2efe16511cac2832a3f9b3a14c5fae276b65d6bdea10957986c11

FROM ${UI_IMAGE} AS ui
WORKDIR /app
COPY core/http/react-ui/package*.json ./
RUN npm ci
COPY core/http/react-ui/ ./
RUN npm run build

FROM ${GO_IMAGE} AS builder
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git make unzip \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /build
COPY . .
COPY --from=ui /app/dist ./core/http/react-ui/dist
RUN make protogen-go
ARG SOURCE_COMMIT
RUN test "$(git rev-parse HEAD)" = "$SOURCE_COMMIT" \
 && CGO_ENABLED=0 go build -trimpath -tags auth \
      -ldflags "-s -w -X github.com/mudler/LocalAI/internal.Version=v4.9.0-compat -X github.com/mudler/LocalAI/internal.Commit=$SOURCE_COMMIT" \
      -o /build/local-ai ./cmd/local-ai

FROM ${RUNTIME_IMAGE}
COPY --from=builder /build/local-ai /local-ai
~~~

The final stage must retain the pinned runtime image’s /entrypoint.sh, /healthcheck.sh, /models, /backends, /configuration, and /data behavior. Do not compile or copy a second llama.cpp backend into the image.

- [ ] **Step 2: Make the build script pin source, builder inputs, and output identity**

deploy/localai/compat/build-patched-image.sh must:

1. clone v4.9.0, verify the exact source commit, apply the patch with --check, and run git diff --check;
2. use the recorded architecture-specific RepoDigests for the Node and Go builder images, verify each exact digest locally, and pass those immutable references to BuildKit; any digest update must be explicit;
3. preflight df -Pk / and refuse to proceed if available KiB is below 41943040;
4. build with docker buildx build --load, --progress=plain, --provenance=false, and tag localai-compat:v4.9.0-ollama-compat;
5. inspect the resulting image ID and verify /local-ai --version reports v4.9.0-compat and the pinned source commit; and
6. write an env file with the local image tag and its immutable image ID:

~~~text
LOCALAI_COMPAT_IMAGE=localai-compat:v4.9.0-ollama-compat
LOCALAI_COMPAT_IMAGE_ID=sha256:<image-id>
LOCALAI_SOURCE_COMMIT=f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e
~~~

The `--load` image is local and has no registry `RepoDigest`, so `LOCALAI_COMPAT_IMAGE` must remain a resolvable local tag; the image ID is a separate fail-closed identity assertion. The deployment runner must verify that the tag resolves to `LOCALAI_COMPAT_IMAGE_ID` immediately before starting Compose and that the created container uses the same ID. This provides retained-host identity protection without claiming portable registry reproducibility.

The script’s default env-file destination must be under /tmp; the remote deployment command will pass an explicit destination under /home/yalt/Documents/Docker/LocalAI/ so host-specific identity is not committed to the repository.

- [ ] **Step 3: Add the compatibility Compose file without changing the existing one**

deploy/localai/compat/docker-compose.yml must use the generated local tag with `pull_policy: never` and the isolated container/storage paths:

~~~yaml
services:
  localai-compat:
    image: ${LOCALAI_COMPAT_IMAGE:?run build-patched-image.sh first}
    pull_policy: never
    container_name: localai-compat
    runtime: nvidia
    gpus: all
    ports:
      - "127.0.0.1:11435:8080"
    volumes:
      - /opt/localai/compat-models:/models:ro
      - /opt/localai/backends:/backends:ro
      - /opt/localai/compat-data:/data
      - /opt/localai/compat-configuration:/configuration
    environment:
      LOCALAI_AUTOLOAD_BACKEND_GALLERIES: "false"
      LOCALAI_AUTOLOAD_GALLERIES: "false"
      LOCALAI_AUTO_UPGRADE_BACKENDS: "false"
      LOCALAI_FORCE_META_BACKEND_CAPABILITY: "nvidia"
      LOCALAI_MAX_ACTIVE_BACKENDS: "1"
      LOCALAI_MAX_CONCURRENT_BACKEND_REQUESTS: "1"
      LOCALAI_THREADS: "12"
      LOCALAI_WATCHDOG_IDLE: "true"
      LOCALAI_WATCHDOG_IDLE_TIMEOUT: "3m"
    command:
      - run
      - --models-path
      - /models
      - --backends-path
      - /backends
      - --data-path
      - /data
      - --localai-config-dir
      - /configuration
      - --disable-web-ui
      - --ollama-api-root-endpoint
    healthcheck:
      test: ["CMD", "curl", "-fsS", "http://127.0.0.1:8080/readyz"]
      interval: 10s
      timeout: 5s
      retries: 30
      start_period: 60s
    restart: "no"
~~~

Run docker compose --env-file <image-env> -f deploy/localai/compat/docker-compose.yml config and assert that it renders the local image tag with `pull_policy: never`, port 11435, container localai-compat, one backend slot, one request slot, and no 11434 binding.

- [ ] **Step 4: Validate the image and Compose files locally**

Run:

~~~bash
bash -n deploy/localai/compat/build-patched-image.sh \
  && bash -n deploy/localai/compat/start-compat.sh
docker compose --env-file /tmp/localai-compat-image.env \
  -f deploy/localai/compat/docker-compose.yml config >/tmp/localai-compat-compose.config
rg -n '11435|MAX_ACTIVE_BACKENDS|MAX_CONCURRENT_BACKEND_REQUESTS|ollama-api-root-endpoint' \
  /tmp/localai-compat-compose.config
~~~

Do not start the compatibility service on the workstation if the intended test is on the inference host; the next task performs the remote image/build transfer or remote build.

---

### Task 3: Stage fresh model configs and the matching Qwen projector

**Files:**

- Create: deploy/localai/compat/models/qwen3.6-27b.yaml
- Create: deploy/localai/compat/models/qwen3.6-27b-8k.yaml
- Create: deploy/localai/compat/models/qwen3.6-27b-10k.yaml
- Create: deploy/localai/compat/models/qwen3.6-27b-32k.yaml
- Create: deploy/localai/compat/models/gpt-oss-20b.yaml
- Create: deploy/localai/compat/models/gpt-oss-20b-8k.yaml
- Create: deploy/localai/compat/models/gpt-oss-20b-10k.yaml
- Create: deploy/localai/compat/models/gpt-oss-20b-32k.yaml
- Create: deploy/localai/compat/models/mxbai-embed-large.yaml
- Create: deploy/localai/compat/make-vision-fixtures.sh
- Create remotely: /opt/localai/compat-models/, /opt/localai/compat-data/, /opt/localai/compat-configuration/
- Stage remotely by adding same-filesystem hardlinks for the fresh Qwen3.6, GPT-OSS, and projector artifacts under /opt/localai/compat-models/; retain the immutable source files under /home/yalt/Documents/Docker/LocalAI/fresh-models/

**Interfaces:**

- Consumes: the two existing checksum-verified fresh GGUFs, the retained embedding model, and the official matching Qwen3.6 projector.
- Produces: model aliases for generation, vision, embeddings, and each context tier without changing the existing Ollama or baseline LocalAI configs.

- [ ] **Step 1: Define the fresh Qwen3.6 base alias**

Use qwen3.6:27b for normal tool, structured-output, and vision requests. LocalAI v4.9.0 rejects absolute paths and parent traversal before checking file existence, so use safe relative filenames resolved beneath the `/models` root:

~~~yaml
name: "qwen3.6:27b"
backend: llama-cpp
parameters:
  model: Qwen3.6-27B-Q4_K_M.gguf
mmproj: mmproj-Qwen3.6-27B-BF16.gguf
context_size: 8192
threads: 12
f16: true
gpu_layers: 999
known_usecases:
  - chat
  - vision
known_input_modalities:
  - text
  - image
options:
  - use_jinja:true
  - reasoning_format:auto
  - mmproj_use_gpu:true
~~~

The context-tier YAMLs must use the same relative Qwen3.6 main filename, omit mmproj for text-only context qualification, and set name/context_size to qwen3.6:27b-8k/8192, qwen3.6:27b-10k/10240, and qwen3.6:27b-32k/32768.

- [ ] **Step 2: Define the fresh GPT-OSS aliases**

Use `gpt-oss-20b-MXFP4.gguf`, backend: llama-cpp, use_jinja:true, reasoning_format:auto, threads: 12, f16: true, and gpu_layers: 999. Define the base alias gpt-oss:20b at 8192 and the exact tier aliases gpt-oss:20b-8k, gpt-oss:20b-10k, and gpt-oss:20b-32k. Do not add mmproj or advertise image input for GPT-OSS.

- [ ] **Step 3: Define the retained embedding alias**

Create mxbai-embed-large.yaml with name: "mxbai-embed-large:latest", backend: llama-cpp, embeddings: true, parameters.model: `mxbai-embed-large.gguf`, context_size: 512, threads: 12, f16: true, and gpu_layers: 999. This references the already-staged retained embedding hardlink under `/opt/localai/compat-models`; it does not create a new copy or alter /opt/ollama.

- [ ] **Step 4: Download and verify the matching projector on the host**

Before downloading, check the disk floor and verify the two existing fresh files. Then download the projector at its immutable Hugging Face revision and verify both size and SHA-256:

~~~bash
ssh yalt@192.168.50.210 bash -s <<'REMOTE'
set -euo pipefail
test "$(df -Pk / | awk 'NR==2 {print $4}')" -ge 41943040
test "$(stat -c '%s' /home/yalt/Documents/Docker/LocalAI/fresh-models/Qwen3.6-27B-Q4_K_M.gguf)" = 19095766304
test "$(stat -c '%s' /home/yalt/Documents/Docker/LocalAI/fresh-models/gpt-oss-20b-MXFP4.gguf)" = 12109566624
printf '%s  %s\n' \
  65b753ea835627f7b511143c6ceb976525c7f21f5df8c664bc0a9c23d1c49921 \
  /home/yalt/Documents/Docker/LocalAI/fresh-models/Qwen3.6-27B-Q4_K_M.gguf | sha256sum -c -
printf '%s  %s\n' \
  27cd6c432c7672cb812a92f611cf3ba7bbc35928262bb1e1253ff4ee6ae35901 \
  /home/yalt/Documents/Docker/LocalAI/fresh-models/gpt-oss-20b-MXFP4.gguf | sha256sum -c -
curl -fL --retry 3 --retry-delay 2 \
  -o /home/yalt/Documents/Docker/LocalAI/fresh-models/mmproj-Qwen3.6-27B-BF16.gguf \
  https://huggingface.co/ggml-org/Qwen3.6-27B-GGUF/resolve/4c8d89a3b10d66695ded02bacee44f9dcf64848b/mmproj-Qwen3.6-27B-BF16.gguf
test "$(stat -c '%s' /home/yalt/Documents/Docker/LocalAI/fresh-models/mmproj-Qwen3.6-27B-BF16.gguf)" = 931145984
printf '%s  %s\n' \
  65582658c19c23ce991818985ecddf3a403fd31c9307b229c9ea0da4cb78d260 \
  /home/yalt/Documents/Docker/LocalAI/fresh-models/mmproj-Qwen3.6-27B-BF16.gguf | sha256sum -c -
REMOTE
~~~

The projector must remain outside /opt/ollama and must not be linked into the production model store.

- [ ] **Step 5: Copy compatibility YAMLs and create model-root hardlinks**

Copy the YAML files to /opt/localai/compat-models/. After confirming each destination is absent (or already the same inode), create hard links from the fresh Qwen3.6, GPT-OSS, and projector sources plus the existing embedding source. Verify device, inode, size, and SHA-256 for every source/destination pair. Hardlinks are used only because the sources and `/opt/localai/compat-models` share a filesystem; they consume no second model-data copy. Do not link any artifact into Ollama storage or modify /opt/ollama.

- [ ] **Step 6: Generate synthetic vision fixtures**

make-vision-fixtures.sh must accept one output directory, require ImageMagick convert, and create only synthetic files:

~~~bash
convert -size 128x128 xc:red "$out_dir/color-red.png"
convert -size 640x200 xc:white -font DejaVu-Sans -pointsize 72 \
  -fill black -gravity center -annotate +0+0 'ALPHA 42' \
  "$out_dir/ocr-alpha-42.png"
convert -size 400x220 xc:white \
  -fill red -draw 'rectangle 20,40 140,180' \
  -fill blue -draw 'rectangle 260,40 380,180' \
  "$out_dir/spatial-red-left.png"
~~~

The feature harness will place these under its temporary directory and will not commit binary fixtures or transmit user images.

---

### Task 4: Implement the redacted compatibility and feature-gate harness

**Files:**

- Create: deploy/localai/compat/feature-gates.sh
- Modify only if needed for the patched route: deploy/localai/smoke.sh

**Interfaces:**

- Consumes: a base URL, the compatibility aliases, /v1/tokenize, and optional RESULTS_DIR/CONTAINER_NAME environment variables.
- Produces: terminal PASS/BLOCKED/OUTSIDE-ENVELOPE lines and a redacted TSV/JSON summary with no prompts, vectors, or generated content.

- [ ] **Step 1: Add safe request helpers and result recording**

The script must use set -euo pipefail, a mktemp -d trap, 5-second connect timeouts, a configurable CURL_MAX_TIME defaulting to 600 seconds, and separate helpers for expected 2xx and expected 4xx. Every response body stays in the temporary directory. The result writer may persist only fields such as:

~~~text
gate,model,route,attempt,status,latency_ms,response_keys,vector_dimensions,token_count,effective_context,error_class
~~~

Run bash -n before execution. If shellcheck is installed, run it and fix all reported quoting/word-splitting warnings.

- [ ] **Step 2: Gate embeddings and /api/show first**

For mxbai-embed-large:latest, require:

- /api/embed scalar: HTTP 200, exactly one 1024-dimensional vector under embeddings;
- /api/embed batch: HTTP 200, exactly two 1024-dimensional vectors under embeddings;
- /api/embeddings scalar prompt: HTTP 200, object keys exactly embedding, one 1024-dimensional vector, no embeddings key;
- /v1/embeddings: HTTP 200, one data[].embedding vector of length 1024;
- legacy missing prompt, empty prompt, numeric prompt, array prompt, and supplied input field: each HTTP 4xx with a JSON error object.

For both qwen3.6:27b and gpt-oss:20b, call /api/show once with name and once with model; require HTTP 200, details/capabilities fields, and the exact tagged alias in /api/tags and /v1/models. Unknown non-latest tags must remain 404.

- [ ] **Step 3: Run the five-repetition tools matrix**

For both fresh model aliases, run five deterministic requests through native /api/chat and five through OpenAI /v1/chat/completions. Use a fixed get_weather(city) function schema and temperature 0. Each first response must contain a structured tool call with the requested function name, a valid JSON argument object containing city, and the protocol’s call ID where present. Reject literal XML/text forms such as <function=get_weather>.

For every successful first call, send a second request containing the assistant tool call and a synthetic tool result. Require a normal final completion and record only the response shape, not its content. A failure in any repetition is a tools gate failure for that model/route.

- [ ] **Step 4: Run the five-repetition structured-output matrix**

For both fresh model aliases, run five native requests using this exact schema through format and five OpenAI requests through strict response_format JSON schema:

~~~json
{
  "type": "object",
  "properties": {
    "answer": {"type": "string"},
    "count": {"type": "integer"}
  },
  "required": ["answer", "count"],
  "additionalProperties": false
}
~~~

Require parseable JSON content with exactly answer and count, answer == "OK", integer count == 42, no Markdown fences, and no additional properties. Also run JSON-only mode (format: "json" and OpenAI response_format: {"type":"json_object"}) separately when the route supports it.

- [ ] **Step 5: Run vision with the matching Qwen projector and GPT negative control**

Send the three generated PNGs through native Ollama image input and OpenAI image_url input using qwen3.6:27b. Require answers that identify red, ALPHA 42, and red-on-the-left respectively, plus a normal completion. The script must run one native and one OpenAI request per fixture and record only pass/fail and latency.

Send one image request to GPT-OSS through OpenAI image_url. Require a clear 4xx/structured unsupported-modality response containing an image/vision/modality error class. A successful text answer that silently ignores the image is a failure of the negative control; a process crash or 5xx is also a failure.

- [ ] **Step 6: Run tokenizer-measured context tiers without silent fit-down**

For each model and each alias in {8k,10k,32k}:

1. call /v1/tokenize to measure a generated filler prompt;
2. place unique sentinels at approximately 5%, 50%, and 95% of the measured prompt;
3. require the final prompt token count to be below, and within 5% of, the configured tier;
4. send options.num_ctx equal to the tier and request all three sentinels back with think:false;
5. call /api/show and require model_info.general.context_length to equal the tier; and
6. capture only redacted backend log lines matching context allocation (n_ctx, context, or KV) plus nvidia-smi memory/process snapshots.

Require successful completion, all three needles, no OOM, no CPU spill, and evidence that the requested tier was effective. An 8K or 10K failure is a compatibility failure. A 32K failure caused by the 24 GiB VRAM envelope is recorded as OUTSIDE-ENVELOPE for that model/tier and does not erase a passing lower tier; an unexplained failure remains a blocker. Never call a silently reduced context a pass.

For the pinned v4.9.0 deployment used in the original phase, the runtime and
ingress topology did not provide request-correlated GPU allocation evidence.
The 2026-08-30 readiness handoff explicitly adopts behavioral qualification as
the closure criterion for this follow-up: exact alias configuration from
`/api/show`, tokenizer-measured prompt sizing, marker-position checks, and
exact ordered needle recall may record PASS at the tested boundary. This does
not claim backend `n_ctx` telemetry or infer an allocation from shared
container/GPU snapshots. `capture_context_evidence()` remains a negative
regression helper for the unavailable allocation-only evidence; a tier without
the behavioral checks above remains fail-closed.

- [ ] **Step 7: Run discovery, framing, and error-survival checks**

Check /, /api/version, /api/tags, /api/ps, and /v1/models; native and OpenAI non-streaming responses; native NDJSON and OpenAI SSE final markers; stop; keep_alive: 0 followed by /api/ps eviction; cancellation followed by a root health check; unknown model; malformed JSON; and invalid embedding input. Record status, keys, framing, and error class only.

---

### Task 5: Build and execute the staged test on 192.168.50.210

**Files:**

- Create remotely: /home/yalt/Documents/Docker/LocalAI/compat-image.env
- Create remotely: /home/yalt/Documents/Docker/LocalAI/verification/20260827-compat/
- Read only during the run: /home/yalt/Documents/Docker/Ollama/docker-compose.yml, /opt/ollama, /opt/localai/backends

**Interfaces:**

- Consumes: Tasks 1–4 and the existing production Ollama service.
- Produces: a healthy test container, gate evidence, and an explicit pass/block/outside-envelope result without a port cutover.

- [ ] **Step 1: Establish the preflight boundary**

Before building or starting anything, record in the remote verification directory:

~~~bash
date -Is
df -h /
docker ps --no-trunc
nvidia-smi --query-gpu=name,memory.total,memory.used,memory.free --format=csv
curl -fsS http://127.0.0.1:11434/api/version
curl -fsS http://127.0.0.1:11434/api/tags >/dev/null
~~~

Require Ollama HTTP 200 and at least 40 GiB free. If another GPU workload is active, preserve the evidence and wait for a safe test window rather than evicting it.

- [ ] **Step 2: Build the patched image on the inference host**

Copy only the compatibility Dockerfile, build script, start wrapper, their focused tests, patch, Compose file, model YAMLs, fixture script, and feature harness to a temporary remote build directory. Run the build script with:

~~~bash
IMAGE_ENV_FILE=/home/yalt/Documents/Docker/LocalAI/compat-image.env \
  ./deploy/localai/compat/build-patched-image.sh
~~~

Verify the resulting LOCALAI_COMPAT_IMAGE tag resolves locally to the exact recorded LOCALAI_COMPAT_IMAGE_ID, the embedded source commit is exact, and docker image inspect shows the expected runtime architecture. Do not treat the local image ID as a registry manifest digest. Preserve build logs outside the redacted gate summary.

- [ ] **Step 3: Install only the existing pinned backend and stage configs**

Reuse /opt/localai/backends and verify the installed OCI backend reference is exactly:

~~~text
oci://quay.io/go-skynet/local-ai-backends:latest-gpu-nvidia-cuda-12-llama-cpp@sha256:cc8c4c4945715d6d70f172a217691f973c2eabd81140476d992c047a418cfad8
~~~

Copy model YAMLs into `/opt/localai/compat-models/`, verify the model-root hardlinks for both fresh generation artifacts, the projector, and the retained embedding file, and run the Compose config check with the env file. Do not install any moving latest backend or gallery artifact.

- [ ] **Step 4: Start and inspect only localai-compat**

Use `deploy/localai/compat/start-compat.sh` to fail closed if the retained local tag does not resolve to the recorded image ID. The wrapper also verifies the created container image ID and tears down the compatibility service if that post-start check fails:

Run:

~~~bash
./deploy/localai/compat/start-compat.sh \
  --env-file /home/yalt/Documents/Docker/LocalAI/compat-image.env
docker ps --filter name=localai-compat --no-trunc
docker inspect localai-compat --format '{{json .State.Health}}'
curl -fsS http://127.0.0.1:11435/api/version
curl -fsS http://127.0.0.1:11435/api/tags >/dev/null
~~~

If startup fails, stop localai-compat, preserve logs, and diagnose only the compatibility deployment. Do not restart or modify ollama-ollama-1.

- [ ] **Step 5: Run the baseline and compatibility probes through the tunnel**

Keep Ollama on 11434. From the workstation, create an SSH tunnel for loopback port 11435, then run:

~~~bash
REQUIRED_MODELS=qwen3.6:27b,gpt-oss:20b,mxbai-embed-large:latest \
  CHAT_MODEL=qwen3.6:27b \
  EMBEDDING_MODEL=mxbai-embed-large:latest \
  ./deploy/localai/smoke.sh http://127.0.0.1:11435

RESULTS_DIR=/home/yalt/Documents/Docker/LocalAI/verification/20260827-compat \
  CONTAINER_NAME=localai-compat \
  ./deploy/localai/compat/feature-gates.sh http://127.0.0.1:11435
~~~

Run the existing smoke suite against http://192.168.50.210:11434 before and after the LocalAI probes. The result must show Ollama remained healthy and its model list did not change.

- [ ] **Step 6: Stop the test service and capture postflight evidence**

After all gates finish, run:

~~~bash
docker compose --env-file /home/yalt/Documents/Docker/LocalAI/compat-image.env \
  -f /home/yalt/Documents/Docker/LocalAI/compat/docker-compose.yml down
docker ps --filter name=localai-compat
curl -fsS http://127.0.0.1:11434/api/version
df -h /
nvidia-smi --query-gpu=name,memory.total,memory.used,memory.free --format=csv
~~~

The compatibility image, fresh artifacts, model YAMLs, and redacted evidence remain for reproducibility. Do not run docker system prune, remove image layers, delete fresh artifacts, or remove Ollama models.

---

### Task 6: Record results, run review, and stop at the phase boundary

**Files:**

- Create: docs/superpowers/results/2026-08-27-ollama-compatibility-feature-gates.md
- Modify: deploy/localai/README.md only to link the compatibility test and clarify that no cutover occurred

**Interfaces:**

- Consumes: redacted remote verification output, source/image/backend identities, and the postflight Ollama check.
- Produces: an auditable result that distinguishes route-contract failures, model capability failures, and 32K hardware-envelope limits.

- [ ] **Step 1: Write the redacted results ledger**

Record:

- LocalAI source commit, runtime image digest, custom image ID, builder image digests, and llama.cpp backend digest;
- fresh artifact paths, sizes, SHA-256 values, and projector identity;
- pass/fail for every embedding route and invalid-input class;
- /api/show name/model resolution and discovery results;
- five-repetition tool and structured-output counts per model and API family;
- vision fixture results for Qwen and the GPT-OSS negative control;
- 8K/10K/32K context result per model, including effective context evidence and any OUTSIDE-ENVELOPE classification;
- Ollama pre/post health, unchanged port bindings, GPU memory, disk free space, and the stopped compatibility container.

Do not paste raw prompts, generated answers, vectors, request bodies, or authorization data.

- [ ] **Step 2: Verify acceptance criteria against evidence**

Mark the phase route-compatible only if /api/embeddings is singular and strict, /api/embed remains plural/batch-capable, /v1/embeddings remains valid, and tagged /api/show works through both request keys. Mark each model capability separately. Treat any missing evidence as unverified, not as a pass.

- [ ] **Step 3: Send the non-trivial implementation to Terra for read-only review**

After all edits and tests are complete, pause editing and send the diff plus the result ledger to the reviewer (Terra). Terra must review:

- patch scope and upstream commit pin;
- exact legacy/modern embedding separation;
- tagged lookup behavior;
- build pinning and local image identity reproducibility;
- Compose isolation and rollback safety;
- redaction and context no-fit-down assertions;
- test evidence versus acceptance criteria.

Do not run the reviewer concurrently with an editing agent, and do not apply reviewer changes until the review has returned.

- [ ] **Step 4: Close the phase without cutover or cleanup**

The final handoff must state which gates passed, which are blocked, and whether 32K was verified or outside the 24 GiB envelope. It must explicitly state that production Ollama remains on 11434, no consumer changed, and no model/tag was removed. A later port cutover or further cleanup requires a new approved plan.

---

## Self-review checklist

- The approved adapter contract is covered by Task 1 and Task 4: modern /api/embed remains plural/batch, legacy /api/embeddings is scalar/singular/strict, and /v1/embeddings is unchanged.
- Tagged /api/show resolution is tested through both name and model, with :latest fallback and unknown-tag rejection.
- Tools, strict structured output, JSON mode, vision, GPT-OSS image rejection, discovery, framing, cancellation, stop, unload, and invalid-request behavior are explicit gates.
- Context qualification is fail-closed at 8192, 10240, and 32768 when request-correlated allocation evidence is unavailable; no tier is promoted from shared GPU/container snapshots or silently fit-down behavior.
- The build is source-pinned, runtime-pinned, backend-pinned, and records a local runnable tag plus an immutable image ID; the custom service has no stable-port binding.
- The fresh Qwen3.6 projector is downloaded from an immutable upstream revision and hash-checked before use.
- No task changes production Ollama, deletes a blob, removes a model, changes consumers, or cuts over port 11434.
- No unspecified implementation work remains: every task names its files, commands, assertions, and evidence output.
