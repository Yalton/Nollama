#!/usr/bin/env bash
set -euo pipefail

readonly DEFAULT_ENV_FILE="/tmp/localai-compat-image.env"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
compose_file="${script_dir}/docker-compose.yml"
env_file="${IMAGE_ENV_FILE:-$DEFAULT_ENV_FILE}"

usage() {
  printf 'Usage: %s [--env-file PATH]\n' "${0##*/}" >&2
}

if [[ $# -gt 0 ]]; then
  if [[ $# -ne 2 || $1 != "--env-file" ]]; then
    usage
    exit 2
  fi
  env_file="$2"
fi

if [[ ! -r "$compose_file" ]]; then
  printf 'Missing compatibility Compose file: %s\n' "$compose_file" >&2
  exit 1
fi
if [[ ! -r "$env_file" ]]; then
  printf 'Missing compatibility image environment file: %s\n' "$env_file" >&2
  exit 1
fi

read_env_value() {
  local key="$1"
  local value

  value="$(awk -F= -v key="$key" '
    $1 == key {
      value = $0
      sub(/^[^=]*=/, "", value)
      sub(/[[:space:]]+$/, "", value)
      count++
    }
    END {
      if (count != 1) {
        exit 1
      }
      print value
    }
  ' "$env_file")" || {
    printf 'Expected exactly one %s entry in %s.\n' "$key" "$env_file" >&2
    exit 1
  }
  printf '%s\n' "$value"
}

image_tag="$(read_env_value LOCALAI_COMPAT_IMAGE)"
expected_id="$(read_env_value LOCALAI_COMPAT_IMAGE_ID)"

if [[ -z "$image_tag" || ! "$expected_id" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  printf 'Invalid compatibility image identity in %s.\n' "$env_file" >&2
  exit 1
fi

actual_id="$(docker image inspect --format '{{.Id}}' "$image_tag")"
if [[ "$actual_id" != "$expected_id" ]]; then
  printf 'Compatibility image identity mismatch for %s: got %s, expected %s.\n' \
    "$image_tag" "$actual_id" "$expected_id" >&2
  exit 1
fi

docker compose --env-file "$env_file" -f "$compose_file" config >/dev/null

started=1
cleanup_on_failure() {
  local exit_code=$?
  if (( exit_code != 0 && started == 1 )); then
    docker compose --env-file "$env_file" -f "$compose_file" down >/dev/null 2>&1 || :
  fi
  exit "$exit_code"
}
trap cleanup_on_failure EXIT

docker compose --env-file "$env_file" -f "$compose_file" up -d

container_image_id="$(docker inspect --format '{{.Image}}' localai-compat)"
if [[ "$container_image_id" != "$expected_id" ]]; then
  printf 'Compatibility container identity mismatch: got %s, expected %s.\n' \
    "$container_image_id" "$expected_id" >&2
  exit 1
fi

container_status="$(docker inspect --format '{{.State.Status}}' localai-compat)"
if [[ "$container_status" != "running" ]]; then
  printf 'Compatibility container is not running: %s.\n' "$container_status" >&2
  exit 1
fi

trap - EXIT
printf 'Started %s with image %s.\n' "$image_tag" "$expected_id"
