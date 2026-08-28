#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
config_dir="${script_dir}/models"
compose_file="${script_dir}/docker-compose.yml"

qwen_count=0
gpt_count=0
embedding_count=0
projector_count=0
model_reference_count=0

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

for config in "${config_dir}"/*.yaml; do
  while IFS=$'\t' read -r key value; do
    [[ -n "${key}" ]] || continue
    [[ "${value}" != /* ]] || fail "${config##*/} uses an absolute ${key} path: ${value}"
    [[ "${value}" != *..* ]] || fail "${config##*/} uses a parent traversal in ${key}: ${value}"

    case "${key}" in
      model)
        model_reference_count=$((model_reference_count + 1))
        case "${value}" in
          Qwen3.6-27B-Q4_K_M.gguf)
            qwen_count=$((qwen_count + 1))
            ;;
          gpt-oss-20b-MXFP4.gguf)
            gpt_count=$((gpt_count + 1))
            ;;
          mxbai-embed-large.gguf)
            embedding_count=$((embedding_count + 1))
            ;;
          *)
            fail "${config##*/} references unexpected model file: ${value}"
            ;;
        esac
        ;;
      mmproj)
        [[ "${value}" == mmproj-Qwen3.6-27B-BF16.gguf ]] || \
          fail "${config##*/} references unexpected projector file: ${value}"
        projector_count=$((projector_count + 1))
        ;;
      *)
        fail "${config##*/} contains an unexpected model reference key: ${key}"
        ;;
    esac
  done < <(
    sed -nE 's/^[[:space:]]*(model|mmproj):[[:space:]]*"?([^"#[:space:]]+)"?[[:space:]]*$/\1\t\2/p' \
      "${config}"
  )
done

[[ "${model_reference_count}" -eq 9 ]] || \
  fail "expected 9 model references, found ${model_reference_count}"
[[ "${qwen_count}" -eq 4 ]] || fail "expected 4 Qwen model references, found ${qwen_count}"
[[ "${gpt_count}" -eq 4 ]] || fail "expected 4 GPT-OSS model references, found ${gpt_count}"
[[ "${embedding_count}" -eq 1 ]] || \
  fail "expected 1 embedding model reference, found ${embedding_count}"
[[ "${projector_count}" -eq 1 ]] || \
  fail "expected 1 projector reference, found ${projector_count}"

grep -Eq '^[[:space:]]*-[[:space:]]+/opt/localai/compat-models:/models:ro[[:space:]]*$' \
  "${compose_file}" || fail 'Compose must retain the read-only /models mount'
if grep -Eq '^[[:space:]]*-[[:space:]]+.*:(/fresh|/retained-models):' "${compose_file}"; then
  fail 'Compose must not mount external model roots'
fi

printf 'PASS: model references stay within the LocalAI model root\n'
