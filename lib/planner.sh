#!/bin/bash
#
# planner.sh - Intelligent task decomposition layer
#
# Analyzes task complexity and decomposes complex tasks into
# parallelizable subtasks before spawning.
#
# Usage: source lib/planner.sh
#
# Functions:
#   analyze_task_complexity <prompt> - Returns: simple|medium|complex
#   decompose_task <prompt> <context> - Returns JSON array of subtasks
#   plan_before_spawn <spawn_payload> <session> - Pre-spawn planning hook
#   estimate_duration <prompt> - Estimate task duration in minutes
#

PLANNER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLANNER_LOG="${PLANNER_LOG:-/dev/null}"

# Source logging if available
if [[ -f "$PLANNER_DIR/logging.sh" ]]; then
    # shellcheck source=/dev/null
    source "$PLANNER_DIR/logging.sh"
else
    log_info() { echo "[PLANNER] $*" >> "$PLANNER_LOG"; }
fi

# Analyze task complexity based on heuristics
# Returns: simple|medium|complex
analyze_task_complexity() {
    local prompt="$1"

    # Word count
    local word_count
    word_count=$(echo "$prompt" | wc -w | tr -d ' ')

    # Count file mentions (common extensions)
    local file_mentions
    file_mentions=$(echo "$prompt" | grep -oE '[a-zA-Z0-9_/-]+\.(ts|tsx|js|jsx|py|sh|md|json|yaml|yml|go|rs|rb)' | wc -l | tr -d ' ')

    # Count action verbs that suggest multiple steps
    local action_count
    action_count=$(echo "$prompt" | grep -oiE '\b(create|add|modify|update|delete|refactor|implement|build|test|deploy|configure|setup|integrate)\b' | wc -l | tr -d ' ')

    # Count feature keywords
    local feature_count
    feature_count=$(echo "$prompt" | grep -oiE '\b(feature|component|module|service|endpoint|page|view|model|controller|handler)\b' | wc -l | tr -d ' ')

    # Count coordination keywords (suggest dependencies)
    local coordination_count
    coordination_count=$(echo "$prompt" | grep -oiE '\b(then|after|before|finally|first|next|also|and then|once|when)\b' | wc -l | tr -d ' ')

    # Scoring
    local score=0
    [[ $word_count -gt 500 ]] && score=$((score + 3))
    [[ $word_count -gt 200 ]] && score=$((score + 1))
    [[ $file_mentions -gt 5 ]] && score=$((score + 3))
    [[ $file_mentions -gt 2 ]] && score=$((score + 1))
    [[ $action_count -gt 5 ]] && score=$((score + 2))
    [[ $action_count -gt 2 ]] && score=$((score + 1))
    [[ $feature_count -gt 3 ]] && score=$((score + 2))
    [[ $feature_count -gt 1 ]] && score=$((score + 1))
    [[ $coordination_count -gt 3 ]] && score=$((score + 1))

    if [[ $score -ge 6 ]]; then
        echo "complex"
    elif [[ $score -ge 3 ]]; then
        echo "medium"
    else
        echo "simple"
    fi
}

# Estimate task duration in minutes
estimate_duration() {
    local prompt="$1"
    local complexity
    complexity=$(analyze_task_complexity "$prompt")

    case "$complexity" in
        complex) echo 30 ;;
        medium) echo 15 ;;
        simple) echo 5 ;;
        *) echo 10 ;;
    esac
}

# Use Claude to decompose a complex task
# Returns JSON array of subtasks
decompose_task() {
    local prompt="$1"
    local context="${2:-}"

    # Check if planning feature is enabled
    if [[ "${SWARM_FEATURE_AUTO_DECOMPOSE:-0}" != "1" ]]; then
        echo '[]'
        return 0
    fi

    local planner_prompt
    planner_prompt="You are a task decomposition planner for a parallel AI agent swarm.

Given this task:
---
$prompt
---

${context:+Context about the codebase:
$context

}Decompose this into independent subtasks that can run in parallel.

Output ONLY a JSON array (no markdown, no explanation):
[
  {\"name\": \"subtask-kebab-name\", \"prompt\": \"detailed subtask prompt\", \"depends_on\": [], \"priority\": \"high\"},
  {\"name\": \"another-subtask\", \"prompt\": \"another prompt\", \"depends_on\": [\"subtask-kebab-name\"], \"priority\": \"normal\"}
]

Rules:
- Each subtask should be completable in under 20 minutes
- Minimize dependencies between subtasks (prefer parallel execution)
- Group by file/module ownership to avoid conflicts
- Use clear, descriptive names (kebab-case)
- Include a final 'integration' or 'verification' task if subtasks need coordination
- Priority: high (critical path), normal (standard), low (optional/polish)
- Return 2-8 subtasks, never more than 10"

    # Call Claude to decompose
    local result
    result=$(timeout 60 claude --print "$planner_prompt" 2>/dev/null || echo '[]')

    # Try to extract JSON from the response
    local json_result
    json_result=$(echo "$result" | grep -o '\[.*\]' | head -1 || echo '[]')

    # Validate it's proper JSON
    if echo "$json_result" | jq '.' >/dev/null 2>&1; then
        echo "$json_result"
    else
        log_info "Failed to parse decomposition result, returning empty"
        echo '[]'
    fi
}

# Pre-spawn planning hook
# Runs planning layer on spawn payload before tasks are processed
plan_before_spawn() {
    local spawn_payload="$1"
    local session="$2"

    # Check if planning is enabled
    if [[ "${SWARM_FEATURE_PLANNING:-0}" != "1" ]]; then
        echo "$spawn_payload"
        return 0
    fi

    log_info "Running planning layer for session: $session"

    # Extract tasks from payload (handle both array and object with tasks key)
    local tasks
    if echo "$spawn_payload" | jq -e '.tasks' >/dev/null 2>&1; then
        tasks=$(echo "$spawn_payload" | jq -c '.tasks')
    elif echo "$spawn_payload" | jq -e 'type == "array"' >/dev/null 2>&1; then
        tasks="$spawn_payload"
    else
        tasks="[$spawn_payload]"
    fi

    local planned_tasks='[]'

    # Process each task
    while IFS= read -r task; do
        [[ -z "$task" || "$task" == "null" ]] && continue

        local prompt
        prompt=$(echo "$task" | jq -r '.prompt // empty')

        if [[ -z "$prompt" ]]; then
            planned_tasks=$(echo "$planned_tasks" | jq --argjson t "$task" '. + [$t]')
            continue
        fi

        local complexity
        complexity=$(analyze_task_complexity "$prompt")
        log_info "Task complexity: $complexity"

        if [[ "$complexity" == "complex" && "${SWARM_FEATURE_AUTO_DECOMPOSE:-0}" == "1" ]]; then
            log_info "Complex task detected, attempting decomposition..."
            local subtasks
            subtasks=$(decompose_task "$prompt" "")

            local subtask_count
            subtask_count=$(echo "$subtasks" | jq 'length' 2>/dev/null || echo 0)

            if [[ $subtask_count -gt 1 ]]; then
                log_info "Decomposed into $subtask_count subtasks"
                # Merge original task properties into subtasks
                local dir budget capabilities
                dir=$(echo "$task" | jq -r '.dir // empty')
                budget=$(echo "$task" | jq -c '.budget // {}')
                capabilities=$(echo "$task" | jq -c '.capabilities // {}')

                subtasks=$(echo "$subtasks" | jq --arg dir "$dir" --argjson budget "$budget" --argjson caps "$capabilities" '
                    [.[] | . + {
                        "dir": (if $dir != "" then $dir else .dir end),
                        "budget": ($budget + (.budget // {})),
                        "capabilities": ($caps + (.capabilities // {}))
                    }]
                ')

                planned_tasks=$(echo "$planned_tasks" | jq --argjson new "$subtasks" '. + $new')
            else
                log_info "Decomposition produced <=1 task, keeping original"
                planned_tasks=$(echo "$planned_tasks" | jq --argjson t "$task" '. + [$t]')
            fi
        else
            planned_tasks=$(echo "$planned_tasks" | jq --argjson t "$task" '. + [$t]')
        fi
    done < <(echo "$tasks" | jq -c '.[]')

    # Return in original format
    if echo "$spawn_payload" | jq -e '.tasks' >/dev/null 2>&1; then
        echo "$spawn_payload" | jq --argjson tasks "$planned_tasks" '.tasks = $tasks'
    else
        echo "$planned_tasks"
    fi
}

# Get planning statistics
get_planning_stats() {
    jq -n \
        --arg planning "${SWARM_FEATURE_PLANNING:-0}" \
        --arg decompose "${SWARM_FEATURE_AUTO_DECOMPOSE:-0}" \
        '{"planning_enabled": ($planning == "1"), "auto_decompose_enabled": ($decompose == "1")}'
}

# Validate a task definition has required fields
validate_task() {
    local task="$1"

    # Check for required fields
    if ! echo "$task" | jq -e '.name' >/dev/null 2>&1; then
        echo "missing_name"
        return 1
    fi

    if ! echo "$task" | jq -e '.prompt' >/dev/null 2>&1; then
        echo "missing_prompt"
        return 1
    fi

    echo "valid"
    return 0
}

# Sort tasks by priority and dependencies
sort_tasks_by_priority() {
    local tasks="$1"

    # Sort: high priority first, then by dependency count (fewer deps first)
    echo "$tasks" | jq '
        sort_by(
            (if .priority == "high" then 0
             elif .priority == "normal" then 1
             else 2 end),
            ((.depends_on // []) | length)
        )
    '
}
