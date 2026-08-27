#!/usr/bin/env bash
# Redacted LocalAI compatibility gate harness. Request and response bodies are
# deliberately confined to a temporary directory and are removed on exit.
set -euo pipefail

if [[ ${1:-} == --self-test ]]; then
  self_test=1
elif (( $# != 1 )); then
  printf 'usage: %s BASE_URL\n' "$0" >&2
  exit 64
else
  self_test=0
fi

base_url=$(printf '%s' "${1:-}" | sed 's:/*$::')
curl_max_time=${CURL_MAX_TIME:-600}
results_dir=${RESULTS_DIR:-"$PWD/localai-feature-gates-results"}
container_name=${CONTAINER_NAME:-localai-compat}
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
tmp_root=$(mktemp -d)
umask 077
trap 'rm -rf "$tmp_root"' EXIT

[[ $curl_max_time =~ ^[0-9]+$ ]] || {
  printf 'CURL_MAX_TIME must be an integer number of seconds\n' >&2
  exit 64
}

for required_command in curl jq convert base64 awk; do
  command -v "$required_command" >/dev/null 2>&1 || {
    printf '%s is required\n' "$required_command" >&2
    exit 69
  }
done

if (( self_test == 0 )); then
  mkdir -p "$results_dir"
  run_id=$(date -u +%Y%m%dT%H%M%SZ)
  tsv_summary="$results_dir/compat-feature-gates-$run_id.tsv"
  json_summary="$results_dir/compat-feature-gates-$run_id.json"
  printf 'gate\tmodel\troute\tattempt\tstatus\tlatency_ms\tresponse_keys\tvector_dimensions\ttoken_count\teffective_context\terror_class\n' \
    > "$tsv_summary"
fi

blocked_count=0
outside_envelope_count=0
HTTP_STATUS=000
HTTP_LATENCY_MS=0

body_keys() {
  local body=$1
  if [[ -s $body ]] && jq -s -e 'all(.[]; type == "object")' "$body" >/dev/null 2>&1; then
    jq -s -r 'map(keys) | flatten | unique | join(",")' "$body"
  else
    printf '%s' '-'
  fi
}

record_result() {
  local gate=$1 model=$2 route=$3 attempt=$4 status=$5 latency_ms=$6
  local response_keys=$7 vector_dimensions=$8 token_count=$9 effective_context=${10}
  local error_class=${11}

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$gate" "$model" "$route" "$attempt" "$status" "$latency_ms" \
    "$response_keys" "$vector_dimensions" "$token_count" "$effective_context" \
    "$error_class" >> "$tsv_summary"

  case $status in
    PASS)
      printf 'PASS %s model=%s route=%s attempt=%s\n' "$gate" "$model" "$route" "$attempt"
      ;;
    OUTSIDE-ENVELOPE)
      outside_envelope_count=$((outside_envelope_count + 1))
      printf 'OUTSIDE-ENVELOPE %s model=%s route=%s attempt=%s\n' "$gate" "$model" "$route" "$attempt"
      ;;
    BLOCKED)
      blocked_count=$((blocked_count + 1))
      printf 'BLOCKED %s model=%s route=%s attempt=%s error_class=%s\n' \
        "$gate" "$model" "$route" "$attempt" "$error_class"
      ;;
    *)
      printf 'invalid result status: %s\n' "$status" >&2
      exit 70
      ;;
  esac
}

write_json_summary() {
  jq -Rn '
    [inputs | split("\\t") |
      {
        gate: .[0], model: .[1], route: .[2], attempt: .[3], status: .[4],
        latency_ms: .[5], response_keys: .[6], vector_dimensions: .[7],
        token_count: .[8], effective_context: .[9], error_class: .[10]
      }
    ]
  ' < <(tail -n +2 "$tsv_summary") > "$json_summary"
}

finish() {
  write_json_summary
  if (( blocked_count > 0 )); then
    printf 'BLOCKED summary blocked=%s outside_envelope=%s\n' "$blocked_count" "$outside_envelope_count"
    return 1
  fi
  printf 'PASS summary outside_envelope=%s\n' "$outside_envelope_count"
  return 0
}

request() {
  local method=$1 route=$2 request_body=$3 response_body=$4
  local curl_meta curl_rc
  if [[ $method == GET ]]; then
    if curl_meta=$(curl -sS --connect-timeout 5 --max-time "$curl_max_time" \
      -o "$response_body" -w '%{http_code} %{time_total}' "$base_url$route" \
      2>>"$tmp_root/curl-errors"); then
      curl_rc=0
    else
      curl_rc=$?
    fi
  else
    if curl_meta=$(curl -sS --connect-timeout 5 --max-time "$curl_max_time" \
      -H 'Content-Type: application/json' --data-binary "@$request_body" \
      -o "$response_body" -w '%{http_code} %{time_total}' "$base_url$route" \
      2>>"$tmp_root/curl-errors"); then
      curl_rc=0
    else
      curl_rc=$?
    fi
  fi

  HTTP_STATUS=000
  HTTP_LATENCY_MS=0
  if [[ $curl_meta =~ ^[0-9]{3}' ' ]]; then
    HTTP_STATUS=${curl_meta%% *}
    HTTP_LATENCY_MS=$(awk -v seconds="${curl_meta#* }" 'BEGIN { printf "%.0f", seconds * 1000 }')
  fi
  [[ $curl_rc -eq 0 ]]
}

request_expect_2xx() {
  local method=$1 route=$2 request_body=$3 response_body=$4
  request "$method" "$route" "$request_body" "$response_body" || return 1
  [[ $HTTP_STATUS =~ ^2[0-9][0-9]$ ]]
}

request_expect_4xx() {
  local method=$1 route=$2 request_body=$3 response_body=$4
  request "$method" "$route" "$request_body" "$response_body" || return 1
  [[ $HTTP_STATUS =~ ^4[0-9][0-9]$ ]] || return 1
  jq -e 'type == "object" and has("error")' "$response_body" >/dev/null
}

error_class() {
  local body=$1
  if jq -e '(.error // .message // "" | tostring | test("image|vision|modality"; "i"))' "$body" >/dev/null 2>&1; then
    printf '%s' 'unsupported_modality'
  elif jq -e '(.error // .message // "" | tostring | test("oom|out of memory|cuda|allocation|kv"; "i"))' "$body" >/dev/null 2>&1; then
    printf '%s' 'resource_exhausted'
  elif [[ $HTTP_STATUS == 000 ]]; then
    printf '%s' 'transport_failure'
  elif [[ $HTTP_STATUS =~ ^5 ]]; then
    printf '%s' 'server_error'
  elif [[ $HTTP_STATUS =~ ^4 ]]; then
    printf '%s' 'client_error'
  else
    printf '%s' 'contract_failure'
  fi
}

record_body_result() {
  local gate=$1 model=$2 route=$3 attempt=$4 status=$5 body=$6
  local vector_dimensions=$7 token_count=$8 effective_context=$9 error=${10}
  record_result "$gate" "$model" "$route" "$attempt" "$status" "$HTTP_LATENCY_MS" \
    "$(body_keys "$body")" "$vector_dimensions" "$token_count" "$effective_context" "$error"
}

assert_stream_ndjson() {
  local body=$1
  [[ -s $body ]] || return 1
  jq -e . "$body" >/dev/null 2>&1
  tail -n 1 "$body" | jq -e '.done == true' >/dev/null
}

assert_stream_sse() {
  local body=$1
  [[ -s $body ]] && grep -Eq '^data: \[DONE\][[:space:]]*$' "$body"
}

assert_normal_native_completion() {
  local body=$1
  jq -e '.done == true and (.message.content | type == "string")' "$body" >/dev/null
}

assert_normal_openai_completion() {
  local body=$1
  jq -e '(.choices | type == "array") and (.choices | length > 0) and (.choices[0].message.content | type == "string")' \
    "$body" >/dev/null
}

assert_stop_completion() {
  local body=$1 marker=$2 before_marker=$3 after_marker=$4
  jq -e --arg marker "$marker" --arg before_marker "$before_marker" --arg after_marker "$after_marker" '
    (.done == true) and (.done_reason == "stop") and
    (.message.content | type == "string") and
    (.message.content | contains($before_marker)) and
    ((.message.content | contains($marker)) | not) and
    ((.message.content | contains($after_marker)) | not)
  ' "$body" >/dev/null
}

assert_numeric_vectors() {
  local body=$1 shape=$2 expected_vectors=$3
  jq -e --arg shape "$shape" --argjson expected_vectors "$expected_vectors" '
    (if $shape == "embeddings" then .embeddings
     elif $shape == "legacy" then [.embedding]
     else [.data[0].embedding]
     end) as $vectors |
    (($vectors | type == "array") and
     ($vectors | length == $expected_vectors) and
     ($vectors | all(.[]; type == "array" and length == 1024 and all(.[]; type == "number"))))
  ' "$body" >/dev/null
}

stream_request_is_active() {
  local pid=$1 body=$2 line
  kill -0 "$pid" 2>/dev/null || return 1
  [[ -s $body ]] || return 1
  while IFS= read -r line; do
    jq -e '.done != true' <<<"$line" >/dev/null 2>&1 && return 0
  done < "$body"
  return 1
}

wait_for_active_stream() {
  local pid=$1 body=$2 deadline=$((SECONDS + 30))
  while (( SECONDS < deadline )); do
    if stream_request_is_active "$pid" "$body"; then
      return 0
    fi
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.2
  done
  return 1
}

cancel_stream_request() {
  local pid=$1 body=$2 wait_rc
  CANCELLATION_ACTIVE=0
  CANCELLATION_SENT=0
  CANCELLATION_TERMINATED=0
  if stream_request_is_active "$pid" "$body"; then
    CANCELLATION_ACTIVE=1
  fi
  if (( CANCELLATION_ACTIVE == 1 )) && kill -TERM "$pid" 2>/dev/null; then
    CANCELLATION_SENT=1
  fi
  if (( CANCELLATION_SENT == 1 )); then
    if wait "$pid" 2>/dev/null; then
      wait_rc=0
    else
      wait_rc=$?
    fi
    if (( wait_rc != 0 )); then
      CANCELLATION_TERMINATED=1
    fi
  fi
  (( CANCELLATION_ACTIVE == 1 && CANCELLATION_SENT == 1 && CANCELLATION_TERMINATED == 1 ))
}

write_native_tool_payload() {
  local model=$1 output=$2
  jq -n --arg model "$model" '
    {model:$model, stream:false, think:false,
     messages:[{role:"user",content:"Call get_weather for Madison, Wisconsin. Do not answer directly."}],
     tools:[{type:"function",function:{name:"get_weather",description:"Get the current weather for a city.",parameters:{type:"object",properties:{city:{type:"string"}},required:["city"],additionalProperties:false}}}],
     options:{temperature:0}}
  ' > "$output"
}

write_openai_tool_payload() {
  local model=$1 output=$2
  jq -n --arg model "$model" '
    {model:$model, stream:false, temperature:0,
     messages:[{role:"user",content:"Call get_weather for Madison, Wisconsin. Do not answer directly."}],
     tools:[{type:"function",function:{name:"get_weather",description:"Get the current weather for a city.",parameters:{type:"object",properties:{city:{type:"string"}},required:["city"],additionalProperties:false}}}]}
  ' > "$output"
}

assert_native_tool_call() {
  local body=$1
  jq -e '
    def argument_object:
      if type == "object" then . elif type == "string" then fromjson? else empty end;
    (.message.tool_calls | type == "array" and length > 0) and
    (.message.tool_calls[0] as $call |
      (($call.function.name // $call.name) == "get_weather") and
      ((($call.id? // $call.function.id? // null) as $call_id |
        ($call_id == null or ($call_id | type == "string" and length > 0)))) and
      (($call.function.arguments // $call.arguments | argument_object) as $args |
        ($args | type == "object" and (.city | type == "string")))) and
    ((.message.content // "") | tostring | test("<function=get_weather"; "i") | not)
  ' "$body" >/dev/null
}

assert_openai_tool_call() {
  local body=$1
  jq -e '
    (.choices | type == "array" and length > 0) and
    (.choices[0].message.tool_calls | type == "array" and length > 0) and
    (.choices[0].message.tool_calls[0] as $call |
      ($call.id | type == "string" and length > 0) and
      ($call.function.name == "get_weather") and
      ($call.function.arguments | fromjson? | type == "object" and (.city | type == "string"))) and
    ((.choices[0].message.content // "") | tostring | test("<function=get_weather"; "i") | not)
  ' "$body" >/dev/null
}

write_native_tool_followup() {
  local model=$1 first_response=$2 output=$3
  jq -n --arg model "$model" --slurpfile first "$first_response" '
    {model:$model, stream:false, think:false, options:{temperature:0},
     messages:[
       {role:"user",content:"Call get_weather for Madison, Wisconsin. Do not answer directly."},
       $first[0].message,
       {role:"tool",content:"{\"city\":\"Madison, Wisconsin\",\"condition\":\"clear\"}"}
     ]}
  ' > "$output"
}

write_openai_tool_followup() {
  local model=$1 first_response=$2 output=$3
  jq -n --arg model "$model" --slurpfile first "$first_response" '
    {model:$model, stream:false, temperature:0,
     messages:[
       {role:"user",content:"Call get_weather for Madison, Wisconsin. Do not answer directly."},
       $first[0].choices[0].message,
       {role:"tool",tool_call_id:$first[0].choices[0].message.tool_calls[0].id,
        content:"{\"city\":\"Madison, Wisconsin\",\"condition\":\"clear\"}"}
     ]}
  ' > "$output"
}

structured_schema='{"type":"object","properties":{"answer":{"type":"string"},"count":{"type":"integer"}},"required":["answer","count"],"additionalProperties":false}'

assert_structured_content() {
  local filter=$1 body=$2
  jq -e --arg filter "$filter" '
    (if $filter == "native" then .message.content else .choices[0].message.content end) as $content |
    ($content | fromjson?) as $value |
    (($content | type == "string") and
     ($content | test("```") | not) and
     ($value | type == "object" and (keys == ["answer", "count"]) and .answer == "OK" and (.count | type == "number" and floor == . and . == 42)))
  ' "$body" >/dev/null
}

write_native_structured_payload() {
  local model=$1 format=$2 output=$3
  if [[ $format == schema ]]; then
    jq -n --arg model "$model" --argjson schema "$structured_schema" '
      {model:$model,stream:false,think:false,format:$schema,options:{temperature:0},messages:[{role:"user",content:"Return the required JSON object."}]}
    ' > "$output"
  else
    jq -n --arg model "$model" --arg instruction 'Return exactly {"answer":"OK","count":42}.' '
      {model:$model,stream:false,think:false,format:"json",options:{temperature:0},messages:[{role:"user",content:$instruction}]}
    ' > "$output"
  fi
}

write_openai_structured_payload() {
  local model=$1 format=$2 output=$3
  if [[ $format == schema ]]; then
    jq -n --arg model "$model" --argjson schema "$structured_schema" '
      {model:$model,stream:false,temperature:0,messages:[{role:"user",content:"Return the required JSON object."}],response_format:{type:"json_schema",json_schema:{name:"answer_count",strict:true,schema:$schema}}}
    ' > "$output"
  else
    jq -n --arg model "$model" --arg instruction 'Return exactly {"answer":"OK","count":42}.' '
      {model:$model,stream:false,temperature:0,messages:[{role:"user",content:$instruction}],response_format:{type:"json_object"}}
    ' > "$output"
  fi
}

image_data_uri() {
  local image=$1
  printf 'data:image/png;base64,'
  base64 < "$image" | tr -d '\n'
}

write_native_vision_payload() {
  local image=$1 prompt=$2 output=$3
  jq -n --arg model 'qwen3.6:27b' --arg prompt "$prompt" --arg image "$(image_data_uri "$image" | sed 's#^data:image/png;base64,##')" '
    {model:$model,stream:false,think:false,options:{temperature:0},messages:[{role:"user",content:$prompt,images:[$image]}]}
  ' > "$output"
}

write_openai_vision_payload() {
  local model=$1 image=$2 prompt=$3 output=$4
  jq -n --arg model "$model" --arg prompt "$prompt" --arg image "$(image_data_uri "$image")" '
    {model:$model,stream:false,temperature:0,messages:[{role:"user",content:[{type:"text",text:$prompt},{type:"image_url",image_url:{url:$image}}]}]}
  ' > "$output"
}

assert_vision_answer() {
  local body=$1 protocol=$2 expected=$3
  jq -e --arg protocol "$protocol" --arg expected "$expected" '
    (if $protocol == "native" then .message.content else .choices[0].message.content end) as $content |
    ($content | ascii_downcase) as $lower |
    (($content | type == "string") and
     (if $expected == "red" then ($lower | test("red"))
      elif $expected == "alpha_42" then ($lower | test("alpha[[:space:]]*42"))
      else ($lower | test("red.{0,40}left|left.{0,40}red"))
      end))
  ' "$body" >/dev/null
}

write_filler() {
  local output=$1 word_count=$2 marker_a=$3 marker_b=$4 marker_c=$5
  local first middle third tail index
  first=$((word_count * 5 / 100))
  middle=$((word_count * 45 / 100))
  third=$((word_count * 45 / 100))
  tail=$((word_count - first - middle - third))
  : > "$output"
  for ((index = 0; index < first; index++)); do printf ' filler' >> "$output"; done
  printf ' %s' "$marker_a" >> "$output"
  for ((index = 0; index < middle; index++)); do printf ' filler' >> "$output"; done
  printf ' %s' "$marker_b" >> "$output"
  for ((index = 0; index < third; index++)); do printf ' filler' >> "$output"; done
  printf ' %s' "$marker_c" >> "$output"
  for ((index = 0; index < tail; index++)); do printf ' filler' >> "$output"; done
}

write_tokenize_payload() {
  local model=$1 prompt_file=$2 output=$3
  jq -n --arg model "$model" --rawfile prompt "$prompt_file" '{model:$model,prompt:$prompt}' > "$output"
}

token_count_from() {
  local body=$1
  jq -r 'if (.tokens | type) == "array" then (.tokens | length) else empty end' "$body"
}

capture_context_log_snapshot() {
  local label=$1 phase=$2 output="$tmp_root/$label-log-$phase.txt"
  if ! command -v docker >/dev/null 2>&1; then
    : > "$output"
    return 1
  fi
  if docker logs --timestamps "$container_name" > "$output" 2>>"$tmp_root/curl-errors"; then
    return 0
  fi
  : > "$output"
  return 1
}

capture_context_gpu_snapshot() {
  local label=$1 phase=$2 gpu_output="$tmp_root/$label-gpu-$phase.txt" apps_output="$tmp_root/$label-gpu-apps-$phase.txt"
  if ! command -v nvidia-smi >/dev/null 2>&1; then
    : > "$gpu_output"
    : > "$apps_output"
    return 1
  fi
  if ! nvidia-smi --query-gpu=memory.total,memory.used --format=csv,noheader > "$gpu_output" 2>/dev/null; then
    : > "$gpu_output"
    : > "$apps_output"
    return 1
  fi
  if ! nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader > "$apps_output" 2>/dev/null; then
    : > "$apps_output"
    return 1
  fi
  return 0
}

capture_context_baseline() {
  local label=$1 status=0 marker="$tmp_root/$label-snapshot-before.ok"
  if ! capture_context_log_snapshot "$label" before; then status=1; fi
  if ! capture_context_gpu_snapshot "$label" before; then status=1; fi
  if (( status == 0 )); then printf '%s\n' captured > "$marker"; else : > "$marker"; fi
  return "$status"
}

capture_context_post() {
  local label=$1 status=0 marker="$tmp_root/$label-snapshot-after.ok"
  if ! capture_context_log_snapshot "$label" after; then status=1; fi
  if ! capture_context_gpu_snapshot "$label" after; then status=1; fi
  if (( status == 0 )); then printf '%s\n' captured > "$marker"; else : > "$marker"; fi
  return "$status"
}

parse_context_log_delta() {
  local delta=$1 evidence=$2
  awk '
    {
      line=tolower($0)
      if (line ~ /oom|out of memory|cuda.*alloc|kv.*(fail|alloc)/) {
        print "backend_context_allocation_oom"
        next
      }
      if (line ~ /cpu.*(fallback|spill)|spill.*cpu|host memory/) {
        print "backend_context_cpu_spill"
        next
      }
      if (line !~ /n_ctx|context/) {
        next
      }
      if (line ~ /n_ctx/) {
        term_pos=index(line, "n_ctx")
        value=substr(line, term_pos + length("n_ctx"))
        sub(/^[^0-9]*/, "", value)
        if (match(value, /^[0-9]+/)) print "backend_context_n_ctx=" substr(value, RSTART, RLENGTH)
      } else {
        term_pos=index(line, "context")
        value=substr(line, term_pos + length("context"))
        sub(/^[^0-9]*/, "", value)
        if (match(value, /^[0-9]+/)) print "backend_context_context=" substr(value, RSTART, RLENGTH)
      }
    }
  ' "$delta" > "$evidence"
}

gpu_snapshot_numeric() {
  local snapshot=$1
  awk -F, '
    {
      total=$1
      used=$2
      gsub(/[^0-9]/, "", total)
      gsub(/[^0-9]/, "", used)
      if ($1 ~ /MiB/ && $2 ~ /MiB/ && total ~ /^[0-9]+$/ && used ~ /^[0-9]+$/) found=1
    }
    END { exit found ? 0 : 1 }
  ' "$snapshot"
}

capture_context_evidence() {
  local label=$1 tier=$2
  local before="$tmp_root/$label-log-before.txt" after="$tmp_root/$label-log-after.txt"
  local delta="$tmp_root/$label-log-new.txt" evidence="$tmp_root/$label-context.log"
  local before_size after_size

  [[ -s $tmp_root/$label-snapshot-before.ok && -s $tmp_root/$label-snapshot-after.ok ]] || return 1
  [[ -f $before && -f $after ]] || return 1
  before_size=$(wc -c < "$before")
  after_size=$(wc -c < "$after")
  if (( after_size < before_size )); then
    : > "$evidence"
    return 1
  fi
  if (( before_size > 0 )) && ! cmp -n "$before_size" "$before" "$after" >/dev/null 2>&1; then
    : > "$evidence"
    return 1
  fi
  if (( after_size <= before_size )); then
    : > "$evidence"
    return 1
  fi
  if ! tail -c "+$((before_size + 1))" "$after" > "$delta"; then
    : > "$evidence"
    return 1
  fi
  [[ -s $delta ]] || { : > "$evidence"; return 1; }
  parse_context_log_delta "$delta" "$evidence"

  [[ -s $evidence ]] || return 1
  grep -Eq "^backend_context_(n_ctx|context)=${tier}$" "$evidence" || return 1
  grep -Eq '^backend_context_allocation_oom$' "$evidence" && return 1
  grep -Eq '^backend_context_cpu_spill$' "$evidence" && return 1
  awk -F= -v expected="$tier" '
    /^backend_context_(n_ctx|context)=/ && $2 != expected { mismatch=1 }
    END { exit mismatch ? 1 : 0 }
  ' "$evidence" || return 1
  [[ -s $tmp_root/$label-gpu-before.txt && -s $tmp_root/$label-gpu-after.txt ]] || return 1
  gpu_snapshot_numeric "$tmp_root/$label-gpu-after.txt"
}

context_pass_allowed() {
  local execution_ok=$1 context_ok=$2 evidence_ok=$3 tokens_ok=$4
  (( execution_ok == 1 && context_ok == 1 && evidence_ok == 1 && tokens_ok == 1 ))
}

explicit_24gib_envelope() {
  local label=$1 body=$2
  grep -Eqi 'backend_context_allocation_oom|out of memory|cuda.*alloc|kv.*(fail|alloc)|oom' \
    "$tmp_root/$label-context.log" "$body" 2>/dev/null || return 1
  gpu_snapshot_numeric "$tmp_root/$label-gpu-after.txt" || return 1
  awk -F, '
    {
      value=$1
      gsub(/[^0-9]/, "", value)
      if (value >= 23000 && value <= 25000) found=1
    }
    END { exit found ? 0 : 1 }
  ' "$tmp_root/$label-gpu-after.txt"
}

gate_embeddings() {
  local model='mxbai-embed-large:latest' payload response case_name

  payload="$tmp_root/embed-modern-scalar.json"
  response="$tmp_root/embed-modern-scalar-response.json"
  jq -n --arg model "$model" '{model:$model,input:"redacted scalar embedding probe"}' > "$payload"
  if request_expect_2xx POST /api/embed "$payload" "$response" && assert_numeric_vectors "$response" embeddings 1; then
    record_body_result embeddings "$model" /api/embed 1 PASS "$response" 1024 - - -
  else
    record_body_result embeddings "$model" /api/embed 1 BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  payload="$tmp_root/embed-modern-batch.json"
  response="$tmp_root/embed-modern-batch-response.json"
  jq -n --arg model "$model" '{model:$model,input:["redacted batch one","redacted batch two"]}' > "$payload"
  if request_expect_2xx POST /api/embed "$payload" "$response" && assert_numeric_vectors "$response" embeddings 2; then
    record_body_result embeddings "$model" /api/embed 2 PASS "$response" '1024x2' - - -
  else
    record_body_result embeddings "$model" /api/embed 2 BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  payload="$tmp_root/embed-legacy-scalar.json"
  response="$tmp_root/embed-legacy-scalar-response.json"
  jq -n --arg model "$model" '{model:$model,prompt:"redacted legacy embedding probe"}' > "$payload"
  if request_expect_2xx POST /api/embeddings "$payload" "$response" && jq -e 'keys == ["embedding"]' "$response" >/dev/null && assert_numeric_vectors "$response" legacy 1; then
    record_body_result embeddings "$model" /api/embeddings 1 PASS "$response" 1024 - - -
  else
    record_body_result embeddings "$model" /api/embeddings 1 BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  payload="$tmp_root/embed-openai-scalar.json"
  response="$tmp_root/embed-openai-scalar-response.json"
  jq -n --arg model "$model" '{model:$model,input:"redacted OpenAI embedding probe"}' > "$payload"
  if request_expect_2xx POST /v1/embeddings "$payload" "$response" && assert_numeric_vectors "$response" openai 1; then
    record_body_result embeddings "$model" /v1/embeddings 1 PASS "$response" 1024 - - -
  else
    record_body_result embeddings "$model" /v1/embeddings 1 BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  for case_name in missing empty numeric array input; do
    payload="$tmp_root/embed-legacy-invalid-$case_name.json"
    response="$tmp_root/embed-legacy-invalid-$case_name-response.json"
    case $case_name in
      missing) jq -n --arg model "$model" '{model:$model}' > "$payload" ;;
      empty) jq -n --arg model "$model" '{model:$model,prompt:""}' > "$payload" ;;
      numeric) jq -n --arg model "$model" '{model:$model,prompt:42}' > "$payload" ;;
      array) jq -n --arg model "$model" '{model:$model,prompt:["not allowed"]}' > "$payload" ;;
      input) jq -n --arg model "$model" '{model:$model,input:"not accepted here"}' > "$payload" ;;
    esac
    if request_expect_4xx POST /api/embeddings "$payload" "$response"; then
      record_body_result embeddings "$model" /api/embeddings "$case_name" PASS "$response" - - - client_error
    else
      record_body_result embeddings "$model" /api/embeddings "$case_name" BLOCKED "$response" - - - "$(error_class "$response")"
    fi
  done
}

gate_show_and_aliases() {
  local model field payload response unknown tags models
  tags="$tmp_root/api-tags.json"
  models="$tmp_root/v1-models.json"
  if request_expect_2xx GET /api/tags /dev/null "$tags"; then :; fi
  if request_expect_2xx GET /v1/models /dev/null "$models"; then :; fi

  for model in 'qwen3.6:27b' 'gpt-oss:20b'; do
    for field in name model; do
      payload="$tmp_root/show-${model//:/-}-$field.json"
      response="$tmp_root/show-${model//:/-}-$field-response.json"
      jq -n --arg model "$model" --arg field "$field" '{($field):$model}' > "$payload"
      if request_expect_2xx POST /api/show "$payload" "$response" && jq -e 'has("details") and has("capabilities")' "$response" >/dev/null; then
        record_body_result show "$model" /api/show "$field" PASS "$response" - - - -
      else
        record_body_result show "$model" /api/show "$field" BLOCKED "$response" - - - "$(error_class "$response")"
      fi
    done

    if [[ -s $tags ]] && jq -e --arg model "$model" '(.models | type == "array") and any(.models[]; .name == $model)' "$tags" >/dev/null; then
      record_body_result discovery "$model" /api/tags 1 PASS "$tags" - - - -
    else
      record_body_result discovery "$model" /api/tags 1 BLOCKED "$tags" - - - contract_failure
    fi
    if [[ -s $models ]] && jq -e --arg model "$model" '(.data | type == "array") and any(.data[]; .id == $model)' "$models" >/dev/null; then
      record_body_result discovery "$model" /v1/models 1 PASS "$models" - - - -
    else
      record_body_result discovery "$model" /v1/models 1 BLOCKED "$models" - - - contract_failure
    fi

    unknown="${model%%:*}:not-latest"
    payload="$tmp_root/show-${model//:/-}-unknown.json"
    response="$tmp_root/show-${model//:/-}-unknown-response.json"
    jq -n --arg model "$unknown" '{name:$model}' > "$payload"
    if request_expect_4xx POST /api/show "$payload" "$response" && [[ $HTTP_STATUS == 404 ]]; then
      record_body_result show "$unknown" /api/show unknown_tag PASS "$response" - - - client_error
    else
      record_body_result show "$unknown" /api/show unknown_tag BLOCKED "$response" - - - "$(error_class "$response")"
    fi
  done
}

gate_tools() {
  local model protocol attempt payload first followup
  for model in 'qwen3.6:27b' 'gpt-oss:20b'; do
    for protocol in native openai; do
      for attempt in 1 2 3 4 5; do
        payload="$tmp_root/tools-$protocol-${model//:/-}-$attempt.json"
        first="$tmp_root/tools-$protocol-${model//:/-}-$attempt-first.json"
        followup="$tmp_root/tools-$protocol-${model//:/-}-$attempt-followup.json"
        if [[ $protocol == native ]]; then
          write_native_tool_payload "$model" "$payload"
          if request_expect_2xx POST /api/chat "$payload" "$first" && assert_native_tool_call "$first"; then
            record_body_result tools "$model" /api/chat "$attempt-first" PASS "$first" - - - -
            write_native_tool_followup "$model" "$first" "$payload"
            if request_expect_2xx POST /api/chat "$payload" "$followup" && assert_normal_native_completion "$followup"; then
              record_body_result tools "$model" /api/chat "$attempt-second" PASS "$followup" - - - -
            else
              record_body_result tools "$model" /api/chat "$attempt-second" BLOCKED "$followup" - - - "$(error_class "$followup")"
            fi
          else
            record_body_result tools "$model" /api/chat "$attempt-first" BLOCKED "$first" - - - "$(error_class "$first")"
          fi
        else
          write_openai_tool_payload "$model" "$payload"
          if request_expect_2xx POST /v1/chat/completions "$payload" "$first" && assert_openai_tool_call "$first"; then
            record_body_result tools "$model" /v1/chat/completions "$attempt-first" PASS "$first" - - - -
            write_openai_tool_followup "$model" "$first" "$payload"
            if request_expect_2xx POST /v1/chat/completions "$payload" "$followup" && assert_normal_openai_completion "$followup"; then
              record_body_result tools "$model" /v1/chat/completions "$attempt-second" PASS "$followup" - - - -
            else
              record_body_result tools "$model" /v1/chat/completions "$attempt-second" BLOCKED "$followup" - - - "$(error_class "$followup")"
            fi
          else
            record_body_result tools "$model" /v1/chat/completions "$attempt-first" BLOCKED "$first" - - - "$(error_class "$first")"
          fi
        fi
      done
    done
  done
}

gate_structured_output() {
  local model protocol format attempt payload response route
  for model in 'qwen3.6:27b' 'gpt-oss:20b'; do
    for protocol in native openai; do
      for format in schema json; do
        for attempt in 1 2 3 4 5; do
          payload="$tmp_root/structured-$protocol-$format-${model//:/-}-$attempt.json"
          response="$tmp_root/structured-$protocol-$format-${model//:/-}-$attempt-response.json"
          if [[ $protocol == native ]]; then
            route=/api/chat
            write_native_structured_payload "$model" "$format" "$payload"
          else
            route=/v1/chat/completions
            write_openai_structured_payload "$model" "$format" "$payload"
          fi
          if request_expect_2xx POST "$route" "$payload" "$response" && assert_structured_content "$protocol" "$response"; then
            record_body_result "structured_$format" "$model" "$route" "$attempt" PASS "$response" - - - -
          else
            record_body_result "structured_$format" "$model" "$route" "$attempt" BLOCKED "$response" - - - "$(error_class "$response")"
          fi
        done
      done
    done
  done
}

gate_vision() {
  local fixtures_dir="$tmp_root/vision-fixtures" image expected prompt protocol payload response model
  "$script_dir/make-vision-fixtures.sh" "$fixtures_dir"
  while IFS='|' read -r image expected prompt; do
    for protocol in native openai; do
      payload="$tmp_root/vision-$protocol-$image.json"
      response="$tmp_root/vision-$protocol-$image-response.json"
      if [[ $protocol == native ]]; then
        write_native_vision_payload "$fixtures_dir/$image.png" "$prompt" "$payload"
        if request_expect_2xx POST /api/chat "$payload" "$response" && assert_normal_native_completion "$response" && assert_vision_answer "$response" native "$expected"; then
          record_body_result vision 'qwen3.6:27b' /api/chat "$image" PASS "$response" - - - -
        else
          record_body_result vision 'qwen3.6:27b' /api/chat "$image" BLOCKED "$response" - - - "$(error_class "$response")"
        fi
      else
        write_openai_vision_payload 'qwen3.6:27b' "$fixtures_dir/$image.png" "$prompt" "$payload"
        if request_expect_2xx POST /v1/chat/completions "$payload" "$response" && assert_normal_openai_completion "$response" && assert_vision_answer "$response" openai "$expected"; then
          record_body_result vision 'qwen3.6:27b' /v1/chat/completions "$image" PASS "$response" - - - -
        else
          record_body_result vision 'qwen3.6:27b' /v1/chat/completions "$image" BLOCKED "$response" - - - "$(error_class "$response")"
        fi
      fi
    done
  done <<'FIXTURES'
color-red|red|Identify the dominant color.
ocr-alpha-42|alpha_42|Read the visible text exactly.
spatial-red-left|red_left|Which color is on the left?
FIXTURES

  payload="$tmp_root/vision-gpt-oss.json"
  response="$tmp_root/vision-gpt-oss-response.json"
  write_openai_vision_payload 'gpt-oss:20b' "$fixtures_dir/color-red.png" 'Identify the dominant color.' "$payload"
  if request_expect_4xx POST /v1/chat/completions "$payload" "$response" && [[ $(error_class "$response") == unsupported_modality ]]; then
    record_body_result vision_negative 'gpt-oss:20b' /v1/chat/completions 1 PASS "$response" - - - unsupported_modality
  else
    record_body_result vision_negative 'gpt-oss:20b' /v1/chat/completions 1 BLOCKED "$response" - - - "$(error_class "$response")"
  fi
}

gate_context_tier() {
  local base_model=$1 tier_name=$2 tier=$3 model="$base_model-$tier_name" label="${base_model//:/-}-$tier_name"
  local raw_prompt="$tmp_root/context-$label-raw.txt" prompt="$tmp_root/context-$label.txt"
  local payload="$tmp_root/context-$label.json" tokenize_response="$tmp_root/context-$label-tokenize.json"
  local response="$tmp_root/context-$label-response.json" show_payload="$tmp_root/context-$label-show.json" show_response="$tmp_root/context-$label-show-response.json"
  local initial_count final_count word_count placement_count marker_a="NEEDLE_A_${tier}" marker_b="NEEDLE_B_${tier}" marker_c="NEEDLE_C_${tier}"
  local execution_ok=0 context_ok=0 evidence_ok=0 tokens_ok=0

  word_count=$((tier * 96 / 100))
  write_filler "$raw_prompt" "$word_count" 'padding_a' 'padding_b' 'padding_c'
  write_tokenize_payload "$model" "$raw_prompt" "$payload"
  if request_expect_2xx POST /v1/tokenize "$payload" "$tokenize_response"; then
    initial_count=$(token_count_from "$tokenize_response" || true)
  else
    initial_count=''
  fi
  if [[ $initial_count =~ ^[0-9]+$ ]]; then
    record_body_result context "$model" /v1/tokenize initial PASS "$tokenize_response" - "$initial_count" - -
  else
    record_body_result context "$model" /v1/tokenize initial BLOCKED "$tokenize_response" - - - "$(error_class "$tokenize_response")"
  fi

  placement_count=$word_count
  if [[ $initial_count =~ ^[0-9]+$ ]]; then
    placement_count=$initial_count
  fi
  write_filler "$prompt" "$placement_count" "$marker_a" "$marker_b" "$marker_c"
  printf ' Return all three sentinels exactly.' >> "$prompt"
  write_tokenize_payload "$model" "$prompt" "$payload"
  if request_expect_2xx POST /v1/tokenize "$payload" "$tokenize_response"; then
    final_count=$(token_count_from "$tokenize_response" || true)
  else
    final_count=''
  fi
  if [[ $final_count =~ ^[0-9]+$ ]] && (( final_count < tier && final_count >= tier * 95 / 100 )); then
    tokens_ok=1
    record_body_result context "$model" /v1/tokenize final PASS "$tokenize_response" - "$final_count" "$tier" -
  else
    record_body_result context "$model" /v1/tokenize final BLOCKED "$tokenize_response" - "${final_count:--}" "$tier" context_window_not_measured
  fi

  jq -n --arg model "$model" --rawfile prompt "$prompt" --argjson tier "$tier" '
    {model:$model,stream:false,think:false,options:{num_ctx:$tier,temperature:0},messages:[{role:"user",content:$prompt}]}
  ' > "$payload"
  capture_context_baseline "$label" || :
  if request_expect_2xx POST /api/chat "$payload" "$response" && assert_normal_native_completion "$response" && jq -e --arg a "$marker_a" --arg b "$marker_b" --arg c "$marker_c" '(.message.content | contains($a) and contains($b) and contains($c))' "$response" >/dev/null; then
    execution_ok=1
  fi
  capture_context_post "$label" || :

  jq -n --arg model "$model" '{name:$model}' > "$show_payload"
  if request_expect_2xx POST /api/show "$show_payload" "$show_response" && jq -e --argjson tier "$tier" '.model_info.general.context_length == $tier' "$show_response" >/dev/null; then
    context_ok=1
  fi
  if capture_context_evidence "$label" "$tier"; then
    evidence_ok=1
  fi

  if context_pass_allowed "$execution_ok" "$context_ok" "$evidence_ok" "$tokens_ok"; then
    record_body_result context "$model" /api/chat execution PASS "$response" - "${final_count:--}" "$tier" -
    record_body_result context "$model" /api/show effective_context PASS "$show_response" - - "$tier" -
  elif (( tier == 32768 )) && explicit_24gib_envelope "$label" "$response"; then
    record_body_result context "$model" /api/chat execution OUTSIDE-ENVELOPE "$response" - "${final_count:--}" "$tier" vram_24gib_envelope
    record_body_result context "$model" /api/show effective_context OUTSIDE-ENVELOPE "$show_response" - - "$tier" vram_24gib_envelope
  else
    if (( tokens_ok == 0 )); then
      record_body_result context "$model" /api/chat execution BLOCKED "$response" - "${final_count:--}" "$tier" tokenization_unverified
      record_body_result context "$model" /api/show effective_context BLOCKED "$show_response" - - "$tier" tokenization_unverified
    else
      record_body_result context "$model" /api/chat execution BLOCKED "$response" - "${final_count:--}" "$tier" context_evidence_missing
      record_body_result context "$model" /api/show effective_context BLOCKED "$show_response" - - "$tier" context_evidence_missing
    fi
  fi
}

gate_contexts() {
  local model tier_name tier
  for model in 'qwen3.6:27b' 'gpt-oss:20b'; do
    for tier_name in 8k 10k 32k; do
      case $tier_name in
        8k) tier=8192 ;;
        10k) tier=10240 ;;
        32k) tier=32768 ;;
      esac
      gate_context_tier "$model" "$tier_name" "$tier"
    done
  done
}

gate_discovery_and_survival() {
  local route response payload stream_response cancellation_pid
  for route in / /api/version /api/tags /api/ps /v1/models; do
    response="$tmp_root/discovery-${route//\//_}.json"
    if request_expect_2xx GET "$route" /dev/null "$response" && jq -e 'type == "object"' "$response" >/dev/null; then
      record_body_result discovery - "$route" 1 PASS "$response" - - - -
    else
      record_body_result discovery - "$route" 1 BLOCKED "$response" - - - "$(error_class "$response")"
    fi
  done

  payload="$tmp_root/discovery-native-chat.json"
  response="$tmp_root/discovery-native-chat-response.json"
  jq -n --arg model 'qwen3.6:27b' '{model:$model,stream:false,think:false,options:{temperature:0},messages:[{role:"user",content:"Reply with exactly OK."}]}' > "$payload"
  if request_expect_2xx POST /api/chat "$payload" "$response" && assert_normal_native_completion "$response"; then
    record_body_result framing 'qwen3.6:27b' /api/chat non_stream PASS "$response" - - - -
  else
    record_body_result framing 'qwen3.6:27b' /api/chat non_stream BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  payload="$tmp_root/discovery-openai-chat.json"
  response="$tmp_root/discovery-openai-chat-response.json"
  jq -n --arg model 'qwen3.6:27b' '{model:$model,stream:false,temperature:0,messages:[{role:"user",content:"Reply with exactly OK."}]}' > "$payload"
  if request_expect_2xx POST /v1/chat/completions "$payload" "$response" && assert_normal_openai_completion "$response"; then
    record_body_result framing 'qwen3.6:27b' /v1/chat/completions non_stream PASS "$response" - - - -
  else
    record_body_result framing 'qwen3.6:27b' /v1/chat/completions non_stream BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  payload="$tmp_root/discovery-native-stream.json"
  stream_response="$tmp_root/discovery-native-stream.ndjson"
  jq -n --arg model 'qwen3.6:27b' '{model:$model,stream:true,think:false,options:{temperature:0},messages:[{role:"user",content:"Reply with exactly OK."}]}' > "$payload"
  if request_expect_2xx POST /api/chat "$payload" "$stream_response" && assert_stream_ndjson "$stream_response"; then
    record_body_result framing 'qwen3.6:27b' /api/chat ndjson PASS "$stream_response" - - - -
  else
    record_body_result framing 'qwen3.6:27b' /api/chat ndjson BLOCKED "$stream_response" - - - "$(error_class "$stream_response")"
  fi

  payload="$tmp_root/discovery-openai-stream.json"
  stream_response="$tmp_root/discovery-openai-stream.sse"
  jq -n --arg model 'qwen3.6:27b' '{model:$model,stream:true,temperature:0,messages:[{role:"user",content:"Reply with exactly OK."}]}' > "$payload"
  if request_expect_2xx POST /v1/chat/completions "$payload" "$stream_response" && assert_stream_sse "$stream_response"; then
    record_body_result framing 'qwen3.6:27b' /v1/chat/completions sse PASS "$stream_response" - - - -
  else
    record_body_result framing 'qwen3.6:27b' /v1/chat/completions sse BLOCKED "$stream_response" - - - "$(error_class "$stream_response")"
  fi

  payload="$tmp_root/stop.json"
  response="$tmp_root/stop-response.json"
  jq -n --arg model 'qwen3.6:27b' '{model:$model,stream:false,think:false,options:{temperature:0,stop:["<STOP_MARKER>"]},messages:[{role:"user",content:"Reply exactly BEFORE_STOP<STOP_MARKER>AFTER_STOP."}]}' > "$payload"
  if request_expect_2xx POST /api/chat "$payload" "$response" && assert_stop_completion "$response" '<STOP_MARKER>' 'BEFORE_STOP' 'AFTER_STOP'; then
    record_body_result survival 'qwen3.6:27b' /api/chat stop PASS "$response" - - - -
  else
    record_body_result survival 'qwen3.6:27b' /api/chat stop BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  payload="$tmp_root/keep-alive-zero.json"
  response="$tmp_root/keep-alive-zero-response.json"
  jq -n --arg model 'qwen3.6:27b' '{model:$model,stream:false,keep_alive:0,think:false,options:{temperature:0},messages:[{role:"user",content:"Reply with exactly OK."}]}' > "$payload"
  if request_expect_2xx POST /api/chat "$payload" "$response" && assert_normal_native_completion "$response"; then
    response="$tmp_root/keep-alive-ps.json"
    if request_expect_2xx GET /api/ps /dev/null "$response" && jq -e --arg model 'qwen3.6:27b' '(.models | type == "array") and all(.models[]; .name != $model)' "$response" >/dev/null; then
      record_body_result survival 'qwen3.6:27b' /api/ps keep_alive_0 PASS "$response" - - - -
    else
      record_body_result survival 'qwen3.6:27b' /api/ps keep_alive_0 BLOCKED "$response" - - - "$(error_class "$response")"
    fi
  else
    record_body_result survival 'qwen3.6:27b' /api/chat keep_alive_0 BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  payload="$tmp_root/cancel.json"
  stream_response="$tmp_root/cancel-response.ndjson"
  jq -n --arg model 'qwen3.6:27b' '{model:$model,stream:true,think:false,options:{num_predict:512,temperature:0},messages:[{role:"user",content:"Write a long response."}]}' > "$payload"
  curl -sS --connect-timeout 5 --max-time "$curl_max_time" -N -H 'Content-Type: application/json' \
    --data-binary "@$payload" -o "$stream_response" "$base_url/api/chat" 2>>"$tmp_root/curl-errors" &
  cancellation_pid=$!
  HTTP_STATUS=000
  HTTP_LATENCY_MS=0
  if wait_for_active_stream "$cancellation_pid" "$stream_response" && cancel_stream_request "$cancellation_pid" "$stream_response"; then
    response="$tmp_root/cancel-root-health.json"
    if request_expect_2xx GET / /dev/null "$response"; then
      record_body_result survival 'qwen3.6:27b' / cancellation PASS "$response" - - - -
    else
      record_body_result survival 'qwen3.6:27b' / cancellation BLOCKED "$response" - - - "$(error_class "$response")"
    fi
  else
    record_body_result survival 'qwen3.6:27b' / cancellation BLOCKED "$stream_response" - - - cancellation_not_observed
  fi

  payload="$tmp_root/unknown-model.json"
  response="$tmp_root/unknown-model-response.json"
  jq -n '{model:"model-that-does-not-exist",stream:false,messages:[{role:"user",content:"redacted"}]}' > "$payload"
  if request_expect_4xx POST /api/chat "$payload" "$response"; then
    record_body_result errors - /api/chat unknown_model PASS "$response" - - - client_error
  else
    record_body_result errors - /api/chat unknown_model BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  payload="$tmp_root/malformed.json"
  response="$tmp_root/malformed-response.json"
  printf '{' > "$payload"
  if request_expect_4xx POST /api/chat "$payload" "$response"; then
    record_body_result errors - /api/chat malformed_json PASS "$response" - - - client_error
  else
    record_body_result errors - /api/chat malformed_json BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  payload="$tmp_root/invalid-embedding.json"
  response="$tmp_root/invalid-embedding-response.json"
  jq -n --arg model 'mxbai-embed-large:latest' '{model:$model,input:[42]}' > "$payload"
  if request_expect_4xx POST /api/embed "$payload" "$response"; then
    record_body_result errors 'mxbai-embed-large:latest' /api/embed invalid_input PASS "$response" - - - client_error
  else
    record_body_result errors 'mxbai-embed-large:latest' /api/embed invalid_input BLOCKED "$response" - - - "$(error_class "$response")"
  fi
}

run_helper_regression_checks() {
  local native_payload="$tmp_root/self-test-native-json.json" openai_payload="$tmp_root/self-test-openai-json.json"
  local filler="$tmp_root/self-test-filler.txt" numeric_vectors="$tmp_root/self-test-numeric-vectors.json"
  local non_numeric_vectors="$tmp_root/self-test-non-numeric-vectors.json" stop_body="$tmp_root/self-test-stop.json"
  local context_label='self-test-context' context_scope='fresh-request' active_stream="$tmp_root/self-test-active.ndjson"
  local completed_stream="$tmp_root/self-test-completed.ndjson" active_pid completed_pid

  write_native_structured_payload 'self-test-model' json "$native_payload"
  jq -e '.format == "json" and .messages[0].content == "Return exactly {\"answer\":\"OK\",\"count\":42}."' "$native_payload" >/dev/null || return 1
  write_openai_structured_payload 'self-test-model' json "$openai_payload"
  jq -e '.response_format == {type:"json_object"} and .messages[0].content == "Return exactly {\"answer\":\"OK\",\"count\":42}."' "$openai_payload" >/dev/null || return 1

  write_filler "$filler" 1000 NEEDLE_A NEEDLE_B NEEDLE_C
  printf ' Return all three sentinels exactly.' >> "$filler"
  awk '
    {
      total = NF
      for (field = 1; field <= NF; field++) {
        if ($field == "NEEDLE_A") a = field * 100 / total
        if ($field == "NEEDLE_B") b = field * 100 / total
        if ($field == "NEEDLE_C") c = field * 100 / total
      }
    }
    END { exit !(a >= 3 && a <= 7 && b >= 48 && b <= 52 && c >= 93 && c <= 97) }
  ' "$filler" || return 1

  jq -n '[range(0; 1024)] as $vector | {embeddings:[$vector]}' > "$numeric_vectors"
  assert_numeric_vectors "$numeric_vectors" embeddings 1 || return 1
  jq -n '[range(0; 1024) | tostring] as $vector | {embeddings:[$vector]}' > "$non_numeric_vectors"
  if assert_numeric_vectors "$non_numeric_vectors" embeddings 1; then
    return 1
  fi

  printf '%s\n' '{"done":true,"done_reason":"stop","message":{"content":"ordinary completion"}}' > "$stop_body"
  if assert_stop_completion "$stop_body" '<STOP_MARKER>' BEFORE_STOP AFTER_STOP; then
    return 1
  fi
  printf '%s\n' '{"done":true,"done_reason":"stop","message":{"content":"BEFORE_STOP"}}' > "$stop_body"
  assert_stop_completion "$stop_body" '<STOP_MARKER>' BEFORE_STOP AFTER_STOP || return 1

  printf '%s\n' '2026-08-27T00:00:00Z backend n_ctx = 8192' > "$tmp_root/$context_label-log-before.txt"
  printf '%s\n' '2026-08-27T00:00:00Z backend n_ctx = 8192' > "$tmp_root/$context_label-log-after.txt"
  printf '%s\n' captured > "$tmp_root/$context_label-snapshot-before.ok"
  printf '%s\n' captured > "$tmp_root/$context_label-snapshot-after.ok"
  printf '%s\n' '24576 MiB, 1024 MiB' > "$tmp_root/$context_label-gpu-before.txt"
  printf '%s\n' '24576 MiB, 2048 MiB' > "$tmp_root/$context_label-gpu-after.txt"
  printf '%s\n' '1234, 1024 MiB' > "$tmp_root/$context_label-gpu-apps-before.txt"
  printf '%s\n' '1234, 2048 MiB' > "$tmp_root/$context_label-gpu-apps-after.txt"
  if capture_context_evidence "$context_label" 8192; then
    return 1
  fi
  printf '%s\n' '2026-08-27T00:00:00Z backend n_ctx = 8192' \
    '2026-08-27T00:00:01Z backend n_ctx = 8192' >> "$tmp_root/$context_label-log-after.txt"
  capture_context_evidence "$context_label" 8192 || return 1
  printf '%s\n' '1234, 2048 MiB' > "$tmp_root/$context_label-gpu-after.txt"
  if capture_context_evidence "$context_label" 8192; then
    return 1
  fi
  printf '%s\n' '24576 MiB, 2048 MiB' > "$tmp_root/$context_label-gpu-after.txt"
  printf '%s\n' 'rotated log n_ctx = 8192' > "$tmp_root/$context_label-log-after.txt"
  if capture_context_evidence "$context_label" 8192; then
    return 1
  fi
  if context_pass_allowed 1 1 1 0; then
    return 1
  fi
  context_pass_allowed 1 1 1 1 || return 1

  printf '%s\n' '{"done":false,"message":{"content":"partial"}}' > "$active_stream"
  sleep 30 &
  active_pid=$!
  cancel_stream_request "$active_pid" "$active_stream" || return 1
  printf '%s\n' '{"done":true,"message":{"content":"complete"}}' > "$completed_stream"
  sleep 30 &
  completed_pid=$!
  if stream_request_is_active "$completed_pid" "$completed_stream"; then
    kill -TERM "$completed_pid" 2>/dev/null || :
    wait "$completed_pid" 2>/dev/null || :
    return 1
  fi
  kill -TERM "$completed_pid" 2>/dev/null || :
  wait "$completed_pid" 2>/dev/null || :

  printf '%s\n' 'helper regression checks: PASS'
}

if (( self_test == 1 )); then
  run_helper_regression_checks
  exit 0
fi

gate_embeddings
gate_show_and_aliases
gate_tools
gate_structured_output
gate_vision
gate_contexts
gate_discovery_and_survival
finish
