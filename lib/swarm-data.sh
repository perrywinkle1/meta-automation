#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/logging.sh"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/swarm-state.sh"

set_task_data() {
    local session="$1" task="$2" json_payload="$3"

    if [[ -z "$json_payload" ]]; then
        log_warn "No data payload provided for $task"
        return 0
    fi

    swarm_redis HSET "swarm:${session}:data" "$task" "$json_payload" >/dev/null
}

get_task_data() {
    local session="$1" task="$2"
    swarm_redis --raw HGET "swarm:${session}:data" "$task" 2>/dev/null || true
}

get_dependencies_data() {
    local session="$1" deps_csv="$2"

    if [[ -z "$deps_csv" ]]; then
        return 0
    fi

    IFS=',' read -ra deps <<< "$deps_csv"
    for dep in "${deps[@]}"; do
        dep="$(echo "$dep" | xargs)"
        if [[ -z "$dep" ]]; then
            continue
        fi
        local payload
        payload=$(get_task_data "$session" "$dep")
        if [[ -n "$payload" && "$payload" != "(nil)" ]]; then
            echo "{\"task\":\"$dep\",\"data\":$payload}"
        fi
    done
}
