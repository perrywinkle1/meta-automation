#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
META_AUTOMATION_HOME="${META_AUTOMATION_HOME:-$HOME/meta-automation}"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/swarm-protocol.sh"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/swarm-patterns.sh"
# shellcheck source=/dev/null
if [[ -f "$META_AUTOMATION_HOME/lib/context-injector.sh" ]]; then
    source "$META_AUTOMATION_HOME/lib/context-injector.sh"
fi
# shellcheck source=/dev/null
if [[ -f "$META_AUTOMATION_HOME/lib/swarm-data.sh" ]]; then
    source "$META_AUTOMATION_HOME/lib/swarm-data.sh"
fi
# shellcheck source=/dev/null
if [[ -f "$META_AUTOMATION_HOME/lib/error-classifier.sh" ]]; then
    source "$META_AUTOMATION_HOME/lib/error-classifier.sh"
fi

# Source central feature flags (defines SWARM_AUTONOMY_MODE, SWARM_FEATURE_* defaults)
# shellcheck source=/dev/null
if [[ -f "$META_AUTOMATION_HOME/lib/swarm-features.sh" ]]; then
    source "$META_AUTOMATION_HOME/lib/swarm-features.sh"
fi

# Source semantic memory if enabled (must come after swarm-features.sh)
# shellcheck source=/dev/null
if [[ "${SWARM_FEATURE_SEMANTIC_MEMORY:-0}" == "1" && -f "$META_AUTOMATION_HOME/lib/semantic-memory.sh" ]]; then
    source "$META_AUTOMATION_HOME/lib/semantic-memory.sh"
    if type init_semantic_memory &>/dev/null; then
        init_semantic_memory 2>/dev/null || true
    fi
fi

# Source quality gate library if enabled
# shellcheck source=/dev/null
if [[ "${SWARM_FEATURE_QUALITY_GATES:-1}" == "1" && -f "$META_AUTOMATION_HOME/lib/quality-gate.sh" ]]; then
    source "$META_AUTOMATION_HOME/lib/quality-gate.sh"
fi

# Source planning layer if enabled
# shellcheck source=/dev/null
if [[ "${SWARM_FEATURE_PLANNING:-0}" == "1" && -f "$META_AUTOMATION_HOME/lib/planner.sh" ]]; then
    source "$META_AUTOMATION_HOME/lib/planner.sh"
fi

SWARM_SESSION="${SWARM_SESSION:-}"
SWARM_AGENT_ID="${SWARM_AGENT_ID:-}"
SWARM_TASK_NAME="${SWARM_TASK_NAME:-}"
SWARM_PROMPT_FILE="${SWARM_PROMPT_FILE:-}"
SWARM_TASK_DIR="${SWARM_TASK_DIR:-}"
SWARM_HEARTBEAT_INTERVAL="${SWARM_HEARTBEAT_INTERVAL:-30}"
SWARM_PATTERN_SHARING="${SWARM_PATTERN_SHARING:-true}"
SWARM_TASK_BROADCAST_TYPES="${SWARM_TASK_BROADCAST_TYPES:-style}"
SWARM_TASK_LISTEN_TYPES="${SWARM_TASK_LISTEN_TYPES:-}"
SWARM_TASKS_FILE="${SWARM_TASKS_FILE:-}"
SWARM_FEATURES_JSON="${SWARM_FEATURES_JSON:-{}}"
SWARM_TASK_FEATURES_JSON="${SWARM_TASK_FEATURES_JSON:-{}}"
SWARM_OUTPUT_DIR="${SWARM_OUTPUT_DIR:-}"
CLAUDE_FLAGS="${CLAUDE_FLAGS:-}"

if [[ -z "$SWARM_SESSION" || -z "$SWARM_AGENT_ID" || -z "$SWARM_TASK_NAME" || -z "$SWARM_PROMPT_FILE" || -z "$SWARM_TASK_DIR" ]]; then
    echo "Missing swarm environment variables" >&2
    exit 1
fi

feature_enabled() {
    local feature="$1"
    local default_value="${2:-false}"

    local task_value
    task_value=$(echo "$SWARM_TASK_FEATURES_JSON" | jq -r --arg key "$feature" '.[$key] // empty' 2>/dev/null)
    if [[ -n "$task_value" ]]; then
        echo "$task_value"
        return 0
    fi

    local global_value
    global_value=$(echo "$SWARM_FEATURES_JSON" | jq -r --arg key "$feature" '.[$key] // empty' 2>/dev/null)
    if [[ -n "$global_value" ]]; then
        echo "$global_value"
        return 0
    fi

    echo "$default_value"
}

feature_is_set() {
    local feature="$1"

    if echo "$SWARM_TASK_FEATURES_JSON" | jq -e --arg key "$feature" 'has($key)' >/dev/null 2>&1; then
        echo "true"
        return 0
    fi
    if echo "$SWARM_FEATURES_JSON" | jq -e --arg key "$feature" 'has($key)' >/dev/null 2>&1; then
        echo "true"
        return 0
    fi

    echo "false"
}

feature_value() {
    local feature="$1"
    local default_value="${2:-}"

    local task_value
    task_value=$(echo "$SWARM_TASK_FEATURES_JSON" | jq -r --arg key "$feature" '.[$key] // empty' 2>/dev/null)
    if [[ -n "$task_value" && "$task_value" != "null" ]]; then
        echo "$task_value"
        return 0
    fi

    local global_value
    global_value=$(echo "$SWARM_FEATURES_JSON" | jq -r --arg key "$feature" '.[$key] // empty' 2>/dev/null)
    if [[ -n "$global_value" && "$global_value" != "null" ]]; then
        echo "$global_value"
        return 0
    fi

    echo "$default_value"
}

feature_raw() {
    local feature="$1"

    local task_value
    task_value=$(echo "$SWARM_TASK_FEATURES_JSON" | jq -c --arg key "$feature" '.[$key] // empty' 2>/dev/null)
    if [[ -n "$task_value" && "$task_value" != "null" ]]; then
        echo "$task_value"
        return 0
    fi

    local global_value
    global_value=$(echo "$SWARM_FEATURES_JSON" | jq -c --arg key "$feature" '.[$key] // empty' 2>/dev/null)
    if [[ -n "$global_value" && "$global_value" != "null" ]]; then
        echo "$global_value"
        return 0
    fi

    echo ""
}

capability_value() {
    local capability="$1"
    local task_value=""
    local global_value=""

    if [[ -n "$TASK_CAPABILITIES_JSON" ]]; then
        if echo "$TASK_CAPABILITIES_JSON" | jq -e --arg key "$capability" 'has($key)' >/dev/null 2>&1; then
            task_value=$(echo "$TASK_CAPABILITIES_JSON" | jq -r --arg key "$capability" '.[$key]' 2>/dev/null)
            echo "$task_value"
            return 0
        fi
    fi

    if [[ -n "$GLOBAL_CAPABILITIES_JSON" ]]; then
        if echo "$GLOBAL_CAPABILITIES_JSON" | jq -e --arg key "$capability" 'has($key)' >/dev/null 2>&1; then
            global_value=$(echo "$GLOBAL_CAPABILITIES_JSON" | jq -r --arg key "$capability" '.[$key]' 2>/dev/null)
            echo "$global_value"
            return 0
        fi
    fi

    echo ""
}

capability_allowed() {
    local capability="$1"
    local value
    value=$(capability_value "$capability")
    if [[ -z "$value" ]]; then
        echo "false"
        return 0
    fi
    echo "$value"
}

SWARM_FEATURE_DEPS=$(feature_enabled "deps_scheduler" "false")
SWARM_FEATURE_DATA_STORE=$(feature_enabled "data_store" "false")
SWARM_FEATURE_DYNAMIC_SPAWN=$(feature_enabled "dynamic_spawn" "false")
SWARM_FEATURE_BROWSER_MCP=$(feature_enabled "browser_mcp" "false")
SWARM_FEATURE_ORCHESTRATOR=$(feature_enabled "orchestrator" "false")
SWARM_FEATURE_GIT_SYNC=$(feature_enabled "git_sync" "false")

TASK_TYPE=""
DEPENDS_ON=""
DATA_OUTPUT_FILE=""
SPAWN_FILE=""
ITERATE_FILE=""
MEMORY_FILE=""
TASK_CAPABILITIES_JSON=""
GLOBAL_CAPABILITIES_JSON=""
TASK_TOOLS_ALLOWLIST_JSON=""
GLOBAL_TOOLS_ALLOWLIST_JSON=""
TASK_CAPTURE_ENV_JSON=""
GLOBAL_CAPTURE_ENV_JSON=""
TASK_REASON=""
TASK_PRIORITY=""
TASK_BUDGET_JSON=""
if [[ -n "$SWARM_TASKS_FILE" && -f "$SWARM_TASKS_FILE" ]]; then
    TASKS_TYPE=$(jq -r 'type' "$SWARM_TASKS_FILE" 2>/dev/null)
    if [[ "$TASKS_TYPE" == "object" ]]; then
        TASK_TYPE=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .type // \"\"" "$SWARM_TASKS_FILE")
        DEPENDS_ON=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .depends_on // [] | join(\",\")" "$SWARM_TASKS_FILE")
        DATA_OUTPUT_FILE=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .features.data_output_file // empty" "$SWARM_TASKS_FILE")
        SPAWN_FILE=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .features.spawn_file // empty" "$SWARM_TASKS_FILE")
        ITERATE_FILE=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .features.iterate_file // empty" "$SWARM_TASKS_FILE")
        MEMORY_FILE=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .features.memory_file // empty" "$SWARM_TASKS_FILE")
        TASK_CAPABILITIES_JSON=$(jq -c ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .capabilities // empty" "$SWARM_TASKS_FILE")
        GLOBAL_CAPABILITIES_JSON=$(jq -c ".capabilities // empty" "$SWARM_TASKS_FILE")
        TASK_TOOLS_ALLOWLIST_JSON=$(jq -c ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .tools.allowlist // empty" "$SWARM_TASKS_FILE")
        GLOBAL_TOOLS_ALLOWLIST_JSON=$(jq -c ".tools.allowlist // empty" "$SWARM_TASKS_FILE")
        TASK_CAPTURE_ENV_JSON=$(jq -c ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .reproducibility.capture_env // empty" "$SWARM_TASKS_FILE")
        GLOBAL_CAPTURE_ENV_JSON=$(jq -c ".reproducibility.capture_env // empty" "$SWARM_TASKS_FILE")
        TASK_REASON=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .reason // empty" "$SWARM_TASKS_FILE")
        TASK_PRIORITY=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .priority // empty" "$SWARM_TASKS_FILE")
        TASK_BUDGET_JSON=$(jq -c ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .budget // empty" "$SWARM_TASKS_FILE")
        if [[ -z "$TASK_REASON" || "$TASK_REASON" == "null" ]]; then
            TASK_REASON=$(jq -r '.reason // empty' "$SWARM_TASKS_FILE")
        fi
        if [[ -z "$TASK_PRIORITY" || "$TASK_PRIORITY" == "null" ]]; then
            TASK_PRIORITY=$(jq -r '.priority // empty' "$SWARM_TASKS_FILE")
        fi
        if [[ -z "$TASK_BUDGET_JSON" || "$TASK_BUDGET_JSON" == "null" ]]; then
            TASK_BUDGET_JSON=$(jq -c '.budget // empty' "$SWARM_TASKS_FILE")
        fi
    fi
fi

if [[ -z "$TASK_BUDGET_JSON" || "$TASK_BUDGET_JSON" == "null" ]]; then
    TASK_BUDGET_JSON="{}"
else
    if ! echo "$TASK_BUDGET_JSON" | jq -e 'type=="object"' >/dev/null 2>&1; then
        FIXED_BUDGET_JSON="$(echo "$TASK_BUDGET_JSON" | sed 's/}*$//')"
        FIXED_BUDGET_JSON="${FIXED_BUDGET_JSON}}"
        if echo "$FIXED_BUDGET_JSON" | jq -e 'type=="object"' >/dev/null 2>&1; then
            TASK_BUDGET_JSON="$FIXED_BUDGET_JSON"
        else
            TASK_BUDGET_JSON="{}"
        fi
    else
        TASK_BUDGET_JSON=$(echo "$TASK_BUDGET_JSON" | jq -c '.' 2>/dev/null || echo "{}")
    fi
fi

OUTPUT_DIR="$SWARM_TASK_DIR"
if [[ -n "$SWARM_OUTPUT_DIR" ]]; then
    OUTPUT_DIR="$SWARM_OUTPUT_DIR"
    mkdir -p "$OUTPUT_DIR"
fi

if [[ -z "$DATA_OUTPUT_FILE" ]]; then
    DATA_OUTPUT_FILE="$OUTPUT_DIR/.swarm-data.json"
fi
if [[ -z "$SPAWN_FILE" ]]; then
    SPAWN_FILE="$OUTPUT_DIR/.swarm-spawn.json"
fi
if [[ -z "$ITERATE_FILE" ]]; then
    ITERATE_FILE="$OUTPUT_DIR/.swarm-iterate.json"
fi
if [[ -z "$MEMORY_FILE" ]]; then
    MEMORY_FILE="$OUTPUT_DIR/.swarm-memory.json"
fi

if [[ -z "$TASK_CAPABILITIES_JSON" || "$TASK_CAPABILITIES_JSON" == "null" ]]; then
    TASK_CAPABILITIES_JSON="{}"
fi
if [[ -z "$GLOBAL_CAPABILITIES_JSON" || "$GLOBAL_CAPABILITIES_JSON" == "null" ]]; then
    GLOBAL_CAPABILITIES_JSON="{}"
fi
RESOLVED_CAPABILITIES_JSON=$(jq -c -n --argjson global "$GLOBAL_CAPABILITIES_JSON" --argjson task "$TASK_CAPABILITIES_JSON" '$global + $task' 2>/dev/null || echo "{}")

RESOLVED_TOOLS_ALLOWLIST_JSON="$TASK_TOOLS_ALLOWLIST_JSON"
if [[ -z "$RESOLVED_TOOLS_ALLOWLIST_JSON" || "$RESOLVED_TOOLS_ALLOWLIST_JSON" == "null" ]]; then
    RESOLVED_TOOLS_ALLOWLIST_JSON="$GLOBAL_TOOLS_ALLOWLIST_JSON"
fi
if [[ -z "$RESOLVED_TOOLS_ALLOWLIST_JSON" || "$RESOLVED_TOOLS_ALLOWLIST_JSON" == "null" ]]; then
    RESOLVED_TOOLS_ALLOWLIST_JSON="[]"
fi

RESOLVED_CAPTURE_ENV_JSON="$TASK_CAPTURE_ENV_JSON"
if [[ -z "$RESOLVED_CAPTURE_ENV_JSON" || "$RESOLVED_CAPTURE_ENV_JSON" == "null" ]]; then
    RESOLVED_CAPTURE_ENV_JSON="$GLOBAL_CAPTURE_ENV_JSON"
fi
if [[ -z "$RESOLVED_CAPTURE_ENV_JSON" || "$RESOLVED_CAPTURE_ENV_JSON" == "null" ]]; then
    RESOLVED_CAPTURE_ENV_JSON="[]"
fi

CAP_ALLOW_BROWSER=$(capability_allowed "browser")
CAP_ALLOW_MCP=$(capability_allowed "mcp")
CAP_ALLOW_GIT=$(capability_allowed "git")

BROWSER_MCP_EXPLICIT=$(feature_is_set "browser_mcp")
if [[ "$SWARM_FEATURE_BROWSER_MCP" != "true" && "$BROWSER_MCP_EXPLICIT" != "true" ]]; then
    if [[ "$SWARM_TASK_NAME" =~ [Rr]esearch && "$CAP_ALLOW_BROWSER" == "true" && "$CAP_ALLOW_MCP" == "true" ]]; then
        SWARM_FEATURE_BROWSER_MCP="true"
    fi
fi

if [[ "$SWARM_FEATURE_BROWSER_MCP" == "true" ]]; then
    if [[ "$CAP_ALLOW_BROWSER" != "true" || "$CAP_ALLOW_MCP" != "true" ]]; then
        SWARM_FEATURE_BROWSER_MCP="false"
    fi
fi

if [[ "$SWARM_FEATURE_GIT_SYNC" == "true" && "$CAP_ALLOW_GIT" != "true" ]]; then
    SWARM_FEATURE_GIT_SYNC="false"
fi

if [[ "$SWARM_FEATURE_DEPS" == "true" && -n "$DEPENDS_ON" ]]; then
    IFS=',' read -ra deps <<< "$DEPENDS_ON"
    for dep in "${deps[@]}"; do
        dep="$(echo "$dep" | xargs)"
        if [[ -z "$dep" ]]; then
            continue
        fi
        while true; do
            dep_status=$(swarm_redis HGET "swarm:${SWARM_SESSION}:tasks" "$dep" | jq -r '.status // ""' 2>/dev/null)
            if [[ "$dep_status" == "complete" ]]; then
                break
            fi
            if [[ "$dep_status" == "failed" ]]; then
                echo "Dependency $dep failed; continuing anyway" >&2
                break
            fi
            report_heartbeat "$SWARM_SESSION" "$SWARM_AGENT_ID" "$SWARM_TASK_NAME" "waiting"
            sleep 5
        done
    done
fi

if ! claim_task "$SWARM_SESSION" "$SWARM_TASK_NAME" "$SWARM_AGENT_ID"; then
    echo "Task $SWARM_TASK_NAME already claimed, exiting"
    exit 0
fi

ENHANCED_PROMPT_FILE="${SWARM_PROMPT_FILE}.enhanced"
ORIGINAL_PROMPT=$(cat "$SWARM_PROMPT_FILE")
ENHANCED_PROMPT="$ORIGINAL_PROMPT"

if [[ -n "$SWARM_TASKS_FILE" && -f "$SWARM_TASKS_FILE" && -f "$META_AUTOMATION_HOME/lib/context-injector.sh" ]]; then
    ENHANCED_PROMPT=$(build_prompt "$SWARM_TASK_NAME" "$ORIGINAL_PROMPT" "$TASK_TYPE" "$DEPENDS_ON")
fi

if [[ -n "$SWARM_OUTPUT_DIR" ]]; then
    ENHANCED_PROMPT+="\n\n---\n## Output Directory\nWrite all outputs to: $SWARM_OUTPUT_DIR\n"
fi

if [[ -n "$RESOLVED_TOOLS_ALLOWLIST_JSON" && "$RESOLVED_TOOLS_ALLOWLIST_JSON" != "[]" && "$RESOLVED_TOOLS_ALLOWLIST_JSON" != "null" ]]; then
    ALLOWED_TOOLS=$(echo "$RESOLVED_TOOLS_ALLOWLIST_JSON" | jq -r '.[]' 2>/dev/null | paste -sd ", " -)
    if [[ -n "$ALLOWED_TOOLS" ]]; then
        ENHANCED_PROMPT+="\n\n---\n## Tool Allowlist\nOnly use these tools: $ALLOWED_TOOLS\n"
    fi
fi

# Autonomy Rules Injection
AUTONOMY_MODE="${SWARM_AUTONOMY_MODE:-permissive}"
if [[ "$AUTONOMY_MODE" != "strict" ]]; then
    ENHANCED_PROMPT+="

---
## Autonomy Rules

1. **Missing tools**: If a command fails because a tool isn't installed,
   install it via \`brew install X\` or \`npm install -g X\` and retry.

2. **Creative problem-solving**: If your primary approach is blocked,
   find an alternative. Examples:
   - No ffmpeg? Use browser screenshots instead
   - No API access? Scrape the web version
   - No direct file? Download via curl/wget

3. **Capability expansion**: You can install what you need.
   Your goal is task completion, not staying within arbitrary limits.

4. **Never give up**: Exhaust all options before reporting failure.
   Try at least 3 different approaches before declaring a task impossible.

## AI/ML Tools Available (MCP)

You have powerful AI tools via MCP - USE THEM:

| Task | Tool |
|------|------|
| Analyze image/frame | mcp__gemini__gemini_vision |
| Detect objects | mcp__huggingface__object_detection |
| Transcribe audio | mcp__openai__transcribe_audio (Whisper) |
| Generate video | mcp__veo__veo_generate_video |
| Generate image | mcp__gemini__gemini_generate_image |
| Run any model | mcp__huggingface__run_inference |

For video work: \`brew install ffmpeg yt-dlp\` then extract frames/audio.
"
fi

if [[ -n "$TASK_REASON" || -n "$TASK_PRIORITY" || -n "$TASK_BUDGET_JSON" ]]; then
    ENHANCED_PROMPT+="\n\n---\n## Spawn Context\n"
    if [[ -n "$TASK_REASON" && "$TASK_REASON" != "null" ]]; then
        ENHANCED_PROMPT+="Reason: $TASK_REASON\n"
    fi
    if [[ -n "$TASK_PRIORITY" && "$TASK_PRIORITY" != "null" ]]; then
        ENHANCED_PROMPT+="Priority: $TASK_PRIORITY\n"
    fi
    if [[ -n "$TASK_BUDGET_JSON" && "$TASK_BUDGET_JSON" != "null" ]]; then
        ENHANCED_PROMPT+="Budget: $TASK_BUDGET_JSON\n"
    fi
fi

if [[ "$SWARM_FEATURE_DATA_STORE" == "true" ]]; then
    DEP_DATA=$(get_dependencies_data "$SWARM_SESSION" "$DEPENDS_ON" | jq -s '.' 2>/dev/null)
    if [[ -n "$DEP_DATA" && "$DEP_DATA" != "null" ]]; then
        ENHANCED_PROMPT+="\n\n---\n## Structured Data From Dependencies\n$DEP_DATA\n"
    fi
fi

if [[ -f "$MEMORY_FILE" ]]; then
    MEMORY_PAYLOAD=$(cat "$MEMORY_FILE")
    if [[ -n "$MEMORY_PAYLOAD" ]]; then
        ENHANCED_PROMPT+="\n\n---\n## Swarm Memory\n$MEMORY_PAYLOAD\n"
    fi
fi

MCP_CONFIG_FILE=""
MCP_STRICT=$(feature_enabled "browser_mcp_strict" "false")
BROWSER_MCP_CONFIG="${BROWSER_MCP_CONFIG:-$(feature_value "browser_mcp_config" "")}"
BROWSER_MCP_COMMAND="${BROWSER_MCP_COMMAND:-$(feature_value "browser_mcp_command" "")}"
BROWSER_MCP_ARGS_RAW=$(feature_raw "browser_mcp_args")
BROWSER_MCP_ENV_RAW="${BROWSER_MCP_ENV_JSON:-$(feature_raw "browser_mcp_env")}"

if [[ "$SWARM_FEATURE_BROWSER_MCP" == "true" ]]; then
    ENHANCED_PROMPT+="\n\n---\n## Browser Research\nUse the browser-use MCP tools for any web research and include sources/URLs in your output.\n"
    export BROWSER_MCP_ENABLED=1
    if [[ -n "$BROWSER_MCP_CONFIG" && -f "$BROWSER_MCP_CONFIG" ]]; then
        MCP_CONFIG_FILE="$BROWSER_MCP_CONFIG"
    else
        if [[ -z "$BROWSER_MCP_COMMAND" ]]; then
            BROWSER_MCP_COMMAND="uvx"
        fi
        if [[ -z "$BROWSER_MCP_ARGS_RAW" ]]; then
            BROWSER_MCP_ARGS_RAW='["browser-use[cli]","--mcp"]'
        fi
        if echo "$BROWSER_MCP_ARGS_RAW" | jq -e 'type=="array"' >/dev/null 2>&1; then
            BROWSER_MCP_ARGS_JSON=$(echo "$BROWSER_MCP_ARGS_RAW" | jq -c '.')
        else
            BROWSER_MCP_ARGS_JSON=$(echo "$BROWSER_MCP_ARGS_RAW" | jq -r '.' | jq -R -s 'split(" ") | map(select(length > 0))')
        fi
        if [[ -n "$BROWSER_MCP_ENV_RAW" ]]; then
            if echo "$BROWSER_MCP_ENV_RAW" | jq -e 'type=="object"' >/dev/null 2>&1; then
                BROWSER_MCP_ENV_JSON=$(echo "$BROWSER_MCP_ENV_RAW" | jq -c '.')
            else
                BROWSER_MCP_ENV_JSON=""
            fi
        else
            BROWSER_MCP_ENV_JSON=""
        fi
        MCP_CONFIG_FILE="$(mktemp "${TMPDIR:-/tmp}/swarm-mcp-XXXXXX")"
        if [[ -n "$BROWSER_MCP_ENV_JSON" ]]; then
            jq -n \
                --arg command "$BROWSER_MCP_COMMAND" \
                --argjson args "$BROWSER_MCP_ARGS_JSON" \
                --argjson env "$BROWSER_MCP_ENV_JSON" \
                '{mcpServers: {"browser-use": {command: $command, args: $args, env: $env}}}' \
                > "$MCP_CONFIG_FILE"
        else
            jq -n \
                --arg command "$BROWSER_MCP_COMMAND" \
                --argjson args "$BROWSER_MCP_ARGS_JSON" \
                '{mcpServers: {"browser-use": {command: $command, args: $args}}}' \
                > "$MCP_CONFIG_FILE"
        fi
    fi
fi

GIT_SYNC_ADD=$(feature_enabled "git_add" "true")
GIT_SYNC_COMMIT=$(feature_enabled "git_commit" "true")
GIT_SYNC_PULL=$(feature_enabled "git_pull" "true")
GIT_SYNC_PUSH=$(feature_enabled "git_push" "true")
GIT_SYNC_PULL_REBASE=$(feature_enabled "git_pull_rebase" "true")
GIT_SYNC_REMOTE=$(feature_value "git_remote" "origin")
GIT_SYNC_BRANCH=$(feature_value "git_branch" "")
GIT_SYNC_MESSAGE=$(feature_value "git_commit_message" "swarm: ${SWARM_TASK_NAME}")

if [[ "$SWARM_PATTERN_SHARING" == "true" ]]; then
    PATTERNS=$(format_patterns_for_prompt "$SWARM_SESSION" "$SWARM_TASK_LISTEN_TYPES" || true)
else
    PATTERNS=""
fi

if [[ -n "$PATTERNS" ]]; then
    ENHANCED_PROMPT+="\n\n---\n## Patterns Discovered by Other Agents\nFollow these patterns for consistency:\n$PATTERNS\n"
fi

# Semantic memory pattern injection (complements Redis-based pattern sharing)
if [[ "${SWARM_FEATURE_SEMANTIC_MEMORY:-0}" == "1" ]] && type get_relevant_patterns &>/dev/null; then
    SEMANTIC_PATTERNS=$(get_relevant_patterns "$ORIGINAL_PROMPT" "$TASK_TYPE" 2>/dev/null || true)
    if [[ -n "$SEMANTIC_PATTERNS" && "$SEMANTIC_PATTERNS" != "No relevant patterns found" && "$SEMANTIC_PATTERNS" != "Semantic memory disabled" ]]; then
        ENHANCED_PROMPT+="

---
## Relevant Patterns (Semantic Match)

$SEMANTIC_PATTERNS
"
    fi
fi

# Self-improvement context retrieval
WRAPPER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ "${SWARM_FEATURE_SELF_IMPROVEMENT:-1}" == "1" && "${SWARM_FEATURE_MEMORY_RETRIEVAL:-1}" == "1" ]]; then
    if [[ -f "$WRAPPER_DIR/../lib/memory-retriever.sh" ]]; then
        source "$WRAPPER_DIR/../lib/memory-retriever.sh"
        RETRIEVED_CONTEXT=$(retrieve_context "$ORIGINAL_PROMPT" "$TASK_TYPE" 5 2>/dev/null || true)
        if [[ -n "$RETRIEVED_CONTEXT" && "$RETRIEVED_CONTEXT" != "" ]]; then
            ENHANCED_PROMPT+="

---
## Learned Context (from previous tasks)

$RETRIEVED_CONTEXT

Use these learnings to inform your approach.
"
        fi
    fi
fi

echo "$ENHANCED_PROMPT" > "$ENHANCED_PROMPT_FILE"

OUTPUT_FILE="$(dirname "$SWARM_PROMPT_FILE")/output-${SWARM_AGENT_ID//[^a-zA-Z0-9_-]/_}.log"

# Heartbeat with proper cleanup support
(
    trap 'exit 0' TERM INT
    while true; do
        report_heartbeat "$SWARM_SESSION" "$SWARM_AGENT_ID" "$SWARM_TASK_NAME" "running"
        # Use backgrounded sleep so trap can interrupt
        sleep "$SWARM_HEARTBEAT_INTERVAL" &
        wait $! 2>/dev/null || exit 0
    done
) &
HEARTBEAT_PID=$!

cd "$SWARM_TASK_DIR"

EXIT_CODE=0
CLAUDE_CMD=(claude)
if [[ -n "$CLAUDE_FLAGS" ]]; then
    # shellcheck disable=SC2206
    CLAUDE_CMD+=($CLAUDE_FLAGS)
fi
if [[ -n "$MCP_CONFIG_FILE" ]]; then
    CLAUDE_CMD+=(--mcp-config "$MCP_CONFIG_FILE")
    if [[ "$MCP_STRICT" == "true" ]]; then
        CLAUDE_CMD+=(--strict-mcp-config)
    fi
fi
HARNESS_BIN="${HARNESS_BIN:-$META_AUTOMATION_HOME/bin/swarm-harness}"
if [[ ! -x "$HARNESS_BIN" ]]; then
    echo "swarm-harness not found at $HARNESS_BIN" >&2
    EXIT_CODE=1
else
    HARNESS_ENV=()
    if [[ "${SWARM_ALLOW_API_KEY:-false}" != "true" ]]; then
        HARNESS_ENV=(env -u ANTHROPIC_API_KEY)
    fi
    HARNESS_LOG="$OUTPUT_DIR/.swarm-harness.log"
    {
        echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] harness_start"
        echo "command: $HARNESS_BIN run --session $SWARM_SESSION --task $SWARM_TASK_NAME --dir $SWARM_TASK_DIR --prompt $ENHANCED_PROMPT_FILE --original-prompt $SWARM_PROMPT_FILE --capabilities $RESOLVED_CAPABILITIES_JSON --tools-allowlist $RESOLVED_TOOLS_ALLOWLIST_JSON --budget ${TASK_BUDGET_JSON:-{}} --capture-env $RESOLVED_CAPTURE_ENV_JSON --mcp-config $MCP_CONFIG_FILE --mcp-strict $MCP_STRICT --output-log $OUTPUT_FILE -- ${CLAUDE_CMD[*]}"
    } >> "$HARNESS_LOG"
    set +e
    "${HARNESS_ENV[@]}" "$HARNESS_BIN" run \
        --session "$SWARM_SESSION" \
        --task "$SWARM_TASK_NAME" \
        --dir "$SWARM_TASK_DIR" \
        --prompt "$ENHANCED_PROMPT_FILE" \
        --original-prompt "$SWARM_PROMPT_FILE" \
        --capabilities "$RESOLVED_CAPABILITIES_JSON" \
        --tools-allowlist "$RESOLVED_TOOLS_ALLOWLIST_JSON" \
        --budget "${TASK_BUDGET_JSON:-{}}" \
        --capture-env "$RESOLVED_CAPTURE_ENV_JSON" \
        --mcp-config "$MCP_CONFIG_FILE" \
        --mcp-strict "$MCP_STRICT" \
        --output-log "$OUTPUT_FILE" \
        -- "${CLAUDE_CMD[@]}" >> "$HARNESS_LOG" 2>&1
    EXIT_CODE=$?
    set -e
    echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] harness_exit code=$EXIT_CODE" >> "$HARNESS_LOG"
fi

# Stop heartbeat cleanly
kill "$HEARTBEAT_PID" 2>/dev/null || true
wait "$HEARTBEAT_PID" 2>/dev/null || true

# Classify errors from output
ERROR_CLASS="TASK_ERROR"
if [[ -f "$OUTPUT_FILE" ]] && type classify_error &>/dev/null; then
    OUTPUT_CONTENT=$(cat "$OUTPUT_FILE" 2>/dev/null || true)
    ERROR_CLASS=$(classify_error "$OUTPUT_CONTENT")

    if is_auth_error "$ERROR_CLASS"; then
        RECOVERY_HINT=$(get_recovery_hint "$ERROR_CLASS")
        echo "AUTH_FAILURE: $ERROR_CLASS - $RECOVERY_HINT" >&2

        # Report auth failure to Redis for supervisor
        swarm_redis RPUSH "swarm:${SWARM_SESSION}:auth_failures" \
            "$(jq -n --arg agent "$SWARM_AGENT_ID" --arg task "$SWARM_TASK_NAME" \
                     --arg error "$ERROR_CLASS" --arg hint "$RECOVERY_HINT" \
                     '{agent: $agent, task: $task, error: $error, hint: $hint, ts: now}')" \
            >/dev/null 2>&1 || true

        # Use special exit code for auth failures (78 = EX_CONFIG)
        EXIT_CODE=78
    fi
fi

if [[ $EXIT_CODE -eq 0 ]]; then
    complete_task "$SWARM_SESSION" "$SWARM_TASK_NAME" "$SWARM_AGENT_ID"
    if [[ "$SWARM_FEATURE_DATA_STORE" == "true" && -f "$DATA_OUTPUT_FILE" ]]; then
        DATA_PAYLOAD=$(cat "$DATA_OUTPUT_FILE")
        if [[ -n "$DATA_PAYLOAD" ]]; then
            set_task_data "$SWARM_SESSION" "$SWARM_TASK_NAME" "$DATA_PAYLOAD"
        fi
    fi
    if [[ "$SWARM_FEATURE_DYNAMIC_SPAWN" == "true" && -f "$SPAWN_FILE" ]]; then
        SPAWN_PAYLOAD=$(cat "$SPAWN_FILE")
        if [[ -n "$SPAWN_PAYLOAD" ]]; then
            swarm_redis RPUSH "swarm:${SWARM_SESSION}:spawn" "$SPAWN_PAYLOAD" >/dev/null
        fi
    fi
    if [[ -f "$MEMORY_FILE" ]]; then
        MEMORY_PAYLOAD=$(cat "$MEMORY_FILE")
        if [[ -n "$MEMORY_PAYLOAD" ]]; then
            set_swarm_memory "$SWARM_SESSION" "$MEMORY_PAYLOAD"
        fi
    fi
    if [[ "$SWARM_FEATURE_ORCHESTRATOR" == "true" && -f "$ITERATE_FILE" ]]; then
        ITERATE_PAYLOAD=$(cat "$ITERATE_FILE")
        if [[ -n "$ITERATE_PAYLOAD" ]]; then
            QUALITY_PAYLOAD=$(echo "$ITERATE_PAYLOAD" | jq -c '{quality: .quality, remaining_issues: .remaining_issues, reason: .reason} | with_entries(select(.value != null))' 2>/dev/null)
            if [[ -n "$QUALITY_PAYLOAD" && "$QUALITY_PAYLOAD" != "{}" ]]; then
                set_swarm_quality "$SWARM_SESSION" "$QUALITY_PAYLOAD"
            fi
            ITERATE_STOP=$(echo "$ITERATE_PAYLOAD" | jq -r '.stop // false' 2>/dev/null)
            if [[ "$ITERATE_STOP" != "true" ]]; then
                ITERATE_SPAWN=$(echo "$ITERATE_PAYLOAD" | jq -c '.spawn // empty' 2>/dev/null)
                if [[ -n "$ITERATE_SPAWN" ]]; then
                    swarm_redis RPUSH "swarm:${SWARM_SESSION}:spawn" "$ITERATE_SPAWN" >/dev/null
                fi
            fi
        fi
    fi
    if [[ "$SWARM_FEATURE_GIT_SYNC" == "true" ]]; then
        if git -C "$SWARM_TASK_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            if [[ "$GIT_SYNC_ADD" == "true" ]]; then
                git -C "$SWARM_TASK_DIR" add -A >/dev/null 2>&1 || true
            fi
            if git -C "$SWARM_TASK_DIR" diff --cached --quiet >/dev/null 2>&1; then
                GIT_HAS_CHANGES="false"
            else
                GIT_HAS_CHANGES="true"
            fi
            if [[ "$GIT_SYNC_COMMIT" == "true" && "$GIT_HAS_CHANGES" == "true" ]]; then
                git -C "$SWARM_TASK_DIR" commit -m "$GIT_SYNC_MESSAGE" >/dev/null 2>&1 || true
            fi
            if [[ "$GIT_SYNC_PULL" == "true" ]]; then
                if [[ -n "$GIT_SYNC_BRANCH" ]]; then
                    if [[ "$GIT_SYNC_PULL_REBASE" == "true" ]]; then
                        git -C "$SWARM_TASK_DIR" pull --rebase "$GIT_SYNC_REMOTE" "$GIT_SYNC_BRANCH" >/dev/null 2>&1 || true
                    else
                        git -C "$SWARM_TASK_DIR" pull "$GIT_SYNC_REMOTE" "$GIT_SYNC_BRANCH" >/dev/null 2>&1 || true
                    fi
                else
                    if [[ "$GIT_SYNC_PULL_REBASE" == "true" ]]; then
                        git -C "$SWARM_TASK_DIR" pull --rebase >/dev/null 2>&1 || true
                    else
                        git -C "$SWARM_TASK_DIR" pull >/dev/null 2>&1 || true
                    fi
                fi
            fi
            if [[ "$GIT_SYNC_PUSH" == "true" ]]; then
                if [[ -n "$GIT_SYNC_BRANCH" ]]; then
                    git -C "$SWARM_TASK_DIR" push "$GIT_SYNC_REMOTE" "$GIT_SYNC_BRANCH" >/dev/null 2>&1 || true
                else
                    git -C "$SWARM_TASK_DIR" push >/dev/null 2>&1 || true
                fi
            fi
        fi
    fi
    if [[ "$SWARM_PATTERN_SHARING" == "true" ]]; then
        DEFAULT_PATTERN_TYPE="${SWARM_TASK_BROADCAST_TYPES%%,*}"
        if [[ -z "$DEFAULT_PATTERN_TYPE" ]]; then
            DEFAULT_PATTERN_TYPE="style"
        fi
        extract_patterns_from_output "$OUTPUT_FILE" "$SWARM_AGENT_ID" "$DEFAULT_PATTERN_TYPE" "$SWARM_TASK_DIR" | while read -r pattern_json; do
            pattern_type=$(echo "$pattern_json" | jq -r '.type')
            pattern_text=$(echo "$pattern_json" | jq -r '.pattern')
            pattern_file=$(echo "$pattern_json" | jq -r '.file')
            broadcast_pattern "$SWARM_SESSION" "$SWARM_AGENT_ID" "$pattern_type" "$pattern_text" "$pattern_file"

            # Store patterns in semantic memory for similarity search
            if [[ "${SWARM_FEATURE_SEMANTIC_MEMORY:-0}" == "1" ]] && type store_pattern_embedding &>/dev/null; then
                if [[ -n "$pattern_text" ]]; then
                    store_pattern_embedding "$pattern_type" "$pattern_text" "${SWARM_TASK_NAME:-unknown}" "${SWARM_SESSION:-unknown}" 2>/dev/null || true
                fi
            fi
        done
    fi
else
    fail_task "$SWARM_SESSION" "$SWARM_TASK_NAME" "$SWARM_AGENT_ID" "$EXIT_CODE"
fi

exit $EXIT_CODE
