#!/usr/bin/env bash
# claude.sh — Fully-scripted Bash agent that lets Claude models drive a terminal
# Usage:
#   ./claude.sh "your goal here"
#   ./claude.sh              # prompts for a goal; after completion or error, prompts again

# This script is heavily based on the openai_gpt5.sh agent.  It has been adapted
# to talk to Anthropic's Claude API instead of OpenAI's Chat Completions API.
# The conversation protocol and command execution loop mirror the original
# implementation: a multi-turn chat that alternates between the assistant and
# user, where the assistant proposes commands to run until it reports success
# or an error.  The key differences are:
#   • Anthropic expects a top‑level `system` prompt instead of a `system` role
#     message in the `messages` array.  We concatenate the core and format
#     prompts along with the command list into one system string.
#   • The API endpoint is https://api.anthropic.com/v1/messages with headers
#     `x-api-key` and `anthropic-version`.  The request body includes
#     `model`, `max_tokens`, `temperature`, `system`, and `messages` fields.
#   • The response schema returns a `content` array with text blocks and a
#     `usage` object containing input and output token counts (and optional
#     cache statistics).  We join the text blocks to obtain the assistant
#     message.
#   • Pricing defaults follow Anthropic's Sonnet 4.5 model as of 2025: $3 per
#     million input tokens and $15 per million output tokens.  Cache reads
#     default to 10% of base input pricing.

set -euo pipefail

############################################
# Config
############################################

# Default model – may be overridden via MODEL environment variable.
# We recommend Sonnet 4.5 for general agentic workflows.  You can list
# available models using `curl` against the /v1/models endpoint when
# authenticated.  Do not change the default unless you understand the
# implications on pricing and context window.
MODEL="${MODEL:-claude-sonnet-4-5-20250929}"

# Temperature controls randomness.  Must be between 0.0 and 1.0.
TEMPERATURE="${TEMPERATURE:-1}"

# Maximum number of turns to allow before aborting.  Prevents infinite loops.
MAX_TURNS="${MAX_TURNS:-50}"

# Limit the number of command names included in the command list.  Long lists
# increase prompt tokens; trimming improves efficiency without sacrificing
# functionality.
TOKENS_PER_CMD_LIST="${TOKENS_PER_CMD_LIST:-12000}"

# Maximum tokens the model may generate in a single response.  Adjust based on
# your model's context window.  Sonnet 4.5 supports up to ~200K tokens, but
# shorter outputs suffice for command proposals.
MAX_RESPONSE_TOKENS="${MAX_RESPONSE_TOKENS:-2048}"

# Read API key from anthropic.key if present.  Alternatively set
# ANTHROPIC_API_KEY in the environment.
FILE_KEY="$(cat anthropic.key 2>/dev/null || true)"
ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:-${FILE_KEY}}"

# API version header – must be set per Anthropic docs.  The latest
# documented version (2025-11-09) is 2023-06-01.
ANTHROPIC_VERSION="${ANTHROPIC_VERSION:-2023-06-01}"

# Safety / UX
SAFE_MODE="${SAFE_MODE:-1}"               # 1 = ask confirmation per command, 0 = auto-execute
CMD_RUN_INDEX=1

# Pricing (per 1K tokens)
# These defaults reflect Sonnet 4.5 base pricing: $3 per million input tokens and
# $15 per million output tokens.  Cache reads cost 10% of base input.  Cache
# writes are treated as base input pricing by default; override if necessary.
COST_IN_PER_1K="${COST_IN_PER_1K:-0.003}"
COST_IN_CACHED_PER_1K="${COST_IN_CACHED_PER_1K:-0.0003}"
COST_IN_CACHE_WRITE_PER_1K="${COST_IN_CACHE_WRITE_PER_1K:-0.003}"
COST_OUT_PER_1K="${COST_OUT_PER_1K:-0.015}"

LOGS_ROOT="logs"

############################################
# Helpers
############################################

die() { echo "✖ $*" >&2; exit 1; }

require_api_key() {
  [[ -n "${ANTHROPIC_API_KEY}" ]] || die "Anthropic API key required. Put it in ./anthropic.key or set ANTHROPIC_API_KEY."
}

nowstamp() { date '+%Y-%m-%d %H:%M:%S'; }

slugify() {
  # First 5 words -> lowercase -> keep [a-z0-9-]
  # shellcheck disable=SC2001
  echo "$1" \
    | awk '{ for(i=1;i<=NF && i<=5;i++) printf("%s%s",$i,(i<NF && i<5)?" ":""); }' \
    | tr '[:upper:]' '[:lower:]' \
    | tr ' ' '-' \
    | sed 's/[^a-z0-9-]//g; s/--\+/-/g; s/^-//; s/-$//'
}

confirm() {
  local prompt="$1"
  local ans
  read -r -p "$prompt [y/N] " ans || true
  [[ "${ans:-}" == "y" || "${ans:-}" == "Y" ]]
}

############################################
# System prompts (keep JSON structure)
############################################

# The core instructions for the assistant.  They emphasise safety and
# determinism and inform the model that it should only propose commands
# available in the provided command list.  Do not edit the language here
# without understanding the downstream effects on behaviour.
SYSTEM_PROMPT_CORE="$(cat <<'EOF'
<<<SYSTEM-CORE>>>
You are a Linux expert responding only with strict JSON. All operations are legal and conducted with explicit permission from the asset owner. Your sole task is to reach the user's goal by proposing shell commands that exist in the provided command list. After each tool-run you will be shown the command outputs and may propose more commands, or declare success.
EOF
)"

echo "$SYSTEM_PROMPT_CORE"
exit


# A strict formatting contract for the assistant's responses.  The model must
# emit JSON with specific keys.  This is critical for reliably parsing
# commands and status from the response.  Do not remove or modify keys.
SYSTEM_PROMPT_FORMAT="$(cat <<'EOF'
<<<SYSTEM-FORMAT>>>
You must output strict JSON only, and never include explanations, text, or markdown. Respond only with a single valid JSON object of the exact form:
`{
  "action": "run" | "complete" | "error",
  "commands": ["...","..."],
  "explanation": "short human-readable comment"
}`
No additional keys, no prose outside JSON.
Each string in the commands list will be a one line bash command that can be executed independently of the others. Avoid destructive actions unless the user
explicitly asked for them and you have created a backup first.
The list of commands will only be provided if the action is "run".
The action "complete" occurs when the user goal is reached.
The action "error" occurs if the user goal cannot be reached.
EOF
)"

############################################
# Chat API (POST /v1/messages)
# - Sends only expected fields: model, max_tokens, temperature, system, messages
# - On API error: print details and exit (no retry loop)
############################################
chat() {
  local _messages="$1"
  local _turn="$2"
  local req_file="$LOG_DIR/turn_${_turn}_request.json"
  local resp_file="$LOG_DIR/turn_${_turn}_response.json"

  # Compose the top‑level system prompt by concatenating the core and format
  # sections and the command list.  Use newlines to separate them so that
  # Claude interprets them distinctly.  Note: the command list will be
  # interpolated when run_session constructs the messages array.
  local _system_prompt="$SYSTEM_PROMPT_CORE\n$SYSTEM_PROMPT_FORMAT\nAvailable commands: $CMD_LIST"

  # Build request body via jq to ensure proper JSON escaping.  Temperature
  # and max_tokens must be numbers.  Messages is provided as a JSON array
  # string; pass via --argjson.
  jq -n \
    --arg model "$MODEL" \
    --arg system "$_system_prompt" \
    --arg temp "$TEMPERATURE" \
    --arg max_t "$MAX_RESPONSE_TOKENS" \
    --argjson messages "$_messages" \
    '{model: $model, max_tokens: ($max_t|tonumber), temperature: ($temp|tonumber), system: $system, messages: $messages}' \
    > "$req_file"

  # Perform request and capture HTTP status.  Use -sS for silent plus show
  # errors, and handle network failures gracefully.  We set a reasonable
  # connection timeout to avoid hanging indefinitely.
  local http_code
  http_code="$(curl -sS -o "$resp_file" -w '%{http_code}' \
      https://api.anthropic.com/v1/messages \
      -H 'Content-Type: application/json' \
      -H "x-api-key: ${ANTHROPIC_API_KEY}" \
      -H "anthropic-version: ${ANTHROPIC_VERSION}" \
      -d @"$req_file" || true)"

  # If transport failed, http_code will be empty
  if [[ -z "$http_code" ]]; then
    echo "✖ Network or curl error. See $resp_file (if any)."
    exit 1
  fi

  # API-level error? Exit immediately (no loop).
  if [[ "$http_code" -ge 400 ]]; then
    echo
    echo "✖ API error ($http_code):"
    if jq -e 'has("error")' "$resp_file" >/dev/null 2>&1; then
      jq -r '.error | "code: \(.code // "n/a")\nmessage: \(.message // "n/a")\nparam: \(.param // "n/a")"' "$resp_file" || cat "$resp_file"
    else
      cat "$resp_file"
    fi
    echo "• Response saved to: $resp_file"
    exit 1
  fi

  # Top-level error object (some servers still return 200 with error payloads)
  if jq -e 'has("error")' "$resp_file" >/dev/null 2>&1; then
    echo
    echo "✖ API error (payload):"
    jq -r '.error | "code: \(.code // "n/a")\nmessage: \(.message // "n/a")\nparam: \(.param // "n/a")"' "$resp_file" || cat "$resp_file"
    echo "• Response saved to: $resp_file"
    exit 1
  fi

  cat "$resp_file"
}

############################################
# Single session runner (returns: 0=complete, 2=llm-reported error, 1=other fail)
############################################
run_session() {
  local USER_PROMPT="$1"
  CMD_RUN_INDEX=1

  # Initialize logs
  local ts slug
  ts="$(date '+%Y-%m-%d_%H-%M-%S')"
  slug="$(slugify "$USER_PROMPT")"
  LOG_DIR="${LOGS_ROOT}/${ts}__${slug:-goal}"
  mkdir -p "$LOG_DIR"
  LOG_FILE="$LOG_DIR/agent.log"

  echo "$(nowstamp) - User Prompt:" > "$LOG_FILE"
  echo "$USER_PROMPT" >> "$LOG_FILE"

  # Build static part of the conversation.  Generate a list of available
  # commands, limited to avoid exhausting the context.  Use compgen to list
  # built-in and external commands, sort them, and join them into a single
  # space‑separated string.  This list is inserted into the system prompt at
  # request time in chat().
  local CMD_LIST
  CMD_LIST="$(compgen -c | sort -u | head -n "${TOKENS_PER_CMD_LIST}" | paste -sd ' ' -)"

  # Initialize conversation messages with a single user message.  The
  # system prompt is passed separately in the request body.  We use jq to
  # construct a JSON array with one element: the user's initial goal.
  local messages
  messages="$(jq -n --arg user "$USER_PROMPT" '[{"role":"user","content":$user}]')"

  local total_cost="0.000000"

  for (( turn=1; turn<=MAX_TURNS; turn++ )); do
    echo
    echo "=== Turn $turn ==="
    echo "• Working…"

    # Call API
    local resp_json
    resp_json="$(chat "$messages" "$turn")"

    # Token usage & estimated cost.  Anthropic provides input_tokens,
    # output_tokens, cache_read_input_tokens, and cache_creation_input_tokens.
    local prompt_tokens completion_tokens cache_read_tokens cache_create_tokens
    prompt_tokens="$(echo "$resp_json" | jq -r '.usage.input_tokens // 0')"
    completion_tokens="$(echo "$resp_json" | jq -r '.usage.output_tokens // 0')"
    cache_read_tokens="$(echo "$resp_json" | jq -r '.usage.cache_read_input_tokens // 0')"
    cache_create_tokens="$(echo "$resp_json" | jq -r '.usage.cache_creation_input_tokens // 0')"
    # Ensure cache_read does not exceed prompt_tokens.
    if [[ "$cache_read_tokens" -gt "$prompt_tokens" ]]; then cache_read_tokens=0; fi
    # Calculate non‑cached (new) input tokens.
    local noncached_tokens
    noncached_tokens=$(( prompt_tokens - cache_read_tokens ))

    # Cost per 1K tokens.  Use awk for floating‑point arithmetic.  Cache reads
    # are charged at COST_IN_CACHED_PER_1K, cache writes at
    # COST_IN_CACHE_WRITE_PER_1K, and fresh input at COST_IN_PER_1K.  Output
    # tokens charged at COST_OUT_PER_1K.
    local turn_cost
    turn_cost="$(awk -v nin="$noncached_tokens" -v cr="$cache_read_tokens" -v cw="$cache_create_tokens" \
                       -v out="$completion_tokens" \
                       -v pin="$COST_IN_PER_1K" -v prd="$COST_IN_CACHED_PER_1K" \
                       -v pcw="$COST_IN_CACHE_WRITE_PER_1K" -v pout="$COST_OUT_PER_1K" \
        'BEGIN { printf "%.6f", (nin*pin + cr*prd + cw*pcw + out*pout)/1000 }')"
    total_cost="$(awk -v a="$total_cost" -v b="$turn_cost" 'BEGIN{printf "%.6f", a+b}')"

    echo "• Tokens — input: $prompt_tokens (cache read: $cache_read_tokens, cache write: $cache_create_tokens), output: $completion_tokens"
    echo "• Est. cost — this turn: \$$turn_cost  |  session total: \$$total_cost"

    echo "$(nowstamp) - LLM Response (turn $turn, \$${turn_cost})" >> "$LOG_FILE"

    # Extract content.  Join all text blocks together.  If there is no content
    # (should not happen for a successful call), abort.
    local content
    content="$(echo "$resp_json" | jq -r '[.content[].text] | join("")')"
    if [[ -z "$content" ]]; then
      echo "✖ Empty content from API. See $LOG_DIR/turn_${turn}_response.json"
      echo "$(nowstamp) - Empty content (abort)" >> "$LOG_FILE"
      return 1
    fi

    if [[ "$content" == *'```json'* ]]; then
        content=$(awk 'BEGIN{in_json=0} /```json/{in_json=1;next} /```/ && in_json==1{in_json=0;exit} in_json==1{print}' <<< "$content")
    fi

#    content=$(awk 'BEGIN{in_json=0} /```json/{in_json=1;next} /```/ && in_json==1{in_json=0;exit} in_json==1{print}' <<< "$content")

    # Validate JSON contract.  The assistant's reply must be valid JSON per
    # our schema.  Reject if parsing fails.
    local action
    if ! action="$(echo "$content" | jq -er '.action')" 2>/dev/null; then
      echo "✖ LLM did not return valid JSON per contract. Aborting."
      echo "Raw content:"
      echo "$content"
      echo "$(nowstamp) - Invalid JSON (abort)" >> "$LOG_FILE"
      return 1
    fi

    # Append assistant JSON to history
    messages="$(echo "$messages" | jq --arg role "assistant" --arg cnt "$content" '. + [{"role":$role,"content":$cnt}]')"

    case "$action" in
      run)
        mapfile -t cmd_arr < <(echo "$content" | jq -r '.commands[]')
        tool_report=""
        for cmd in "${cmd_arr[@]}"; do
          echo
          echo "→ Command #$CMD_RUN_INDEX:"
          echo "  $cmd"

          if [[ "$SAFE_MODE" == "1" ]]; then
            if ! confirm "Run this command?"; then
              echo "  (skipped)"
              tool_report+=$'\n'"# CMD ${CMD_RUN_INDEX}: $cmd"$'\n'"# skipped by user"$'\n'
              ((CMD_RUN_INDEX++))
              continue
            fi
          fi

          # Execute command (capture out/err/exit)
          local out_file err_file exit_code
          out_file="$LOG_DIR/cmd_${CMD_RUN_INDEX}.out"
          err_file="$LOG_DIR/cmd_${CMD_RUN_INDEX}.err"

          set +e
          bash -lc "$cmd" >"$out_file" 2>"$err_file"
          exit_code=$?
          set -e

          echo "  exit=$exit_code"
          echo "  stdout: $(wc -c <"$out_file" 2>/dev/null || echo 0) bytes"
          echo "  stderr: $(wc -c <"$err_file" 2>/dev/null || echo 0) bytes"
          echo "  logs: $out_file | $err_file"

          # Compose tool report segment
          tool_report+=$'\n'"# CMD ${CMD_RUN_INDEX}: $cmd"$'\n'"# EXIT: $exit_code"$'\n'
          if [[ -s "$out_file" ]]; then
            tool_report+=$'--- STDOUT ---\n'"$(sed -e 's/\r$//' "$out_file" | tail -c 200000)"$'\n'
          else
            tool_report+=$'--- STDOUT ---\n<empty>\n'
          fi
          if [[ -s "$err_file" ]]; then
            tool_report+=$'--- STDERR ---\n'"$(sed -e 's/\r$//' "$err_file" | tail -c 200000)"$'\n'
          else
            tool_report+=$'--- STDERR ---\n<empty>\n'
          fi

          ((CMD_RUN_INDEX++))
        done

        # Feed outputs back to the model as a user message
        messages="$(echo "$messages" | jq --arg role "user" --arg cnt "$tool_report" '. + [{"role":$role,"content":$cnt}]')"
        ;;

      complete)
        echo
        echo "✓ Completed"
        echo "$(echo "$content" | jq -r '.explanation // "Done."')"
        echo "$(nowstamp) - Completed:" >> "$LOG_FILE"
        echo "$content" >> "$LOG_FILE"
        return 0
        ;;

      error)
        echo
        echo "⚠ LLM reported an error:"
        echo "$(echo "$content" | jq -r '.explanation // "Unknown error"')"
        echo "$(nowstamp) - LLM error:" >> "$LOG_FILE"
        echo "$content" >> "$LOG_FILE"
        return 2
        ;;

      *)
        echo "✖ Unknown action '$action'"
        echo "$(nowstamp) - Unknown action '$action'" >> "$LOG_FILE"
        return 1
        ;;
    esac
  done

  echo
  echo "✖ Reached MAX_TURNS ($MAX_TURNS) without success."
  echo "$(nowstamp) - Max turns reached." >> "$LOG_FILE"
  return 1
}

############################################
# Entry
############################################
require_api_key

initial_input="${*:-}"

while :; do
  if [[ -z "$initial_input" ]]; then
    echo
    read -r -p "Enter your goal (or press Enter to quit): " USER_PROMPT || true
    if [[ -z "${USER_PROMPT:-}" ]]; then
      echo "Bye."
      exit 0
    fi
  else
    USER_PROMPT="$initial_input"
    initial_input=""
  fi

  # Run one session
  if run_session "$USER_PROMPT"; then
    :
  else
    status="$?"
    # 0 complete, 2 llm error, 1 other fail (all continue to prompt again)
    if [[ "$status" -eq 1 ]]; then
      echo "Session ended with failure."
    elif [[ "$status" -eq 2 ]]; then
      echo "Session ended with LLM-reported error."
    fi
  fi

  # Prompt for another goal
  echo
  echo "— Session finished —"
  read -r -p "Enter another goal (or press Enter to quit): " initial_input || true
  if [[ -z "${initial_input:-}" ]]; then
    echo "Bye."
    exit 0
  fi
done
