#!/bin/bash
# context-loader.sh - Load minimal context for a task
# Usage: source context-loader.sh; load_context "task-name" "task-type" "depends-on"

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/logging.sh"

CONTEXT_DIR="${META_AUTOMATION_HOME:-$HOME/meta-automation}/context"
MANIFEST="$CONTEXT_DIR/manifest.json"

load_context() {
    local task_name="$1"
    local task_type="$2"
    local depends_on="$3"

    local context=""
    local token_count=0

    if [[ -f "$CONTEXT_DIR/distilled/rules.md" ]]; then
        context+="$(cat "$CONTEXT_DIR/distilled/rules.md")"
        context+=$'\n\n'
        ((token_count += 300))
    fi

    if [[ -z "$task_type" ]]; then
        task_type=$(detect_task_type "$task_name")
    fi

    local patterns
    patterns=$(jq -r ".task_patterns[\"$task_type\"].patterns // [] | .[]" "$MANIFEST" 2>/dev/null)
    for pattern in $patterns; do
        local pattern_file="$CONTEXT_DIR/distilled/patterns/$pattern"
        if [[ -f "$pattern_file" ]]; then
            context+="$(cat "$pattern_file")"
            context+=$'\n\n'
            ((token_count += 100))
        fi
    done

    if [[ -n "$depends_on" ]]; then
        IFS=',' read -ra deps <<< "$depends_on"
        for dep in "${deps[@]}"; do
            dep="$(echo "$dep" | xargs)"
            if [[ -z "$dep" ]]; then
                continue
            fi
            local interface_file="$CONTEXT_DIR/distilled/interfaces/${dep}.pyi"
            if [[ -f "$interface_file" ]]; then
                context+="## Interface Contract (from $dep)"
                context+=$'\n```python\n'
                context+="$(cat "$interface_file")"
                context+=$'\n```\n\n'
                ((token_count += 150))
            fi
        done
    fi

    local budget
    budget=$(jq -r ".defaults.token_budget // 1500" "$MANIFEST" 2>/dev/null)
    if [[ $token_count -gt $budget ]]; then
        log_warn "Context for $task_name exceeds budget: $token_count > $budget"
    fi

    echo "$context"
}

detect_task_type() {
    local task_name="$1"

    case "$task_name" in
        *model*|*entity*|*schema*)     echo "model" ;;
        *api*|*endpoint*|*route*)      echo "api" ;;
        *repo*|*database*|*storage*)   echo "repository" ;;
        *service*|*logic*|*business*)  echo "service" ;;
        *cli*|*command*|*terminal*)    echo "cli" ;;
        *test*|*spec*)                 echo "test" ;;
        *)                             echo "fallback" ;;
    esac
}

estimate_tokens() {
    local task_type="$1"
    jq -r ".task_patterns[\"$task_type\"].estimated_tokens // .fallback.estimated_tokens // 500" "$MANIFEST" 2>/dev/null
}
