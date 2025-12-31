#!/bin/bash

set -e

STATE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$STATE_LIB_DIR/logging.sh"

SWARM_REDIS_URL="${SWARM_REDIS_URL:-${REDIS_URL:-}}"

swarm_redis() {
    if [[ -n "$SWARM_REDIS_URL" ]]; then
        redis-cli -u "$SWARM_REDIS_URL" "$@"
    else
        redis-cli "$@"
    fi
}

init_swarm_state() {
    local session="$1"
    local tasks_file="$2"

    local tasks_query='.'
    if [[ $(jq -r 'type' "$tasks_file") == "object" ]]; then
        tasks_query='.tasks'
    fi

    # Clear any existing state for the session
    local keys
    keys=$(swarm_redis --raw KEYS "swarm:${session}:*" || true)
    if [[ -n "$keys" ]]; then
        echo "$keys" | xargs swarm_redis DEL
    fi

    local task_count
    task_count=$(jq "$tasks_query | length" "$tasks_file")

    for ((i=0; i<task_count; i++)); do
        local task_name
        task_name=$(jq -r "$tasks_query[$i].name" "$tasks_file")
        swarm_redis HSET "swarm:${session}:tasks" "$task_name" \
            '{"status":"pending","agent":null,"attempts":0}'
    done

    log_info "Initialized swarm state with $task_count tasks"
}

cleanup_swarm_state() {
    local session="$1"
    local keys
    keys=$(swarm_redis --raw KEYS "swarm:${session}:*" || true)
    if [[ -n "$keys" ]]; then
        echo "$keys" | xargs swarm_redis DEL
    fi
}

check_stale_agents() {
    local session="$1"
    local timeout="$2"
    local now
    now=$(date +%s)

    local claims
    claims=$(swarm_redis --raw HGETALL "swarm:${session}:claims" || true)

    local heartbeats
    heartbeats=$(swarm_redis --raw HGETALL "swarm:${session}:heartbeats" || true)

    if [[ -z "$heartbeats" ]]; then
        return 0
    fi

    while read -r agent_id && read -r last_heartbeat; do
        if [[ -z "$agent_id" || -z "$last_heartbeat" ]]; then
            continue
        fi
        local age=$((now - last_heartbeat))
        if [[ $age -gt $timeout ]]; then
            log_warn "Agent $agent_id is stale (last heartbeat ${age}s ago)"
            while read -r task_name && read -r claim_agent; do
                if [[ "$claim_agent" == "$agent_id" ]]; then
                    fail_task "$session" "$task_name" "$agent_id" "stale"
                fi
            done <<< "$claims"
        fi
    done <<< "$heartbeats"
}

get_patterns() {
    local session="$1"
    swarm_redis --raw LRANGE "swarm:${session}:patterns" 0 -1 | while read -r line; do
        if [[ -n "$line" ]]; then
            echo "$line"
        fi
    done
}

complete_task() {
    local session="$1" task="$2" agent_id="$3"
    local data
    local started
    data=$(swarm_redis HGET "swarm:${session}:tasks" "$task" || true)
    if [[ -n "$data" && "$data" != "(nil)" ]]; then
        started=$(echo "$data" | jq -r '.started // 0')
    else
        started=0
    fi
    local duration=$(( $(date +%s) - started ))

    swarm_redis HSET "swarm:${session}:tasks" "$task" \
        "{\"status\":\"complete\",\"agent\":\"$agent_id\",\"duration\":$duration}"

    swarm_redis XADD "swarm:${session}:messages" '*' \
        agent "$agent_id" type "complete" task "$task"
}

fail_task() {
    local session="$1" task="$2" agent_id="$3" error="$4"
    local data
    local attempts
    data=$(swarm_redis HGET "swarm:${session}:tasks" "$task" || true)
    if [[ -n "$data" && "$data" != "(nil)" ]]; then
        attempts=$(echo "$data" | jq -r '.attempts // 0')
    else
        attempts=0
    fi

    swarm_redis HSET "swarm:${session}:tasks" "$task" \
        "{\"status\":\"failed\",\"agent\":\"$agent_id\",\"error\":\"$error\",\"attempts\":$((attempts+1))}"

    swarm_redis RPUSH "swarm:${session}:failures" \
        "{\"task\":\"$task\",\"agent\":\"$agent_id\",\"error\":\"$error\",\"attempt\":$((attempts+1))}"

    swarm_redis HDEL "swarm:${session}:claims" "$task"
}

unclaim_task() {
    local session="$1" task="$2"
    swarm_redis HDEL "swarm:${session}:claims" "$task"
}

count_pending_tasks() {
    local session="$1"
    swarm_redis --raw HGETALL "swarm:${session}:tasks" | while read -r task; read -r data; do
        echo "$data"
    done | jq -r 'select(.status == "pending" or .status == "in_progress")' | wc -l
}

generate_swarm_report() {
    local session="$1"
    local log_dir="${LOG_DIR:-.claude-parallel-logs}/$session"

    mkdir -p "$log_dir"

    {
        echo "# Swarm Execution Report"
        echo ""
        echo "**Session:** $session"
        echo "**Completed:** $(date)"
        echo ""
        echo "## Task Results"
        echo ""
        echo "| Task | Status | Agent | Duration |"
        echo "|------|--------|-------|----------|"
    } > "$log_dir/swarm-report.md"

    swarm_redis --raw HGETALL "swarm:${session}:tasks" | while read -r task; read -r data; do
        local status
        status=$(echo "$data" | jq -r '.status')
        local agent
        agent=$(echo "$data" | jq -r '.agent // "N/A"')
        local duration
        duration=$(echo "$data" | jq -r '.duration // "N/A"')

        local status_icon="..."
        [[ "$status" == "complete" ]] && status_icon="OK"
        [[ "$status" == "failed" ]] && status_icon="FAIL"

        echo "| $task | $status_icon $status | $agent | ${duration}s |" >> "$log_dir/swarm-report.md"
    done

    {
        echo ""
        echo "## Discovered Patterns"
        echo ""
    } >> "$log_dir/swarm-report.md"

    local patterns
    patterns=$(swarm_redis --raw LRANGE "swarm:${session}:patterns" 0 -1 | wc -l)
    if [[ "$patterns" -eq 0 ]]; then
        echo "No patterns discovered." >> "$log_dir/swarm-report.md"
    else
        swarm_redis --raw LRANGE "swarm:${session}:patterns" 0 -1 | while read -r line; do
            if [[ -n "$line" ]]; then
                echo "$line" | jq -r '"- [" + .type + "] " + .pattern + " (from " + .file + " by " + .agent + ")"' >> "$log_dir/swarm-report.md"
            fi
        done
    fi

    log_info "Swarm report written to $log_dir/swarm-report.md"
}

set_swarm_memory() {
    local session="$1"
    local json_payload="$2"

    if [[ -z "$json_payload" ]]; then
        log_warn "No memory payload provided for session $session"
        return 0
    fi

    swarm_redis SET "swarm:${session}:memory" "$json_payload" >/dev/null
}

get_swarm_memory() {
    local session="$1"
    swarm_redis --raw GET "swarm:${session}:memory" 2>/dev/null || true
}

set_swarm_quality() {
    local session="$1"
    local json_payload="$2"

    if [[ -z "$json_payload" ]]; then
        log_warn "No quality payload provided for session $session"
        return 0
    fi

    swarm_redis SET "swarm:${session}:quality" "$json_payload" >/dev/null
}

get_swarm_quality() {
    local session="$1"
    swarm_redis --raw GET "swarm:${session}:quality" 2>/dev/null || true
}
