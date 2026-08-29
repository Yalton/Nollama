#!/usr/bin/env bash
set -euo pipefail

readonly SOURCE_COMMIT="f7ad3f70eb5d8a0ddf80e08557f0d7df28cf032e"
readonly IMAGE_TAG="localai-compat:v4.9.0-ollama-compat"
readonly IMAGE_ID="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
readonly NODE_BUILDER_IMAGE="node@sha256:c0753125a3789977aefe869cbebccf70e3cfd7ea84ca48547458f02e4f1d7146"
readonly GO_BUILDER_IMAGE="golang@sha256:2a0ba12e116687098780d3ce700f9ce3cb340783779646aafbabed748fa6677c"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
build_script="${script_dir}/build-patched-image.sh"
compose_file="${script_dir}/docker-compose.yml"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/localai-build-script-test.XXXXXX")"
fake_bin="${test_dir}/bin"

cleanup() {
  rm -rf "$test_dir"
}
trap cleanup EXIT

mkdir -p "$fake_bin"

cat >"${fake_bin}/df" <<'EOF'
#!/usr/bin/env bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake 100000000 1 60000000 1%% /\n'
EOF

cat >"${fake_bin}/git" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ \${1:-} == clone ]]; then
  mkdir -p "\${!#}"
elif [[ \${1:-} == -C && \${3:-} == rev-parse ]]; then
  printf '%s\n' '$SOURCE_COMMIT'
fi
EOF

cat >"${fake_bin}/docker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
  pull)
    ;;
  buildx)
    printf '%s\n' "\$*" >>"\$TEST_DOCKER_BUILD_LOG"
    ;;
  image)
    image="\${!#}"
    case "\$image" in
      node:26-slim)
        printf '%s\n' 'node@sha256:1111111111111111111111111111111111111111111111111111111111111111'
        ;;
      golang:1.26.0-bookworm)
        printf '%s\n' 'golang@sha256:2222222222222222222222222222222222222222222222222222222222222222'
        ;;
      node@sha256:c0753125a3789977aefe869cbebccf70e3cfd7ea84ca48547458f02e4f1d7146)
        printf '%s\n' 'node@sha256:c0753125a3789977aefe869cbebccf70e3cfd7ea84ca48547458f02e4f1d7146'
        ;;
      golang@sha256:2a0ba12e116687098780d3ce700f9ce3cb340783779646aafbabed748fa6677c)
        printf '%s\n' 'golang@sha256:2a0ba12e116687098780d3ce700f9ce3cb340783779646aafbabed748fa6677c'
        ;;
      *)
        printf '%s\n' '$IMAGE_ID'
        ;;
    esac
    ;;
  run)
    if [[ " \$* " == *' --version '* ]]; then
      printf '%s\n' 'v4.9.0-compat'
    else
      printf '%s\n' '$SOURCE_COMMIT'
    fi
    ;;
  *)
    printf 'Unexpected docker invocation: %s\n' "\$*" >&2
    exit 1
    ;;
esac
EOF

real_docker="$(command -v docker)"
real_mv="$(command -v mv)"
cat >"${fake_bin}/mv" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "${2:-}" >>"$TEST_MV_LOG"
if [[ ${2:-} == /tmp/localai-compat-image.env ]]; then
  exec "$TEST_REAL_MV" "$1" "$TEST_DEFAULT_CAPTURE"
fi
exec "$TEST_REAL_MV" "$@"
EOF

chmod +x "${fake_bin}/df" "${fake_bin}/git" "${fake_bin}/docker" "${fake_bin}/mv"

export PATH="${fake_bin}:$PATH"
export TEST_REAL_MV="$real_mv"
export TEST_MV_LOG="${test_dir}/mv-targets.log"
export TEST_DEFAULT_CAPTURE="${test_dir}/default.env"
export TEST_DOCKER_BUILD_LOG="${test_dir}/docker-build-args.log"

assert_env_file() {
  local path="$1"

  if [[ ! -f "$path" ]]; then
    printf 'FAIL: expected env file at %s\n' "$path" >&2
    exit 1
  fi
  grep -Fx "LOCALAI_COMPAT_IMAGE=${IMAGE_TAG}" "$path" >/dev/null
  grep -Fx "LOCALAI_COMPAT_IMAGE_ID=${IMAGE_ID}" "$path" >/dev/null
  grep -Fx "LOCALAI_SOURCE_COMMIT=${SOURCE_COMMIT}" "$path" >/dev/null
}

env_destination="${test_dir}/from-environment/compat-image.env"
IMAGE_ENV_FILE="$env_destination" "$build_script" >/dev/null
assert_env_file "$env_destination"

grep -F -- "--build-arg UI_IMAGE=${NODE_BUILDER_IMAGE}" "$TEST_DOCKER_BUILD_LOG" >/dev/null || {
  printf 'FAIL: build did not use the recorded Node builder digest\n' >&2
  exit 1
}
grep -F -- "--build-arg GO_IMAGE=${GO_BUILDER_IMAGE}" "$TEST_DOCKER_BUILD_LOG" >/dev/null || {
  printf 'FAIL: build did not use the recorded Go builder digest\n' >&2
  exit 1
}

compose_config="${test_dir}/compose-config.json"
"$real_docker" compose --env-file "$env_destination" \
  -f "$compose_file" config --format json >"$compose_config"
jq -e --arg image_tag "$IMAGE_TAG" '
  .services["localai-compat"] as $service
  | ($service.image == $image_tag)
  and ($service.pull_policy == "never")
  and ($service.container_name == "localai-compat")
  and ($service.volumes | any(
      .source == "/opt/localai/backends"
      and .target == "/backends"
      and .read_only == true
    ))
  # The default bind must stay loopback: reaching it from another container
  # is an explicit operator choice, not something that drifts open.
  and ($service.ports | (
      length == 1
      and .[0].host_ip == "127.0.0.1"
      and .[0].published == "11435"
      and .[0].target == 8080
    ))
  and ($service.environment.LOCALAI_MAX_ACTIVE_BACKENDS == "1")
  # Pull writes into /models, so both switches must default to the safe side:
  # the route refused, and the model mount read-only.
  and ($service.environment.LOCALAI_OLLAMA_ENABLE_PULL == "false")
  and ($service.volumes | any(
      .target == "/models" and .read_only == true
    ))
  and ($service.environment.LOCALAI_MAX_CONCURRENT_BACKEND_REQUESTS == "1")
' "$compose_config" >/dev/null

environment_destination="${test_dir}/must-not-win.env"
cli_destination="${test_dir}/from-cli/compat-image.env"
IMAGE_ENV_FILE="$environment_destination" \
  "$build_script" --env-file "$cli_destination" >/dev/null
assert_env_file "$cli_destination"
if [[ -e "$environment_destination" ]]; then
  printf 'FAIL: IMAGE_ENV_FILE overrode explicit --env-file\n' >&2
  exit 1
fi

unset IMAGE_ENV_FILE
"$build_script" >/dev/null
assert_env_file "$TEST_DEFAULT_CAPTURE"
if [[ "$(tail -n 1 "$TEST_MV_LOG")" != /tmp/localai-compat-image.env ]]; then
  printf 'FAIL: default env-file destination changed\n' >&2
  exit 1
fi

printf 'PASS: env-file precedence is CLI, environment, default\n'
