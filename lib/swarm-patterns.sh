#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/swarm-state.sh"

format_patterns_for_prompt() {
    local session="$1"
    local listen_types="$2"

    local type_filter=""
    if [[ -n "$listen_types" ]]; then
        type_filter=$(printf '%s\n' "$listen_types" | tr ',' '\n' | jq -R . | jq -s '.')
    fi

    local patterns
    patterns=$(get_patterns "$session")

    if [[ -z "$patterns" ]]; then
        return 0
    fi

    while read -r line; do
        if [[ -z "$line" ]]; then
            continue
        fi
        if [[ -n "$type_filter" ]]; then
            echo "$line" | jq -r --argjson types "$type_filter" 'select(.type as $t | $types | index($t)) | "- [" + .type + "] " + .pattern + " (from " + .file + ")"'
        else
            echo "$line" | jq -r '"- [" + .type + "] " + .pattern + " (from " + .file + ")"'
        fi
    done <<< "$patterns"
}

extract_patterns_from_output() {
    local output_file="$1"
    local agent_id="$2"
    local default_type="$3"
    local default_file="$4"

    if [[ ! -f "$output_file" ]]; then
        return 0
    fi

    grep -E '^Pattern: ' "$output_file" | sed 's/^Pattern: //' | while read -r pattern; do
        if [[ -n "$pattern" ]]; then
            jq -n \
                --arg agent "$agent_id" \
                --arg type "$default_type" \
                --arg pattern "$pattern" \
                --arg file "$default_file" \
                '{agent: $agent, type: $type, pattern: $pattern, file: $file}'
        fi
    done
}
