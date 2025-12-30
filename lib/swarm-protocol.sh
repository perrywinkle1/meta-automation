#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/logging.sh"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/swarm-state.sh"

claim_task() {
    local session="$1" task="$2" agent_id="$3"

    local result
    result=$(swarm_redis HSETNX "swarm:${session}:claims" "$task" "$agent_id")
    if [[ "$result" == "1" ]]; then
        swarm_redis HSET "swarm:${session}:tasks" "$task" \
            "{\"status\":\"in_progress\",\"agent\":\"$agent_id\",\"started\":$(date +%s)}"
        return 0
    fi
    return 1
}

report_heartbeat() {
    local session="$1" agent_id="$2" task="$3" status="$4"

    swarm_redis HSET "swarm:${session}:heartbeats" "$agent_id" "$(date +%s)"
    swarm_redis XADD "swarm:${session}:messages" '*' \
        agent "$agent_id" type "heartbeat" task "$task" status "$status"
}

broadcast_pattern() {
    local session="$1" agent_id="$2" pattern_type="$3" pattern="$4" file="$5"

    local json
    json=$(jq -n \
        --arg agent "$agent_id" \
        --arg type "$pattern_type" \
        --arg pattern "$pattern" \
        --arg file "$file" \
        '{agent: $agent, type: $type, pattern: $pattern, file: $file}')

    swarm_redis RPUSH "swarm:${session}:patterns" "$json"
    swarm_redis XADD "swarm:${session}:messages" '*' \
        agent "$agent_id" type "pattern" msg "$pattern"
}
