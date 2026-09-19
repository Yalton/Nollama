# Cutover and rollback

Replacing the Ollama instance on port `11434` with this service. Nothing here
is automated on purpose: each step is reversible and the rollback is a single
command that puts the original service back.

## Before cutting over

| Check | Why |
| --- | --- |
| Model name parity | every name clients reference must resolve, or those clients break |
| Each model loads and generates | a name in `/api/tags` is not proof it runs |
| Performance parity | a model that spills to CPU roughly halves throughput |
| Gate run on the final configuration | the config that ships is the config that was tested |
| Ollama container present but stopped | this is the rollback |

## Model provisioning

Models are served from Ollama's own content-addressed blob store, mounted
read-only, with a symlink per model in the model directory:

~~~bash
ln -s /ollama-blobs/sha256-<digest> /opt/localai/compat-models/<stem>.gguf
~~~

The symlink dangles on the host and resolves inside the container, which is
the only place it is read. Nothing is copied, and the blob store cannot be
written to. Generation parameters come from each model's own `params` layer so
behaviour matches the instance being replaced.

## Cutover

~~~bash
# 1. Stop the current Ollama service, keeping the container so it can return
docker compose -f /home/yalt/Documents/Docker/Ollama/docker-compose.yml down

# 2. Point this service at the vacated port, with a production restart policy
cat >> "$ENV_FILE" <<'ENV'
LOCALAI_COMPAT_PORT=11434
LOCALAI_COMPAT_BIND=0.0.0.0
LOCALAI_RESTART_POLICY=unless-stopped
LOCALAI_MODELS_MOUNT_MODE=ro
LOCALAI_OLLAMA_BLOBS=/opt/ollama/models/blobs
ENV

bash deploy/localai/compat/start-compat.sh --env-file "$ENV_FILE"

# 3. Verify before trusting it
curl -fsS http://192.168.50.210:11434/api/version
curl -fsS http://192.168.50.210:11434/api/tags | jq -r '.models[].name' | sort
~~~

## Rollback

~~~bash
docker compose -f "$COMPAT_DIR/docker-compose.yml" --env-file "$ENV_FILE" down
docker compose -f /home/yalt/Documents/Docker/Ollama/docker-compose.yml up -d
curl -fsS http://192.168.50.210:11434/api/version
~~~

Ollama's model store is never written by this service: the blob mount is
read-only and models are provisioned by the operator. Rollback therefore
restores the previous state exactly, with no data to reconcile.

## Accepted limitations

Cutting over means accepting these. Each is a backend constraint, not a
configuration choice, and each was verified against a newer backend build
before being accepted.

| Limitation | Effect |
| --- | --- |
| `qwen3-vl` and `llava` are not served | `qwen3-vl`'s GGUF targets Ollama's own engine (`key not found in model: qwen3vl.rope.dimension_sections`); both were dropped by the operator on 2026-09-18. A client naming either gets a 404 |
| Context sizes are explicit here | Ollama derives a default from VRAM (32768 on this card); here each model has a measured ceiling, reported by `/api/show`. A prompt beyond it is refused with an explicit error, never truncated |

`qwen3-vl` was retested against the `master` backend build published
2026-08-29 and is not fixed there. gpt-oss structured output was listed here
until 2026-09-18; it was a configuration defect, not a backend limit. See
`docs/superpowers/results/2026-09-18-nollama-context-and-gpt-oss.md`.
