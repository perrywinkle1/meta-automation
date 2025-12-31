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

SWARM_FEATURE_DEPS=$(feature_enabled "deps_scheduler" "false")
SWARM_FEATURE_DATA_STORE=$(feature_enabled "data_store" "false")
SWARM_FEATURE_DYNAMIC_SPAWN=$(feature_enabled "dynamic_spawn" "false")
SWARM_FEATURE_BROWSER_MCP=$(feature_enabled "browser_mcp" "false")
SWARM_FEATURE_ORCHESTRATOR=$(feature_enabled "orchestrator" "false")
SWARM_FEATURE_GIT_SYNC=$(feature_enabled "git_sync" "false")

if [[ "$SWARM_FEATURE_BROWSER_MCP" != "true" ]]; then
    BROWSER_MCP_EXPLICIT=$(feature_is_set "browser_mcp")
    if [[ "$BROWSER_MCP_EXPLICIT" != "true" && "$SWARM_TASK_NAME" =~ [Rr]esearch ]]; then
        SWARM_FEATURE_BROWSER_MCP="true"
    fi
fi

TASK_TYPE=""
DEPENDS_ON=""
DATA_OUTPUT_FILE=""
SPAWN_FILE=""
ITERATE_FILE=""
if [[ -n "$SWARM_TASKS_FILE" && -f "$SWARM_TASKS_FILE" ]]; then
    TASKS_TYPE=$(jq -r 'type' "$SWARM_TASKS_FILE" 2>/dev/null)
    if [[ "$TASKS_TYPE" == "object" ]]; then
        TASK_TYPE=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .type // \"\"" "$SWARM_TASKS_FILE")
        DEPENDS_ON=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .depends_on // [] | join(\",\")" "$SWARM_TASKS_FILE")
        DATA_OUTPUT_FILE=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .features.data_output_file // empty" "$SWARM_TASKS_FILE")
        SPAWN_FILE=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .features.spawn_file // empty" "$SWARM_TASKS_FILE")
        ITERATE_FILE=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .features.iterate_file // empty" "$SWARM_TASKS_FILE")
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

if [[ "$SWARM_FEATURE_DATA_STORE" == "true" ]]; then
    DEP_DATA=$(get_dependencies_data "$SWARM_SESSION" "$DEPENDS_ON" | jq -s '.' 2>/dev/null)
    if [[ -n "$DEP_DATA" && "$DEP_DATA" != "null" ]]; then
        ENHANCED_PROMPT+="\n\n---\n## Structured Data From Dependencies\n$DEP_DATA\n"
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
        MCP_CONFIG_FILE="$(mktemp "$OUTPUT_DIR/.swarm-mcp-XXXXXX.json")"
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

echo "$ENHANCED_PROMPT" > "$ENHANCED_PROMPT_FILE"

OUTPUT_FILE="$(dirname "$SWARM_PROMPT_FILE")/output-${SWARM_AGENT_ID//[^a-zA-Z0-9_-]/_}.log"

(
    while true; do
        report_heartbeat "$SWARM_SESSION" "$SWARM_AGENT_ID" "$SWARM_TASK_NAME" "running"
        sleep "$SWARM_HEARTBEAT_INTERVAL"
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

if [[ "$CLAUDE_FLAGS" == *"--dangerously-skip-permissions"* ]]; then
    CLAUDE_CMD_PRINT=("${CLAUDE_CMD[@]}" --print)
    "${CLAUDE_CMD_PRINT[@]}" < "$ENHANCED_PROMPT_FILE" | tee "$OUTPUT_FILE"
    EXIT_CODE=${PIPESTATUS[0]}
else
    if command -v script &> /dev/null; then
        CLAUDE_CMD_STR=$(printf '%q ' "${CLAUDE_CMD[@]}")
        script -q /dev/null bash -c "$CLAUDE_CMD_STR < \"$ENHANCED_PROMPT_FILE\"" | tee "$OUTPUT_FILE"
        EXIT_CODE=${PIPESTATUS[0]}
    else
        "${CLAUDE_CMD[@]}" "$(cat "$ENHANCED_PROMPT_FILE")" | tee "$OUTPUT_FILE"
        EXIT_CODE=${PIPESTATUS[0]}
    fi
fi

kill "$HEARTBEAT_PID" 2>/dev/null || true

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
    if [[ "$SWARM_FEATURE_ORCHESTRATOR" == "true" && -f "$ITERATE_FILE" ]]; then
        ITERATE_PAYLOAD=$(cat "$ITERATE_FILE")
        if [[ -n "$ITERATE_PAYLOAD" ]]; then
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
        done
    fi
else
    fail_task "$SWARM_SESSION" "$SWARM_TASK_NAME" "$SWARM_AGENT_ID" "$EXIT_CODE"
fi

exit $EXIT_CODE
