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
CLAUDE_FLAGS="${CLAUDE_FLAGS:-}"

if [[ -z "$SWARM_SESSION" || -z "$SWARM_AGENT_ID" || -z "$SWARM_TASK_NAME" || -z "$SWARM_PROMPT_FILE" || -z "$SWARM_TASK_DIR" ]]; then
    echo "Missing swarm environment variables" >&2
    exit 1
fi

if ! claim_task "$SWARM_SESSION" "$SWARM_TASK_NAME" "$SWARM_AGENT_ID"; then
    echo "Task $SWARM_TASK_NAME already claimed, exiting"
    exit 0
fi

ENHANCED_PROMPT_FILE="${SWARM_PROMPT_FILE}.enhanced"
ORIGINAL_PROMPT=$(cat "$SWARM_PROMPT_FILE")
ENHANCED_PROMPT="$ORIGINAL_PROMPT"

if [[ -n "$SWARM_TASKS_FILE" && -f "$SWARM_TASKS_FILE" && -f "$META_AUTOMATION_HOME/lib/context-injector.sh" ]]; then
    TASKS_TYPE=$(jq -r 'type' "$SWARM_TASKS_FILE")
    TASK_TYPE=""
    DEPENDS_ON=""
    if [[ "$TASKS_TYPE" == "object" ]]; then
        TASK_TYPE=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .type // \"\"" "$SWARM_TASKS_FILE")
        DEPENDS_ON=$(jq -r ".tasks[] | select(.name == \"$SWARM_TASK_NAME\") | .depends_on // [] | join(\",\")" "$SWARM_TASKS_FILE")
    fi
    ENHANCED_PROMPT=$(build_prompt "$SWARM_TASK_NAME" "$ORIGINAL_PROMPT" "$TASK_TYPE" "$DEPENDS_ON")
fi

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
if [[ "$CLAUDE_FLAGS" == *"--dangerously-skip-permissions"* ]]; then
    claude $CLAUDE_FLAGS --print < "$ENHANCED_PROMPT_FILE" | tee "$OUTPUT_FILE"
    EXIT_CODE=${PIPESTATUS[0]}
else
    if command -v script &> /dev/null; then
        script -q /dev/null bash -c "claude $CLAUDE_FLAGS < \"$ENHANCED_PROMPT_FILE\"" | tee "$OUTPUT_FILE"
        EXIT_CODE=${PIPESTATUS[0]}
    else
        claude $CLAUDE_FLAGS "$(cat "$ENHANCED_PROMPT_FILE")" | tee "$OUTPUT_FILE"
        EXIT_CODE=${PIPESTATUS[0]}
    fi
fi

kill "$HEARTBEAT_PID" 2>/dev/null || true

if [[ $EXIT_CODE -eq 0 ]]; then
    complete_task "$SWARM_SESSION" "$SWARM_TASK_NAME" "$SWARM_AGENT_ID"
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
