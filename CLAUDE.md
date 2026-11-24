# Nollama

Shared conventions (`base`, `agent-tool`, `web-service`), git authority, and the verify command are declared in `.fleet.json` and auto-loaded by the global `SessionStart` hook.

## Notes

- Ollama-compatible local inference service built as a unified patch against pinned LocalAI v4.9.0 (`deploy/localai/compat/patches/localai-v4.9.0-ollama-compat.patch`).
- Do not vendor upstream LocalAI source into this repo.
- See [README.md](README.md) for `build-patched-image.sh`, `test-chat-patch.sh`, and `feature-gates.sh`.
