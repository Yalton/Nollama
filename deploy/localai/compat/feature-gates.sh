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
    [inputs | split("\t") |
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
  # GET and HEAD carry no body. Every other method sends one, and must be
  # named explicitly: issuing a DELETE probe as a POST tests nothing and
  # reports the resulting 405 as if the route were broken.
  if [[ $method == HEAD ]]; then
    if curl_meta=$(curl -sS --connect-timeout 5 --max-time "$curl_max_time" \
      -I -o "$response_body" -w '%{http_code} %{time_total}' "$base_url$route" \
      2>>"$tmp_root/curl-errors"); then
      curl_rc=0
    else
      curl_rc=$?
    fi
  elif [[ $method == GET ]]; then
    if curl_meta=$(curl -sS --connect-timeout 5 --max-time "$curl_max_time" \
      -o "$response_body" -w '%{http_code} %{time_total}' "$base_url$route" \
      2>>"$tmp_root/curl-errors"); then
      curl_rc=0
    else
      curl_rc=$?
    fi
  else
    if curl_meta=$(curl -sS --connect-timeout 5 --max-time "$curl_max_time" \
      -X "$method" -H 'Content-Type: application/json' --data-binary "@$request_body" \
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
  elif jq -e '(.error // .message // "" | tostring | test("oom|out of memory|cuda|allocation|kv|cooldown"; "i"))' "$body" >/dev/null 2>&1; then
    # "cooldown" belongs here: after a failed load the server refuses further
    # loads of that model for a few seconds, so one VRAM exhaustion turns every
    # later row into a fast failure. Classifying those as server_error made a
    # single environmental OOM read as dozens of independent contract
    # failures, which is the opposite of what the ledger is for.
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

write_native_tool_stream_payload() {
  local model=$1 output=$2
  jq -n --arg model "$model" '
    {model:$model, stream:true, think:false,
     messages:[{role:"user",content:"Call get_weather for Madison, Wisconsin. Do not answer directly."}],
     tools:[{type:"function",function:{name:"get_weather",description:"Get the current weather for a city.",parameters:{type:"object",properties:{city:{type:"string"}},required:["city"],additionalProperties:false}}}],
     options:{temperature:0}}
  ' > "$output"
}

write_openai_tool_stream_payload() {
  local model=$1 output=$2
  jq -n --arg model "$model" '
    {model:$model, stream:true, temperature:0,
     messages:[{role:"user",content:"Call get_weather for Madison, Wisconsin. Do not answer directly."}],
     tools:[{type:"function",function:{name:"get_weather",description:"Get the current weather for a city.",parameters:{type:"object",properties:{city:{type:"string"}},required:["city"],additionalProperties:false}}}]}
  ' > "$output"
}

# A model that narrates a call in prose emits this markup as content. Treat any
# occurrence anywhere in a response as a failure: a structured tool call is the
# only acceptable form, and text that merely looks like one is the exact
# failure these gates exist to catch.
assert_no_tool_markup() {
  local body=$1
  ! grep -Eq '<function=|<tool_call>|<\|python_tag\|>|functions\.[a-z_]+\(' "$body"
}

# The native stream must carry the call as a structured message.tool_calls
# entry in some chunk, in NDJSON, with no SSE framing anywhere.
assert_native_stream_tool_call() {
  local body=$1
  [[ -s $body ]] || return 1
  grep -q '^data:' "$body" && return 1
  jq -e . "$body" >/dev/null 2>&1 || return 1
  tail -n 1 "$body" | jq -e '.done == true' >/dev/null || return 1
  assert_no_tool_markup "$body" || return 1
  jq -s -e '
    def argument_object:
      if type == "object" then . elif type == "string" then fromjson? else empty end;
    ([.[] | .message.tool_calls // empty | .[]]) as $calls |
    ($calls | length > 0) and
    ($calls[0] as $call |
      (($call.function.name // $call.name) == "get_weather") and
      (($call.function.arguments // $call.arguments | argument_object) as $args |
        ($args | type == "object" and (.city | type == "string"))))
  ' "$body" >/dev/null
}

# The OpenAI stream carries the call as tool_call deltas that must reassemble
# into one named call with JSON arguments.
assert_openai_stream_tool_call() {
  local body=$1
  [[ -s $body ]] || return 1
  grep -Eq '^data: \[DONE\][[:space:]]*$' "$body" || return 1
  assert_no_tool_markup "$body" || return 1
  sed -n 's/^data: //p' "$body" | grep -v '^\[DONE\][[:space:]]*$' | jq -s -e '
    ([.[] | .choices[0].delta.tool_calls // empty | .[]]) as $deltas |
    ($deltas | length > 0) and
    (([$deltas[] | .function.name // "" | select(length > 0)] | first) == "get_weather") and
    (([$deltas[] | .function.arguments // ""] | join("") | fromjson?) as $args |
      ($args | type == "object" and (.city | type == "string")))
  ' >/dev/null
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

# The schema pins both values with enum/const. A permissive schema is not a
# constraint test: a model that merely follows the prompt produces the same
# object, so a pass would not distinguish grammar enforcement from compliance.
structured_schema='{"type":"object","properties":{"answer":{"type":"string","enum":["OK"]},"count":{"type":"integer","const":42}},"required":["answer","count"],"additionalProperties":false}'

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

# Both protocols must disable thinking for structured output, or the
# comparison is not like for like. A JSON grammar admits only JSON, so a model
# that opens a thinking block can never emit the closing tag: the constrained
# object is produced correctly but attributed to reasoning, and the response
# carries empty content. The native payload already sends think:false;
# reasoning_effort "none" is the OpenAI spelling of the same instruction.
write_openai_structured_payload() {
  local model=$1 format=$2 output=$3
  if [[ $format == schema ]]; then
    jq -n --arg model "$model" --argjson schema "$structured_schema" '
      {model:$model,stream:false,temperature:0,reasoning_effort:"none",messages:[{role:"user",content:"Return the required JSON object."}],response_format:{type:"json_schema",json_schema:{name:"answer_count",strict:true,schema:$schema}}}
    ' > "$output"
  else
    jq -n --arg model "$model" --arg instruction 'Return exactly {"answer":"OK","count":42}.' '
      {model:$model,stream:false,temperature:0,reasoning_effort:"none",messages:[{role:"user",content:$instruction}],response_format:{type:"json_object"}}
    ' > "$output"
  fi
}

image_data_uri() {
  local image=$1
  printf 'data:image/png;base64,'
  base64 < "$image" | tr -d '\n'
}

write_native_vision_payload() {
  local model=$1 image=$2 prompt=$3 output=$4
  jq -n --arg model "$model" --arg prompt "$prompt" --arg image "$(image_data_uri "$image" | sed 's#^data:image/png;base64,##')" '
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

context_tier_matrix() {
  printf '%s\n' \
    'qwen3.6:27b-8k|8k|8192' \
    'qwen3.6:27b-10k|10k|10240' \
    'qwen3.6:27b-32k|32k|32768' \
    'gpt-oss:20b-8k|8k|8192' \
    'gpt-oss:20b-10k|10k|10240' \
    'gpt-oss:20b-32k|32k|32768'
}

write_context_prompt() {
  local output=$1 word_count=$2 marker_a=$3 marker_b=$4 marker_c=$5
  write_filler "$output" "$word_count" "$marker_a" "$marker_b" "$marker_c"
  printf ' Reply with only the three sentinels, separated by spaces.' >> "$output"
}

write_context_tokenize_payload() {
  local model=$1 content_file=$2 output=$3
  jq -n --arg model "$model" --rawfile content "$content_file" \
    '{model:$model,content:$content}' > "$output"
}

context_tokenize() {
  local model=$1 content_file=$2 payload=$3 response=$4
  write_context_tokenize_payload "$model" "$content_file" "$payload"
  request_expect_2xx POST /v1/tokenize "$payload" "$response"
}

context_token_count() {
  local body=$1
  jq -e '
    (.tokens | type == "array" and length > 0 and all(.[]; type == "number"))
  ' "$body" >/dev/null || return 1
  jq -r '.tokens | length' "$body"
}

# Ollama keys the context length by architecture ("qwen35.context_length"), and
# so does this server once it can read the GGUF header. A model with no
# readable header still reports it under "general.". Either is the alias's
# servable ceiling; exactly one must be present and equal to the tier.
assert_context_alias_config() {
  local body=$1 tier=$2
  jq -e --argjson tier "$tier" '
    [.model_info | to_entries[] | select(.key | endswith(".context_length")) | .value] == [$tier]
  ' "$body" >/dev/null
}

context_prompt_size_ok() {
  local token_count=$1 tier=$2 minimum
  [[ $token_count =~ ^[0-9]+$ && $tier =~ ^[0-9]+$ ]] || return 1
  minimum=$(( (tier * 95 + 99) / 100 ))
  (( token_count < tier && token_count >= minimum ))
}

context_marker_positions_ok() {
  local total=$1 marker_a=$2 marker_b=$3 marker_c=$4
  awk -v total="$total" -v marker_a="$marker_a" -v marker_b="$marker_b" -v marker_c="$marker_c" '
    BEGIN {
      exit !(total > 0 &&
        marker_a * 100 / total >= 3 && marker_a * 100 / total <= 7 &&
        marker_b * 100 / total >= 48 && marker_b * 100 / total <= 52 &&
        marker_c * 100 / total >= 93 && marker_c * 100 / total <= 97)
    }
  '
}

context_prefix_before_marker() {
  local prompt_file=$1 marker=$2 output=$3 prompt prefix
  prompt=$(<"$prompt_file")
  [[ $prompt == *"$marker"* ]] || { : > "$output"; return 1; }
  prefix=${prompt%%"$marker"*}
  printf '%s' "$prefix" > "$output"
}

write_context_chat_payload() {
  local model=$1 tier=$2 prompt_file=$3 output=$4
  # gpt-oss emits hidden reasoning even with think:false; leave enough
  # generation budget for the visible sentinel response near the tier edge.
  jq -n --arg model "$model" --argjson tier "$tier" --rawfile prompt "$prompt_file" '
    {model:$model,stream:false,think:false,keep_alive:0,
     options:{num_ctx:$tier,num_predict:512,temperature:0},
     messages:[{role:"user",content:$prompt}]}
  ' > "$output"
}

context_eval_count() {
  local body=$1
  jq -r '
    if ((.prompt_eval_count | type) == "number" and
        (.prompt_eval_count == (.prompt_eval_count | floor)))
    then .prompt_eval_count
    else empty
    end
  ' "$body"
}

assert_context_response() {
  local body=$1 marker_a=$2 marker_b=$3 marker_c=$4 raw_count=$5 tier=$6
  jq -e --arg marker_a "$marker_a" --arg marker_b "$marker_b" --arg marker_c "$marker_c" \
    --argjson raw_count "$raw_count" --argjson tier "$tier" '
    def normalized_content:
      gsub("[[:space:]]+"; " ") | sub("^ "; "") | sub(" $"; "");
    .message.content as $content |
    .prompt_eval_count as $eval |
    (.done == true and .done_reason == "stop") and
    (($content | type) == "string") and
    (if ($content | type) == "string" then
       (($content | normalized_content) == ($marker_a + " " + $marker_b + " " + $marker_c))
     else false end) and
    (($eval | type) == "number") and
    (if ($eval | type) == "number" then
       (($eval | floor) == $eval and $eval >= $raw_count and $eval < $tier)
     else false end)
  ' "$body" >/dev/null
}

context_failure_status() {
  local tier=$1 error=$2
  if [[ $tier == 32768 && $error == resource_exhausted ]]; then
    printf '%s' OUTSIDE-ENVELOPE
  else
    printf '%s' BLOCKED
  fi
}

record_context_rows() {
  local model=$1 tier_name=$2 status=$3 body=$4 token_count=$5 effective_context=$6 error=$7
  local request_ran=${8:-0} latency_ms=$HTTP_LATENCY_MS response_keys
  if (( request_ran != 1 )); then
    latency_ms=0
  fi
  response_keys=$(body_keys "$body")
  record_result context "$model" /api/chat "${tier_name}_execution" \
    "$status" "$latency_ms" "$response_keys" - "$token_count" "$effective_context" "$error"
  record_result context "$model" /api/chat "${tier_name}_effective_context" \
    "$status" "$latency_ms" "$response_keys" - "$token_count" "$effective_context" "$error"
}

record_context_preflight_rows() {
  local model=$1 tier_name=$2 status=$3 body=$4 error=$5 response_keys
  response_keys=$(body_keys "$body")
  record_result context "$model" /api/show "${tier_name}_alias_config" \
    "$status" "$HTTP_LATENCY_MS" "$response_keys" - - - "$error"
  record_result context "$model" /api/show "${tier_name}_effective_context" \
    "$status" "$HTTP_LATENCY_MS" "$response_keys" - - - "$error"
}

gate_context_tier() {
  local model=$1 tier_name=$2 tier=$3
  local prompt="$tmp_root/context-${model//[:.]/_}-${tier_name}.txt"
  local show_payload="$tmp_root/context-${model//[:.]/_}-${tier_name}-show.json"
  local show_response="$tmp_root/context-${model//[:.]/_}-${tier_name}-show-response.json"
  local tokenize_payload="$tmp_root/context-${model//[:.]/_}-${tier_name}-tokenize.json"
  local tokenize_response="$tmp_root/context-${model//[:.]/_}-${tier_name}-tokenize-response.json"
  local payload="$tmp_root/context-${model//[:.]/_}-${tier_name}.json"
  local response="$tmp_root/context-${model//[:.]/_}-${tier_name}-response.json"
  local prefix_a="$tmp_root/context-${model//[:.]/_}-${tier_name}-prefix-a.txt"
  local prefix_b="$tmp_root/context-${model//[:.]/_}-${tier_name}-prefix-b.txt"
  local prefix_c="$tmp_root/context-${model//[:.]/_}-${tier_name}-prefix-c.txt"
  local prefix_payload="$tmp_root/context-${model//[:.]/_}-${tier_name}-prefix.json"
  local prefix_response="$tmp_root/context-${model//[:.]/_}-${tier_name}-prefix-response.json"
  local safe_model=${model//[:.]/_}
  local marker_a="NLA_${safe_model}_${tier}_A"
  local marker_b="NLA_${safe_model}_${tier}_B"
  local marker_c="NLA_${safe_model}_${tier}_C"
  local word_count=$((tier * 70 / 100)) target_count=$((tier * 96 / 100))
  local final_count='' eval_count='' prefix_a_count='' prefix_b_count='' prefix_c_count=''
  local sizing_ok=0 positions_ok=0 response_ok=0 chat_request_ran=0 failure_error=tokenization_unverified
  local iteration old_word_count

  jq -n --arg name "$model" '{name:$name}' > "$show_payload"
  if request_expect_2xx POST /api/show "$show_payload" "$show_response" \
    && assert_context_alias_config "$show_response" "$tier"; then
    :
  else
    record_context_preflight_rows "$model" "$tier_name" BLOCKED "$show_response" context_alias_unverified
    return 0
  fi

  for iteration in 1 2 3 4 5 6 7 8; do
    write_context_prompt "$prompt" "$word_count" "$marker_a" "$marker_b" "$marker_c"
    if context_tokenize "$model" "$prompt" "$tokenize_payload" "$tokenize_response" \
      && final_count=$(context_token_count "$tokenize_response"); then
      if context_prompt_size_ok "$final_count" "$tier"; then
        sizing_ok=1
        break
      fi
      failure_error=context_window_not_measured
      old_word_count=$word_count
      word_count=$((word_count * target_count / final_count))
      (( word_count < 1 )) && word_count=1
      if (( word_count == old_word_count )); then
        if (( final_count < target_count )); then
          word_count=$((word_count + 1))
        elif (( word_count > 1 )); then
          word_count=$((word_count - 1))
        fi
      fi
    else
      final_count=''
      break
    fi
  done

  if (( sizing_ok == 1 )); then
    if context_prefix_before_marker "$prompt" "$marker_a" "$prefix_a" \
      && context_tokenize "$model" "$prefix_a" "$prefix_payload" "$prefix_response" \
      && prefix_a_count=$(context_token_count "$prefix_response") \
      && context_prefix_before_marker "$prompt" "$marker_b" "$prefix_b" \
      && context_tokenize "$model" "$prefix_b" "$prefix_payload" "$prefix_response" \
      && prefix_b_count=$(context_token_count "$prefix_response") \
      && context_prefix_before_marker "$prompt" "$marker_c" "$prefix_c" \
      && context_tokenize "$model" "$prefix_c" "$prefix_payload" "$prefix_response" \
      && prefix_c_count=$(context_token_count "$prefix_response") \
      && context_marker_positions_ok "$final_count" "$prefix_a_count" "$prefix_b_count" "$prefix_c_count"; then
      positions_ok=1
    else
      failure_error=context_position_unverified
    fi
  fi

  if (( sizing_ok == 1 && positions_ok == 1 )); then
    write_context_chat_payload "$model" "$tier" "$prompt" "$payload"
    chat_request_ran=1
    if request_expect_2xx POST /api/chat "$payload" "$response" \
      && assert_context_response "$response" "$marker_a" "$marker_b" "$marker_c" "$final_count" "$tier"; then
      response_ok=1
      eval_count=$(context_eval_count "$response")
    else
      failure_error=$(error_class "$response")
    fi
  fi

  local status effective_context
  if (( sizing_ok == 1 && positions_ok == 1 && response_ok == 1 )); then
    status=PASS
    failure_error=-
  else
    status=$(context_failure_status "$tier" "$failure_error")
  fi
  effective_context=-
  if [[ $eval_count =~ ^[0-9]+$ ]]; then
    effective_context=">=$eval_count"
  fi
  record_context_rows "$model" "$tier_name" "$status" "$response" \
    "${final_count:--}" "$effective_context" "$failure_error" "$chat_request_ran"
}

capture_context_evidence() {
  # These snapshots have no runtime-issued request identity. They remain only
  # as negative-test inputs; accepting them would recreate the attribution bug.
  return 1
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
  local model protocol attempt payload first followup stream_payload stream_body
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

      # Streaming is a separate contract from the non-streaming call: the
      # native path defers tool calls until the engine has parsed them, and the
      # OpenAI path splits one call across deltas. A non-streaming pass says
      # nothing about either.
      for attempt in 1 2 3; do
        stream_payload="$tmp_root/tools-stream-$protocol-${model//:/-}-$attempt.json"
        stream_body="$tmp_root/tools-stream-$protocol-${model//:/-}-$attempt-body.txt"
        if [[ $protocol == native ]]; then
          write_native_tool_stream_payload "$model" "$stream_payload"
          if request_expect_2xx POST /api/chat "$stream_payload" "$stream_body" \
            && assert_native_stream_tool_call "$stream_body"; then
            record_body_result tools "$model" /api/chat "$attempt-stream" PASS "$stream_body" - - - -
          else
            record_body_result tools "$model" /api/chat "$attempt-stream" BLOCKED "$stream_body" - - - "$(error_class "$stream_body")"
          fi
        else
          write_openai_tool_stream_payload "$model" "$stream_payload"
          if request_expect_2xx POST /v1/chat/completions "$stream_payload" "$stream_body" \
            && assert_openai_stream_tool_call "$stream_body"; then
            record_body_result tools "$model" /v1/chat/completions "$attempt-stream" PASS "$stream_body" - - - -
          else
            record_body_result tools "$model" /v1/chat/completions "$attempt-stream" BLOCKED "$stream_body" - - - "$(error_class "$stream_body")"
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
          if request_expect_2xx POST "$route" "$payload" "$response" \
            && assert_no_tool_markup "$response" \
            && assert_structured_content "$protocol" "$response"; then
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
        write_native_vision_payload 'qwen3.6:27b' "$fixtures_dir/$image.png" "$prompt" "$payload"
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

  # A text-only model sent an image is the client's mistake on either
  # protocol. Both must classify it the same way and answer 4xx; surfacing it
  # as a backend 5xx is the failure the shared modality preflight removes.
  payload="$tmp_root/vision-negative-openai.json"
  response="$tmp_root/vision-negative-openai-response.json"
  write_openai_vision_payload 'gpt-oss:20b' "$fixtures_dir/color-red.png" 'Identify the dominant color.' "$payload"
  if request_expect_4xx POST /v1/chat/completions "$payload" "$response" && [[ $(error_class "$response") == unsupported_modality ]]; then
    record_body_result vision_negative 'gpt-oss:20b' /v1/chat/completions 1 PASS "$response" - - - unsupported_modality
  else
    record_body_result vision_negative 'gpt-oss:20b' /v1/chat/completions 1 BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  payload="$tmp_root/vision-negative-native.json"
  response="$tmp_root/vision-negative-native-response.json"
  write_native_vision_payload 'gpt-oss:20b' "$fixtures_dir/color-red.png" 'Identify the dominant color.' "$payload"
  if request_expect_4xx POST /api/chat "$payload" "$response" && [[ $(error_class "$response") == unsupported_modality ]]; then
    record_body_result vision_negative 'gpt-oss:20b' /api/chat 1 PASS "$response" - - - unsupported_modality
  else
    record_body_result vision_negative 'gpt-oss:20b' /api/chat 1 BLOCKED "$response" - - - "$(error_class "$response")"
  fi
}

write_generate_payload() {
  local model=$1 mode=$2 output=$3
  case $mode in
    plain)
      jq -n --arg model "$model" '
        {model:$model,stream:false,think:false,options:{temperature:0},prompt:"Reply with the single word OK."}
      ' > "$output"
      ;;
    stream)
      jq -n --arg model "$model" '
        {model:$model,stream:true,think:false,options:{temperature:0},prompt:"Reply with the single word OK."}
      ' > "$output"
      ;;
    json)
      jq -n --arg model "$model" --arg instruction 'Return exactly {"answer":"OK","count":42}.' '
        {model:$model,stream:false,think:false,format:"json",options:{temperature:0},prompt:$instruction}
      ' > "$output"
      ;;
    schema)
      jq -n --arg model "$model" --argjson schema "$structured_schema" '
        {model:$model,stream:false,think:false,format:$schema,options:{temperature:0},prompt:"Return the required JSON object."}
      ' > "$output"
      ;;
    system)
      jq -n --arg model "$model" '
        {model:$model,stream:false,think:false,options:{temperature:0},system:"Answer with one word only.",prompt:"Reply with the single word OK."}
      ' > "$output"
      ;;
  esac
}

write_generate_vision_payload() {
  local model=$1 image=$2 prompt=$3 output=$4
  jq -n --arg model "$model" --arg prompt "$prompt" \
    --arg image "$(image_data_uri "$image" | sed 's#^data:image/png;base64,##')" '
    {model:$model,stream:false,think:false,options:{temperature:0},prompt:$prompt,images:[$image]}
  ' > "$output"
}

assert_generate_completion() {
  local body=$1
  jq -e '.done == true and (.response | type == "string" and length > 0)' "$body" >/dev/null
}

assert_generate_structured() {
  local body=$1
  jq -e '
    (.response | fromjson?) as $value |
    ($value | type == "object" and (keys == ["answer", "count"]) and .answer == "OK"
      and (.count | type == "number" and floor == . and . == 42))
  ' "$body" >/dev/null
}

assert_generate_stream() {
  local body=$1
  [[ -s $body ]] || return 1
  grep -q '^data:' "$body" && return 1
  jq -e . "$body" >/dev/null 2>&1 || return 1
  tail -n 1 "$body" | jq -e '.done == true and .done_reason == "stop"' >/dev/null || return 1
  jq -s -e '[.[] | .response // ""] | join("") | length > 0' "$body" >/dev/null
}

assert_generate_vision_answer() {
  local body=$1
  jq -e '(.response | ascii_downcase | test("red"))' "$body" >/dev/null
}

# /api/generate had no gate coverage at all, which is why it kept the defect
# /api/chat was fixed for: format was declared and never read, and there was no
# image support. Every row here is a contract /api/chat already has to meet.
# A client shows model sizes, notices a changed model by its digest, and sorts
# by modification time. All three were unusable: size was hardcoded 0, the
# digest hashed only the model name so it never changed, and modified_at was
# "now" on every call.
assert_tags_metadata() {
  local body=$1
  jq -e '
    (.models | type == "array" and length > 0) and
    (.models | all(
      (.size | type == "number" and . > 0) and
      (.digest | type == "string" and test("^sha256:[0-9a-f]{64}$")) and
      (.modified_at | type == "string"
        and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}")
        and (startswith("0001-01-01") | not))
    ))
  ' "$body" >/dev/null
}

# Two distinct models must not share a digest, or change detection is useless.
assert_tags_digests_distinct() {
  local body=$1
  jq -e '
    ([.models[].digest] | length) as $total |
    ([.models[].digest] | unique | length) as $distinct |
    $total == $distinct
  ' "$body" >/dev/null
}

assert_ps_metadata() {
  local body=$1
  jq -e '
    (.models | type == "array") and
    (.models | all(
      (.size | type == "number" and . > 0) and
      (.size_vram | type == "number" and . > 0) and
      (.digest | type == "string" and test("^sha256:[0-9a-f]{64}$"))
    ))
  ' "$body" >/dev/null
}

assert_version_shape() {
  local body=$1
  jq -e '(.version | type == "string" and test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' "$body" >/dev/null
}

# A recognised-but-unavailable route must answer 501 with the Ollama error
# shape. A 404 reads to a client as "wrong server" rather than "feature off".
assert_not_implemented() {
  local body=$1
  [[ $HTTP_STATUS == 501 ]] || return 1
  jq -e '(.error | type == "string" and (contains("not supported")))' "$body" >/dev/null
}

gate_management() {
  local route method payload response
  payload="$tmp_root/management-body.json"
  printf '%s\n' '{"name":"qwen3.6:27b"}' > "$payload"

  while IFS='|' read -r method route; do
    [[ -n $route ]] || continue
    response="$tmp_root/management-${route//\//-}.json"
    request "$method" "$route" "$payload" "$response" || :
    if assert_not_implemented "$response"; then
      record_body_result management - "$route" "$method" PASS "$response" - - - -
    else
      record_body_result management - "$route" "$method" BLOCKED "$response" - - - "$(error_class "$response")"
    fi
  done <<'ROUTES'
POST|/api/pull
POST|/api/push
POST|/api/create
POST|/api/copy
DELETE|/api/delete
POST|/api/blobs/sha256:0000000000000000000000000000000000000000000000000000000000000000
ROUTES

  # HEAD on a blob must report absence, so a client never starts an upload.
  response="$tmp_root/management-blob-head.json"
  request HEAD /api/blobs/sha256:0000000000000000000000000000000000000000000000000000000000000000 '' "$response" || :
  if [[ $HTTP_STATUS == 404 ]]; then
    record_body_result management - /api/blobs head PASS "$response" - - - -
  else
    record_body_result management - /api/blobs head BLOCKED "$response" - - - "$(error_class "$response")"
  fi
}

# Native errors are a plain string under .error. An object there is OpenAI's
# dialect: jq's has("error") accepts it, and an Ollama client cannot render it.
assert_ollama_error_string() {
  jq -e 'type == "object" and (.error | type == "string") and (.error | length > 0)' "$1" >/dev/null
}

# A partial transfer in the model directory is not a model.
assert_tags_no_partials() {
  jq -e '[.models[].name | select(test("\\.(part|partial|tmp|download|crdownload)(:|$)"))] | length == 0' "$1" >/dev/null
}

# The header, not the backend name: a client picks a prompt dialect from the
# family and sizes its conversation from context_length.
assert_tags_gguf_details() {
  local model=$1 body=$2
  jq -e --arg model "$model" '
    [.models[] | select(.name == $model)] | length == 1 and
    (.[0].details.family | type == "string" and length > 0 and . != "llama-cpp") and
    (.[0].details.context_length | type == "number" and . > 0)
  ' "$body" >/dev/null
}

# raw_request posts a body with no Content-Type override, which makes curl
# send application/x-www-form-urlencoded. Ollama decodes JSON regardless, and
# plenty of scripts and clients rely on that. request() always sets the JSON
# header, which is how a server that depends on it passed every other gate.
raw_request() {
  local route=$1 request_body=$2 response_body=$3 curl_meta
  HTTP_STATUS=000
  HTTP_LATENCY_MS=0
  curl_meta=$(curl -sS --connect-timeout 5 --max-time "$curl_max_time" \
    -X POST --data-binary "@$request_body" \
    -o "$response_body" -w '%{http_code} %{time_total}' "$base_url$route" \
    2>>"$tmp_root/curl-errors") || return 1
  HTTP_STATUS=${curl_meta%% *}
  HTTP_LATENCY_MS=$(awk -v seconds="${curl_meta#* }" 'BEGIN { printf "%.0f", seconds * 1000 }')
}

# What real clients do that the rest of the matrix does not: omit the JSON
# Content-Type, use the names /api/tags hands them, and read .error as text.
gate_client_fidelity() {
  local tags="$tmp_root/fidelity-tags.json" payload="$tmp_root/fidelity-payload.json"
  local response="$tmp_root/fidelity-response.json" name unresolved=''

  if request_expect_2xx GET /api/tags '' "$tags" && assert_tags_no_partials "$tags"; then
    record_body_result client_fidelity - /api/tags no_partial_downloads PASS "$tags" - - - -
  else
    record_body_result client_fidelity - /api/tags no_partial_downloads BLOCKED "$tags" - - - contract_failure
  fi

  if assert_tags_gguf_details 'qwen3.6:27b' "$tags"; then
    record_body_result client_fidelity 'qwen3.6:27b' /api/tags gguf_details PASS "$tags" - - - -
  else
    record_body_result client_fidelity 'qwen3.6:27b' /api/tags gguf_details BLOCKED "$tags" - - - contract_failure
  fi

  # Every advertised name must describe itself, asked the way clients ask:
  # by "model", without a JSON Content-Type.
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    jq -n --arg model "$name" '{model: $model}' > "$payload"
    raw_request /api/show "$payload" "$response" || :
    if [[ ! $HTTP_STATUS =~ ^2 ]]; then
      unresolved+="${unresolved:+,}$name"
    fi
  done < <(jq -r '.models[].name' "$tags")
  if [[ -z $unresolved ]]; then
    record_body_result client_fidelity - /api/show advertised_names_resolve PASS "$tags" - - - -
  else
    printf 'unresolved advertised names: %s\n' "$unresolved" >&2
    record_body_result client_fidelity - /api/show advertised_names_resolve BLOCKED "$tags" - - - contract_failure
  fi

  # An untagged configuration is advertised as name:latest and must be usable
  # under that spelling on the inference routes, not only on /api/show. The
  # 404 for an unknown model comes from the same resolver, so a name that
  # resolves is one that does not produce it.
  unresolved=''
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    jq -n --arg model "$name" '{model: $model, input: []}' > "$payload"
    raw_request /api/embed "$payload" "$response" || :
    if [[ $HTTP_STATUS == 404 ]]; then
      unresolved+="${unresolved:+,}$name"
    fi
  done < <(jq -r '.models[].name | select(endswith(":latest"))' "$tags")
  if [[ -z $unresolved ]]; then
    record_body_result client_fidelity - /api/embed latest_spelling_resolves PASS "$tags" - - - -
  else
    printf 'advertised :latest names the inference path rejects: %s\n' "$unresolved" >&2
    record_body_result client_fidelity - /api/embed latest_spelling_resolves BLOCKED "$tags" - - - contract_failure
  fi

  printf '%s' '{"model":"no-such-model:latest","messages":[{"role":"user","content":"hi"}],"stream":false}' > "$payload"
  if raw_request /api/chat "$payload" "$response" && [[ $HTTP_STATUS == 404 ]] \
    && assert_ollama_error_string "$response"; then
    record_body_result client_fidelity - /api/chat unknown_model_string_error PASS "$response" - - - -
  else
    record_body_result client_fidelity - /api/chat unknown_model_string_error BLOCKED "$response" - - - contract_failure
  fi

  printf '%s' '{"messages":[{"role":"user","content":"hi"}],"stream":false}' > "$payload"
  if raw_request /api/chat "$payload" "$response" && [[ $HTTP_STATUS == 400 ]] \
    && assert_ollama_error_string "$response"; then
    record_body_result client_fidelity - /api/chat missing_model_refused PASS "$response" - - - -
  else
    record_body_result client_fidelity - /api/chat missing_model_refused BLOCKED "$response" - - - contract_failure
  fi

  # The decisive one: without the header the body used to bind to nothing, and
  # the server answered as whichever model was resident, streaming.
  jq -n '{model: "qwen3.6:27b", stream: false, options: {num_predict: 8},
          messages: [{role: "user", content: "Reply with the single word OK."}]}' > "$payload"
  if raw_request /api/chat "$payload" "$response" && [[ $HTTP_STATUS =~ ^2 ]] \
    && jq -e '.model == "qwen3.6:27b" and .done == true' "$response" >/dev/null; then
    record_body_result client_fidelity 'qwen3.6:27b' /api/chat no_content_type PASS "$response" - - - -
  else
    record_body_result client_fidelity 'qwen3.6:27b' /api/chat no_content_type BLOCKED "$response" - - - "$(error_class "$response")"
  fi
}

gate_metadata() {
  local response="$tmp_root/metadata-tags.json"
  if request_expect_2xx GET /api/tags '' "$response" && assert_tags_metadata "$response"; then
    record_body_result metadata - /api/tags size_digest_mtime PASS "$response" - - - -
  else
    record_body_result metadata - /api/tags size_digest_mtime BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  if assert_tags_digests_distinct "$response"; then
    record_body_result metadata - /api/tags distinct_digests PASS "$response" - - - -
  else
    record_body_result metadata - /api/tags distinct_digests BLOCKED "$response" - - - contract_failure
  fi

  response="$tmp_root/metadata-version.json"
  if request_expect_2xx GET /api/version '' "$response" && assert_version_shape "$response"; then
    record_body_result metadata - /api/version shape PASS "$response" - - - -
  else
    record_body_result metadata - /api/version shape BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  # /api/ps only carries rows once something is resident, so load a model
  # first. Without this the assertion would vacuously pass on an empty list.
  local warm_payload="$tmp_root/metadata-warm.json" warm_response="$tmp_root/metadata-warm-response.json"
  write_generate_payload 'qwen3.6:27b' plain "$warm_payload"
  request_expect_2xx POST /api/generate "$warm_payload" "$warm_response" || :

  # A client iterates this field, so an idle server must answer [] not null.
  response="$tmp_root/metadata-ps-empty.json"
  if request_expect_2xx GET /api/ps '' "$response" \
    && jq -e '.models | type == "array"' "$response" >/dev/null; then
    record_body_result metadata - /api/ps list_is_array PASS "$response" - - - -
  else
    record_body_result metadata - /api/ps list_is_array BLOCKED "$response" - - - contract_failure
  fi

  response="$tmp_root/metadata-ps.json"
  if request_expect_2xx GET /api/ps '' "$response" \
    && jq -e '.models | length > 0' "$response" >/dev/null \
    && assert_ps_metadata "$response"; then
    record_body_result metadata - /api/ps size_vram PASS "$response" - - - -
  else
    record_body_result metadata - /api/ps size_vram BLOCKED "$response" - - - "$(error_class "$response")"
  fi
}

gate_generate() {
  local model mode payload response passed payload_json fixtures_dir="$tmp_root/vision-fixtures"
  for model in 'qwen3.6:27b' 'gpt-oss:20b'; do
    for mode in plain system stream json schema; do
      payload="$tmp_root/generate-$mode-${model//:/-}.json"
      response="$tmp_root/generate-$mode-${model//:/-}-response.txt"
      write_generate_payload "$model" "$mode" "$payload"

      passed=0
      if request_expect_2xx POST /api/generate "$payload" "$response"; then
        case $mode in
          stream)
            assert_generate_stream "$response" && passed=1
            ;;
          json|schema)
            assert_no_tool_markup "$response" && assert_generate_structured "$response" && passed=1
            ;;
          *)
            assert_no_tool_markup "$response" && assert_generate_completion "$response" && passed=1
            ;;
        esac
      fi

      if (( passed == 1 )); then
        record_body_result generate "$model" /api/generate "$mode" PASS "$response" - - - -
      else
        record_body_result generate "$model" /api/generate "$mode" BLOCKED "$response" - - - "$(error_class "$response")"
      fi
    done
  done

  # A field this server cannot honor must be refused by name, not accepted and
  # ignored: an ignored field returns a response that looks correct while
  # answering a different question.
  local field
  while IFS='|' read -r field payload_json; do
    [[ -n $field ]] || continue
    payload="$tmp_root/generate-reject-$field.json"
    response="$tmp_root/generate-reject-$field-response.json"
    printf '%s\n' "$payload_json" > "$payload"
    if request_expect_4xx POST /api/generate "$payload" "$response" \
      && jq -e --arg field "$field" '.error | test($field)' "$response" >/dev/null; then
      record_body_result generate 'qwen3.6:27b' /api/generate "reject_$field" PASS "$response" - - - -
    else
      record_body_result generate 'qwen3.6:27b' /api/generate "reject_$field" BLOCKED "$response" - - - "$(error_class "$response")"
    fi
  done <<'REJECTS'
context|{"model":"qwen3.6:27b","stream":false,"prompt":"continue","context":[1,2,3]}
suffix|{"model":"qwen3.6:27b","stream":false,"prompt":"def f(","suffix":"    return x"}
template|{"model":"qwen3.6:27b","stream":false,"prompt":"hi","template":"{{ .Prompt }}"}
REJECTS

  # A stated retention window must be accepted, not rejected as unparseable.
  payload="$tmp_root/generate-keepalive.json"
  response="$tmp_root/generate-keepalive-response.json"
  printf '%s\n' '{"model":"qwen3.6:27b","stream":false,"think":false,"keep_alive":"5m","prompt":"Reply with the single word OK."}' > "$payload"
  if request_expect_2xx POST /api/generate "$payload" "$response" && assert_generate_completion "$response"; then
    record_body_result generate 'qwen3.6:27b' /api/generate keep_alive_window PASS "$response" - - - -
  else
    record_body_result generate 'qwen3.6:27b' /api/generate keep_alive_window BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  # Vision on /api/generate uses the request-level images array rather than a
  # message, so it is a distinct path from /api/chat and needs its own row.
  [[ -d $fixtures_dir ]] || "$script_dir/make-vision-fixtures.sh" "$fixtures_dir"

  payload="$tmp_root/generate-vision-qwen.json"
  response="$tmp_root/generate-vision-qwen-response.json"
  write_generate_vision_payload 'qwen3.6:27b' "$fixtures_dir/color-red.png" 'Identify the dominant color.' "$payload"
  if request_expect_2xx POST /api/generate "$payload" "$response" && assert_generate_vision_answer "$response"; then
    record_body_result generate 'qwen3.6:27b' /api/generate vision PASS "$response" - - - -
  else
    record_body_result generate 'qwen3.6:27b' /api/generate vision BLOCKED "$response" - - - "$(error_class "$response")"
  fi

  payload="$tmp_root/generate-vision-negative.json"
  response="$tmp_root/generate-vision-negative-response.json"
  write_generate_vision_payload 'gpt-oss:20b' "$fixtures_dir/color-red.png" 'Identify the dominant color.' "$payload"
  if request_expect_4xx POST /api/generate "$payload" "$response" && [[ $(error_class "$response") == unsupported_modality ]]; then
    record_body_result vision_negative 'gpt-oss:20b' /api/generate 1 PASS "$response" - - - unsupported_modality
  else
    record_body_result vision_negative 'gpt-oss:20b' /api/generate 1 BLOCKED "$response" - - - "$(error_class "$response")"
  fi
}

gate_contexts() {
  local model tier_name tier
  while IFS='|' read -r model tier_name tier; do
    [[ -n $model ]] || continue
    gate_context_tier "$model" "$tier_name" "$tier"
  done < <(context_tier_matrix)
}

gate_discovery_and_survival() {
  local route response payload stream_response cancellation_pid
  # The root endpoint is a plain-text heartbeat in Ollama, not JSON. Asserting
  # a JSON object against it blocked a row for years of runs while the server
  # was answering exactly as Ollama does. Each route is checked against its own
  # contract.
  response="$tmp_root/discovery-root.txt"
  if request_expect_2xx GET / /dev/null "$response" \
    && grep -Fq 'Ollama is running' "$response"; then
    record_body_result discovery - / 1 PASS "$response" - - - -
  else
    record_body_result discovery - / 1 BLOCKED "$response" - - - contract_failure
  fi

  for route in /api/version /api/tags /api/ps /v1/models; do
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
  local context_label='self-test-context' active_stream="$tmp_root/self-test-active.ndjson"
  local context_results="$tmp_root/self-test-context-results.tsv" context_preflight_results="$tmp_root/self-test-context-preflight-results.tsv"
  local context_matrix="$tmp_root/self-test-context-matrix.txt"
  local context_matrix_output="$tmp_root/self-test-context-matrix-output.txt"
  local context_prompt="$tmp_root/self-test-context-prompt.txt" context_payload="$tmp_root/self-test-context-payload.json"
  local context_valid="$tmp_root/self-test-context-valid.json" context_missing="$tmp_root/self-test-context-missing.json"
  local context_reordered="$tmp_root/self-test-context-reordered.json" context_extra="$tmp_root/self-test-context-extra.json"
  local context_config_valid="$tmp_root/self-test-context-config-valid.json" context_config_wrong="$tmp_root/self-test-context-config-wrong.json"
  local context_low_eval="$tmp_root/self-test-context-low-eval.json" context_high_eval="$tmp_root/self-test-context-high-eval.json"
  local completed_stream="$tmp_root/self-test-completed.ndjson" active_pid completed_pid

  local markup_body="$tmp_root/self-test-markup.json" clean_body="$tmp_root/self-test-clean.json"
  local native_stream="$tmp_root/self-test-native-stream.ndjson"
  local native_stream_prose="$tmp_root/self-test-native-stream-prose.ndjson"
  local native_stream_sse="$tmp_root/self-test-native-stream-sse.txt"
  local openai_stream="$tmp_root/self-test-openai-stream.sse"
  local openai_stream_truncated="$tmp_root/self-test-openai-stream-truncated.sse"

  # The schema must pin both values, or a model that simply follows the prompt
  # passes a test that was meant to prove grammar enforcement.
  printf '%s' "$structured_schema" | jq -e '
    .properties.answer.enum == ["OK"] and .properties.count.const == 42
  ' >/dev/null || return 1

  printf '%s\n' '{"message":{"content":"<function=get_weather>{\"city\":\"Madison\"}"}}' > "$markup_body"
  if assert_no_tool_markup "$markup_body"; then
    return 1
  fi
  printf '%s\n' '{"message":{"content":"It is clear in Madison."}}' > "$clean_body"
  assert_no_tool_markup "$clean_body" || return 1

  # has("error") is not enough: an OpenAI error object satisfies it.
  local error_string="$tmp_root/self-test-error-string.json" error_object="$tmp_root/self-test-error-object.json"
  printf '%s\n' '{"error":"model '"'"'x'"'"' not found"}' > "$error_string"
  printf '%s\n' '{"error":{"code":404,"message":"model \"x\" not found","type":"invalid_request_error"}}' > "$error_object"
  assert_ollama_error_string "$error_string" || return 1
  if assert_ollama_error_string "$error_object"; then
    return 1
  fi

  local tags_clean="$tmp_root/self-test-tags-clean.json" tags_partial="$tmp_root/self-test-tags-partial.json"
  printf '%s\n' '{"models":[{"name":"real:latest","details":{"family":"qwen35","context_length":32768}},{"name":"bare:latest","details":{"family":"llama-cpp"}}]}' > "$tags_clean"
  printf '%s\n' '{"models":[{"name":"real:latest"},{"name":"half.gguf.part:latest"}]}' > "$tags_partial"
  assert_tags_no_partials "$tags_clean" || return 1
  if assert_tags_no_partials "$tags_partial"; then
    return 1
  fi
  assert_tags_gguf_details 'real:latest' "$tags_clean" || return 1
  if assert_tags_gguf_details 'bare:latest' "$tags_clean"; then
    return 1
  fi

  # A load cooldown is resource exhaustion cascading, not a contract failure.
  local cooldown_body="$tmp_root/self-test-cooldown.json"
  printf '%s\n' '{"error":"model load is in cooldown after a recent failure; retry after 2s"}' > "$cooldown_body"
  HTTP_STATUS=500
  [[ $(error_class "$cooldown_body") == resource_exhausted ]] || return 1
  HTTP_STATUS=000

  printf '%s\n' \
    '{"model":"m","message":{"role":"assistant","content":""},"done":false}' \
    '{"model":"m","message":{"role":"assistant","tool_calls":[{"function":{"name":"get_weather","arguments":{"city":"Madison"}}}]},"done":false}' \
    '{"model":"m","message":{"role":"assistant","content":""},"done":true,"done_reason":"stop"}' > "$native_stream"
  assert_native_stream_tool_call "$native_stream" || return 1

  # Prose that describes a call is the failure mode this gate exists to catch.
  printf '%s\n' \
    '{"model":"m","message":{"role":"assistant","content":"<function=get_weather>{\"city\":\"Madison\"}"},"done":false}' \
    '{"model":"m","message":{"role":"assistant","content":""},"done":true,"done_reason":"stop"}' > "$native_stream_prose"
  if assert_native_stream_tool_call "$native_stream_prose"; then
    return 1
  fi

  # SSE framing on the native route is a protocol failure even if the call
  # itself is structured.
  printf '%s\n' \
    'data: {"message":{"tool_calls":[{"function":{"name":"get_weather","arguments":{"city":"Madison"}}}]},"done":false}' \
    'data: {"done":true}' > "$native_stream_sse"
  if assert_native_stream_tool_call "$native_stream_sse"; then
    return 1
  fi

  printf '%s\n' \
    'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"get_weather","arguments":"{\"city\":"}}]}}]}' \
    'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"Madison\"}"}}]}}]}' \
    'data: [DONE]' > "$openai_stream"
  assert_openai_stream_tool_call "$openai_stream" || return 1

  # A stream that never terminates has not proven the call completed.
  printf '%s\n' \
    'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"get_weather","arguments":"{\"city\":\"Madison\"}"}}]}}]}' \
    > "$openai_stream_truncated"
  if assert_openai_stream_tool_call "$openai_stream_truncated"; then
    return 1
  fi

  write_native_structured_payload 'self-test-model' json "$native_payload"
  jq -e '.format == "json" and .messages[0].content == "Return exactly {\"answer\":\"OK\",\"count\":42}."' "$native_payload" >/dev/null || return 1
  write_openai_structured_payload 'self-test-model' json "$openai_payload"
  jq -e '.response_format == {type:"json_object"} and .reasoning_effort == "none" and .messages[0].content == "Return exactly {\"answer\":\"OK\",\"count\":42}."' "$openai_payload" >/dev/null || return 1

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

  # A serialized external request can append this otherwise valid exact-tier
  # line. Without a runtime-issued request ID, it must remain unassociated.
  printf '%s\n' '2026-08-27T00:00:00Z backend n_ctx = 8192' \
    '2026-08-27T00:00:01Z concurrent backend n_ctx = 8192' > "$tmp_root/$context_label-log-after.txt"
  if capture_context_evidence "$context_label" 8192; then
    return 1
  fi

  # An unrelated request can grow a valid allocation owned by the same
  # long-lived container PID. PID ownership is not request ownership.
  printf '%s\n' '1234, 1024 MiB' > "$tmp_root/$context_label-gpu-apps-before.txt"
  printf '%s\n' '1234, 2048 MiB' > "$tmp_root/$context_label-gpu-apps-active.txt"
  printf '%s\n' PID 1234 > "$tmp_root/$context_label-process-active.txt"
  if capture_context_evidence "$context_label" 8192; then
    return 1
  fi

  printf '%s\n' \
    'qwen3.6:27b-8k|8k|8192' \
    'qwen3.6:27b-10k|10k|10240' \
    'qwen3.6:27b-32k|32k|32768' \
    'gpt-oss:20b-8k|8k|8192' \
    'gpt-oss:20b-10k|10k|10240' \
    'gpt-oss:20b-32k|32k|32768' > "$context_matrix"
  context_tier_matrix > "$context_matrix_output"
  cmp -s "$context_matrix" "$context_matrix_output" || return 1

  jq -n '{model_info:{"general.context_length":8192}}' > "$context_config_valid"
  assert_context_alias_config "$context_config_valid" 8192 || return 1
  jq -n '{model_info:{"general.context_length":10240}}' > "$context_config_wrong"
  if assert_context_alias_config "$context_config_wrong" 8192; then
    return 1
  fi

  context_prompt_size_ok 960 1000 || return 1
  if context_prompt_size_ok 1000 1000; then
    return 1
  fi
  if context_prompt_size_ok 940 1000; then
    return 1
  fi
  context_prompt_size_ok 7783 8192 || return 1
  if context_prompt_size_ok 7782 8192; then
    return 1
  fi
  context_marker_positions_ok 1000 50 500 950 || return 1
  if context_marker_positions_ok 1000 50 500 800; then
    return 1
  fi

  local context_marker_a='NOLLAMA_NEEDLE_A_qwen_3_6_27b_8k_8192'
  local context_marker_b='NOLLAMA_NEEDLE_B_qwen_3_6_27b_8k_8192'
  local context_marker_c='NOLLAMA_NEEDLE_C_qwen_3_6_27b_8k_8192'
  write_context_prompt "$context_prompt" 1000 "$context_marker_a" "$context_marker_b" "$context_marker_c"
  grep -Fq "$context_marker_a" "$context_prompt" || return 1
  grep -Fq "$context_marker_b" "$context_prompt" || return 1
  grep -Fq "$context_marker_c" "$context_prompt" || return 1
  grep -Fq 'Reply with only the three sentinels, separated by spaces.' "$context_prompt" || return 1
  write_context_chat_payload 'qwen3.6:27b-8k' 8192 "$context_prompt" "$context_payload"
  jq -e --arg model 'qwen3.6:27b-8k' --arg prompt "$(<"$context_prompt")" '
    .model == $model and .stream == false and .think == false and .keep_alive == 0 and
    .options == {num_ctx:8192,num_predict:512,temperature:0} and
    .messages == [{role:"user",content:$prompt}]
  ' "$context_payload" >/dev/null || return 1

  jq -n --arg a "$context_marker_a" --arg b "$context_marker_b" --arg c "$context_marker_c" '
    {done:true,done_reason:"stop",prompt_eval_count:960,message:{content:($a+" "+$b+" "+$c)}}
  ' > "$context_valid"
  assert_context_response "$context_valid" "$context_marker_a" "$context_marker_b" "$context_marker_c" 950 1000 || return 1
  jq -n --arg a "$context_marker_a" --arg b "$context_marker_b" --arg c "$context_marker_c" '
    {done:true,done_reason:"stop",prompt_eval_count:960,message:{content:($a+" "+$c+" "+$b)}}
  ' > "$context_reordered"
  if assert_context_response "$context_reordered" "$context_marker_a" "$context_marker_b" "$context_marker_c" 950 1000; then
    return 1
  fi
  jq -n --arg a "$context_marker_a" --arg b "$context_marker_b" --arg c "$context_marker_c" '
    {done:true,done_reason:"stop",prompt_eval_count:960,message:{content:("prefix "+$a+" "+$b+" "+$c)}}
  ' > "$context_extra"
  if assert_context_response "$context_extra" "$context_marker_a" "$context_marker_b" "$context_marker_c" 950 1000; then
    return 1
  fi
  jq -n --arg a "$context_marker_a" --arg b "$context_marker_b" '
    {done:true,done_reason:"stop",prompt_eval_count:960,message:{content:($a+" "+$b)}}
  ' > "$context_missing"
  if assert_context_response "$context_missing" "$context_marker_a" "$context_marker_b" "$context_marker_c" 950 1000; then
    return 1
  fi
  jq -n --arg a "$context_marker_a" --arg b "$context_marker_b" --arg c "$context_marker_c" '
    {done:true,done_reason:"stop",prompt_eval_count:900,message:{content:($a+" "+$b+" "+$c)}}
  ' > "$context_low_eval"
  if assert_context_response "$context_low_eval" "$context_marker_a" "$context_marker_b" "$context_marker_c" 950 1000; then
    return 1
  fi
  jq -n --arg a "$context_marker_a" --arg b "$context_marker_b" --arg c "$context_marker_c" '
    {done:true,done_reason:"stop",prompt_eval_count:1000,message:{content:($a+" "+$b+" "+$c)}}
  ' > "$context_high_eval"
  if assert_context_response "$context_high_eval" "$context_marker_a" "$context_marker_b" "$context_marker_c" 950 1000; then
    return 1
  fi

  [[ $(context_failure_status 32768 resource_exhausted) == OUTSIDE-ENVELOPE ]] || return 1
  [[ $(context_failure_status 10240 resource_exhausted) == BLOCKED ]] || return 1
  [[ $(context_failure_status 32768 server_error) == BLOCKED ]] || return 1

  printf 'gate\tmodel\troute\tattempt\tstatus\tlatency_ms\tresponse_keys\tvector_dimensions\ttoken_count\teffective_context\terror_class\n' > "$context_preflight_results"
  tsv_summary="$context_preflight_results"
  HTTP_LATENCY_MS=99
  record_context_preflight_rows self-test-model 8k BLOCKED "$tmp_root/self-test-context-no-response.json" context_alias_unverified
  awk -F '\t' '
    NR == 1 { next }
    { rows++; if ($3 != "/api/show" || $5 != "BLOCKED" || $6 != "99" || $7 != "-" || $9 != "-" || $10 != "-" || $11 != "context_alias_unverified") invalid=1 }
    END { exit (rows == 2 && !invalid) ? 0 : 1 }
  ' "$context_preflight_results" || return 1

  printf 'gate\tmodel\troute\tattempt\tstatus\tlatency_ms\tresponse_keys\tvector_dimensions\ttoken_count\teffective_context\terror_class\n' > "$context_results"
  tsv_summary=$context_results
  blocked_count=0
  outside_envelope_count=0
  HTTP_LATENCY_MS=1
  while IFS='|' read -r model tier_name tier; do
    record_context_rows "$model" "$tier_name" PASS "$context_valid" 960 '>=960' - 1
  done < "$context_matrix"
  awk -F '\t' '
    NR == 1 { next }
    {
      rows++
      if ($1 != "context" || $3 != "/api/chat" || $5 != "PASS" || $9 != "960" || $10 != ">=960") invalid=1
    }
    END { exit (rows == 12 && !invalid) ? 0 : 1 }
  ' "$context_results" || return 1
  [[ $blocked_count == 0 && $outside_envelope_count == 0 ]] || return 1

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

  local json_fixture="$tmp_root/self-test-summary.tsv" json_output="$tmp_root/self-test-summary.json"
  printf 'gate\tmodel\troute\tattempt\tstatus\tlatency_ms\tresponse_keys\tvector_dimensions\ttoken_count\teffective_context\terror_class\n' > "$json_fixture"
  printf 'embeddings\tself-test-model\t/api/embed\t1\tPASS\t1\tembeddings\t1024\t7\t512\t-\n' >> "$json_fixture"
  printf 'errors\t-\t/api/embed\tinvalid\tBLOCKED\t2\terror\t-\t-\t-\tclient_error\n' >> "$json_fixture"
  tsv_summary="$json_fixture"
  json_summary="$json_output"
  write_json_summary
  jq -e '
    length == 2 and
    .[0] == {
      gate: "embeddings",
      model: "self-test-model",
      route: "/api/embed",
      attempt: "1",
      status: "PASS",
      latency_ms: "1",
      response_keys: "embeddings",
      vector_dimensions: "1024",
      token_count: "7",
      effective_context: "512",
      error_class: "-"
    } and
    .[1] == {
      gate: "errors",
      model: "-",
      route: "/api/embed",
      attempt: "invalid",
      status: "BLOCKED",
      latency_ms: "2",
      response_keys: "error",
      vector_dimensions: "-",
      token_count: "-",
      effective_context: "-",
      error_class: "client_error"
    }
  ' "$json_output" >/dev/null || return 1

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
gate_generate
gate_metadata
gate_client_fidelity
gate_management
gate_contexts
gate_discovery_and_survival
finish
