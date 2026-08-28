#!/usr/bin/env bash
set -euo pipefail

readonly IMAGE_TAG="localai-compat:v4.9.0-ollama-compat"
readonly IMAGE_ID="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
wrapper="${script_dir}/start-compat.sh"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/localai-start-compat-test.XXXXXX")"
fake_bin="${test_dir}/bin"
env_file="${test_dir}/compat-image.env"
command_log="${test_dir}/docker-commands.log"
container_image_file="${test_dir}/container-image-id"

cleanup() {
  rm -rf "$test_dir"
}
trap cleanup EXIT

mkdir -p "$fake_bin"
cat >"${fake_bin}/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >>"$FAKE_DOCKER_COMMAND_LOG"

case "${1:-}" in
  image)
    printf '%s\n' "$FAKE_IMAGE_ID"
    ;;
  inspect)
    if [[ "$*" == *"{{.Image}}"* ]]; then
      cat "$FAKE_CONTAINER_IMAGE_FILE"
    elif [[ "$*" == *"{{.State.Status}}"* ]]; then
      printf '%s\n' running
    else
      printf 'Unexpected docker inspect invocation: %s\n' "$*" >&2
      exit 1
    fi
    ;;
  compose)
    case " $* " in
      *' config '* )
        ;;
      *' up '* )
        printf '%s\n' "$FAKE_CONTAINER_IMAGE_ID" >"$FAKE_CONTAINER_IMAGE_FILE"
        ;;
      *' down '* )
        rm -f "$FAKE_CONTAINER_IMAGE_FILE"
        ;;
      *)
        printf 'Unexpected docker compose invocation: %s\n' "$*" >&2
        exit 1
        ;;
    esac
    ;;
  *)
    printf 'Unexpected docker invocation: %s\n' "$*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${fake_bin}/docker"

cat >"$env_file" <<EOF
LOCALAI_COMPAT_IMAGE=${IMAGE_TAG}
LOCALAI_COMPAT_IMAGE_ID=${IMAGE_ID}
LOCALAI_SOURCE_COMMIT=f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e
EOF

export PATH="${fake_bin}:$PATH"
export FAKE_DOCKER_COMMAND_LOG="$command_log"
export FAKE_CONTAINER_IMAGE_FILE="$container_image_file"
export FAKE_IMAGE_ID="$IMAGE_ID"
export FAKE_CONTAINER_IMAGE_ID="$IMAGE_ID"

IMAGE_ENV_FILE="$env_file" "$wrapper" >/dev/null
grep -F -- 'compose' "$command_log" | grep -F -- 'up -d' >/dev/null || {
  printf 'FAIL: wrapper did not start Compose\n' >&2
  exit 1
}
[[ "$(cat "$container_image_file")" == "$IMAGE_ID" ]] || {
  printf 'FAIL: happy-path container identity was not retained\n' >&2
  exit 1
}

: >"$command_log"
export FAKE_CONTAINER_IMAGE_ID="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
set +e
IMAGE_ENV_FILE="$env_file" "$wrapper" >/dev/null 2>"${test_dir}/mismatch.err"
wrapper_rc=$?
set -e
[[ "$wrapper_rc" -ne 0 ]] || {
  printf 'FAIL: wrapper accepted a mismatched container image\n' >&2
  exit 1
}
grep -F -- 'compose' "$command_log" | grep -F -- 'down' >/dev/null || {
  printf 'FAIL: wrapper did not tear down after identity mismatch\n' >&2
  exit 1
}
[[ ! -e "$container_image_file" ]] || {
  printf 'FAIL: mismatched compatibility container was left running\n' >&2
  exit 1
}

printf 'PASS: compatibility start identity and mismatch teardown\n'
