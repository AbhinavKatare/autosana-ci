#!/bin/bash
# LLM provider abstraction and HTTP clients (anthropic, groq) for Autosana Triage.
# Sourced by triage.sh; uses bash, curl and jq only.
#
# Official references consulted:
#   - Anthropic: https://platform.claude.com/docs/en/api/versioning (2026-10-21)
#   - Groq Chat: https://console.groq.com/docs/api-reference (POST /openai/v1/chat/completions)
#   - Groq JSON: https://console.groq.com/docs/structured-outputs (response_format json_object)
#   - Groq 429s: https://console.groq.com/docs/rate-limits (retry-after header in seconds)

ANTHROPIC_API_VERSION="2026-10-21"

# call_llm <system_prompt> <user_content>
# Dispatches to the configured LLM provider (anthropic | groq).
# Prints the extracted assistant text on stdout and returns 0, or prints a
# safe error message on stderr and returns non-zero.
# Never prints LLM_API_KEY. Never prints prompts or raw responses unless
# TRIAGE_DEBUG is non-empty (and even then, only to stderr and never the key).
call_llm() {
  local system_prompt="$1" user_content="$2"
  local provider="${LLM_PROVIDER_LOWER:-}"
  if [ -z "$provider" ]; then
    provider=$(printf '%s' "${LLM_PROVIDER:-anthropic}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
  fi

  if [ -z "${LLM_API_KEY:-}" ] || [ -z "${LLM_MODEL:-}" ]; then
    echo "❌ ERROR: LLM_API_KEY and LLM_MODEL must be set before calling call_llm." >&2
    return 1
  fi

  case "$provider" in
    anthropic)
      call_llm_anthropic "$system_prompt" "$user_content"
      ;;
    groq)
      call_llm_groq "$system_prompt" "$user_content"
      ;;
    *)
      echo "❌ ERROR: unsupported llm-provider '$provider'; supported: anthropic, groq" >&2
      return 1
      ;;
  esac
}

# call_llm_anthropic <system_prompt> <user_content>
# Anthropic Messages API client (version 2026-10-21 removes temperature/top_p/top_k).
call_llm_anthropic() {
  local system_prompt="$1" user_content="$2"
  local base_url="${ANTHROPIC_API_URL:-https://api.anthropic.com}"
  local max_tokens="${LLM_MAX_TOKENS:-1024}"
  local payload
  payload=$(jq -n -c -a \
    --arg model "$LLM_MODEL" \
    --arg system "$system_prompt" \
    --arg user "$user_content" \
    --argjson max_tokens "$max_tokens" \
    '{
      model: $model,
      max_tokens: $max_tokens,
      system: $system,
      messages: [{role: "user", content: $user}]
    }')

  if [ -n "${TRIAGE_DEBUG:-}" ]; then
    printf '[TRIAGE_DEBUG] Anthropic request payload: %s\n' "$payload" >&2
  fi

  local max_retries=3 attempt=0 delay=2
  local body_file raw_out curl_rc http_status response_body

  while true; do
    body_file=$(mktemp)
    set +e
    raw_out=$(curl -s -X POST "$base_url/v1/messages" \
      --connect-timeout 30 \
      --max-time 300 \
      -H "x-api-key: $LLM_API_KEY" \
      -H "anthropic-version: $ANTHROPIC_API_VERSION" \
      -H "content-type: application/json" \
      -d "$payload" \
      -o "$body_file" \
      -w "\nHTTP Status: %{http_code}\n")
    curl_rc=$?
    set -e

    response_body=""
    if [ -f "$body_file" ]; then
      response_body=$(cat "$body_file")
      rm -f "$body_file"
    fi

    if [ -n "${TRIAGE_DEBUG:-}" ]; then
      printf '[TRIAGE_DEBUG] curl_rc=%s status_meta=%s raw_response=%s\n' "$curl_rc" "$raw_out" "$response_body" >&2
    fi

    if [ "$curl_rc" -ne 0 ]; then
      echo "❌ ERROR: LLM request failed (curl exit $curl_rc)." >&2
      return 1
    fi

    http_status=$(printf '%s\n' "$raw_out" | grep "HTTP Status:" | cut -d' ' -f3)

    if [ "$http_status" = "429" ] || [[ "$http_status" =~ ^5[0-9][0-9]$ ]]; then
      if [ "$attempt" -lt "$max_retries" ]; then
        attempt=$((attempt + 1))
        sleep "$delay"
        delay=$((delay * 2))
        continue
      fi
      echo "❌ ERROR: LLM API returned HTTP $http_status after $((max_retries + 1)) attempts." >&2
      return 1
    fi

    if [ "$http_status" != "200" ]; then
      local err_type=""
      err_type=$(printf '%s' "$response_body" | jq -r '.error.type // empty' 2>/dev/null || true)
      if [ -n "$err_type" ]; then
        echo "❌ ERROR: LLM API returned HTTP ${http_status:-unknown} ($err_type)." >&2
      else
        echo "❌ ERROR: LLM API returned HTTP ${http_status:-unknown}." >&2
      fi
      return 1
    fi

    break
  done

  if ! printf '%s' "$response_body" | jq empty 2>/dev/null; then
    echo "❌ ERROR: LLM API returned malformed JSON." >&2
    return 1
  fi

  local stop_reason=""
  stop_reason=$(printf '%s' "$response_body" | jq -r '.stop_reason // empty' 2>/dev/null || true)
  if [ "$stop_reason" = "refusal" ]; then
    echo "❌ ERROR: LLM declined to respond (stop_reason=refusal)." >&2
    return 1
  fi

  local extracted
  if ! extracted=$(printf '%s' "$response_body" | jq -e -r '
    if (.content | type) == "array" then
      ([.content[] | select(type == "object" and .type == "text" and (.text | type) == "string") | .text] | join("\n"))
    else
      error("missing content array")
    end
    | select(length > 0)
  ' 2>/dev/null); then
    echo "❌ ERROR: LLM API response did not contain a text block." >&2
    return 1
  fi

  if [ -n "${TRIAGE_USAGE_FILE:-}" ]; then
    printf '%s' "$response_body" | jq -c '{
      input_tokens: (.usage.input_tokens // 0),
      output_tokens: (.usage.output_tokens // 0)
    }' >> "$TRIAGE_USAGE_FILE" 2>/dev/null || true
  fi

  printf '%s\n' "$extracted"
}

# call_llm_groq <system_prompt> <user_content>
# Groq OpenAI-compatible Chat Completions client.
# Uses max_completion_tokens (Groq API Reference marks max_tokens deprecated)
# and response_format {"type": "json_object"} by default (set GROQ_JSON_MODE=false
# if using a model that rejects json_object).
call_llm_groq() {
  local system_prompt="$1" user_content="$2"
  local base_url="${GROQ_API_URL:-https://api.groq.com/openai/v1}"
  local max_tokens="${LLM_MAX_TOKENS:-1024}"
  local json_mode
  json_mode=$(printf '%s' "${GROQ_JSON_MODE:-true}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')

  local payload
  payload=$(jq -n -c -a \
    --arg model "$LLM_MODEL" \
    --arg system "$system_prompt" \
    --arg user "$user_content" \
    --argjson max_tokens "$max_tokens" \
    --arg json_mode "$json_mode" \
    '{
      model: $model,
      messages: [
        {role: "system", content: $system},
        {role: "user", content: $user}
      ],
      temperature: 0,
      max_completion_tokens: $max_tokens
    } + (if $json_mode == "true" then {response_format: {type: "json_object"}} else {} end)')

  if [ -n "${TRIAGE_DEBUG:-}" ]; then
    printf '[TRIAGE_DEBUG] Groq request payload: %s\n' "$payload" >&2
  fi

  local max_retries=3 attempt=0 delay=2
  local body_file header_file raw_out curl_rc http_status response_body retry_after sleep_secs

  while true; do
    body_file=$(mktemp)
    header_file=$(mktemp)
    set +e
    raw_out=$(curl -s -X POST "$base_url/chat/completions" \
      --connect-timeout 30 \
      --max-time 300 \
      -H "Authorization: Bearer $LLM_API_KEY" \
      -H "Content-Type: application/json" \
      -d "$payload" \
      -D "$header_file" \
      -o "$body_file" \
      -w "\nHTTP Status: %{http_code}\n")
    curl_rc=$?
    set -e

    response_body=""
    if [ -f "$body_file" ]; then
      response_body=$(cat "$body_file")
      rm -f "$body_file"
    fi

    retry_after=""
    if [ -f "$header_file" ]; then
      retry_after=$(tr -d '\r' < "$header_file" | awk 'tolower($1) == "retry-after:" {print $2; exit}')
      rm -f "$header_file"
    fi

    if [ -n "${TRIAGE_DEBUG:-}" ]; then
      printf '[TRIAGE_DEBUG] curl_rc=%s status_meta=%s raw_response=%s\n' "$curl_rc" "$raw_out" "$response_body" >&2
    fi

    if [ "$curl_rc" -ne 0 ]; then
      echo "❌ ERROR: Groq request failed (curl exit $curl_rc)." >&2
      return 1
    fi

    http_status=$(printf '%s\n' "$raw_out" | grep "HTTP Status:" | cut -d' ' -f3)

    if [ "$http_status" = "429" ] || [[ "$http_status" =~ ^5[0-9][0-9]$ ]]; then
      if [ "$attempt" -lt "$max_retries" ]; then
        attempt=$((attempt + 1))
        if [[ "$retry_after" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
          sleep_secs=$(awk -v r="$retry_after" 'BEGIN { s = int(r); if (r > s) s++; if (s < 1) s = 1; if (s > 120) s = 120; print s }')
          sleep "$sleep_secs"
        else
          sleep "$delay"
          delay=$((delay * 2))
        fi
        continue
      fi
      echo "❌ ERROR: Groq API returned HTTP $http_status after $((max_retries + 1)) attempts." >&2
      return 1
    fi

    if [ "$http_status" != "200" ]; then
      local err_type=""
      err_type=$(printf '%s' "$response_body" | jq -r '.error.type // .error.code // empty' 2>/dev/null || true)
      if [ -n "$err_type" ]; then
        echo "❌ ERROR: Groq API returned HTTP ${http_status:-unknown} ($err_type)." >&2
      else
        echo "❌ ERROR: Groq API returned HTTP ${http_status:-unknown}." >&2
      fi
      return 1
    fi

    break
  done

  if ! printf '%s' "$response_body" | jq empty 2>/dev/null; then
    echo "❌ ERROR: Groq API returned malformed JSON." >&2
    return 1
  fi

  if ! printf '%s' "$response_body" | jq -e '(.choices | type) == "array" and (.choices | length) > 0' >/dev/null 2>&1; then
    echo "❌ ERROR: Groq API response contained empty choices." >&2
    return 1
  fi

  local finish_reason=""
  finish_reason=$(printf '%s' "$response_body" | jq -r '.choices[0].finish_reason // empty' 2>/dev/null || true)
  if [ "$finish_reason" = "length" ]; then
    echo "❌ ERROR: Groq API response truncated at token limit (finish_reason=length)." >&2
    return 1
  fi

  local extracted
  if ! extracted=$(printf '%s' "$response_body" | jq -e -r '
    .choices[0].message.content
    | select(type == "string" and length > 0)
  ' 2>/dev/null); then
    echo "❌ ERROR: Groq API response did not contain message content." >&2
    return 1
  fi

  if [ -n "${TRIAGE_USAGE_FILE:-}" ]; then
    printf '%s' "$response_body" | jq -c '{
      input_tokens: (.usage.prompt_tokens // 0),
      output_tokens: (.usage.completion_tokens // 0)
    }' >> "$TRIAGE_USAGE_FILE" 2>/dev/null || true
  fi

  printf '%s\n' "$extracted"
}
