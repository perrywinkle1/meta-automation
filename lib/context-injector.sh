#!/bin/bash
# context-injector.sh - Build complete prompt with minimal context
# Usage: source context-injector.sh; build_prompt "task-name" "task-prompt" "task-type" "depends-on"

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/logging.sh"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/context-loader.sh"

build_prompt() {
    local task_name="$1"
    local task_prompt="$2"
    local task_type="$3"
    local depends_on="$4"

    # Autonomy mode context
    if [[ "${SWARM_AUTONOMY_MODE:-permissive}" == "permissive" ]]; then
        echo "# Autonomy Mode: PERMISSIVE"
        echo "You have full capability to install tools, modify files, and expand your capabilities."
        echo ""
    fi

    local context
    context=$(load_context "$task_name" "$task_type" "$depends_on")

    cat <<EOM
# Task: $task_name

## Context

$context

---

## Your Task

$task_prompt

---

## Reminders
- Follow the patterns shown above exactly
- Implement all interface contracts if provided
- Run validation before considering task complete
EOM
}

build_prompt_file() {
    local task_name="$1"
    local task_prompt="$2"
    local task_type="$3"
    local depends_on="$4"
    local output_file="$5"

    build_prompt "$task_name" "$task_prompt" "$task_type" "$depends_on" > "$output_file"

    local estimated
    estimated=$(estimate_tokens "$task_type")
    log_info "Built prompt for $task_name (~$estimated context tokens)"
}
