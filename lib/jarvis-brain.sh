#!/bin/bash
# jarvis-brain.sh - Autonomous decision-making for Jarvis
#
# Analyzes tasks and decides execution strategy without user intervention.
# The brain makes all mode decisions internally.

BRAIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source dependencies
source "$BRAIN_DIR/task-analyzer.sh" 2>/dev/null || true

# Source anti-laziness modules (opt-in via environment variables)
source "$BRAIN_DIR/anti-laziness-prompt.sh" 2>/dev/null || true
source "$BRAIN_DIR/mock-detector.sh" 2>/dev/null || true

# ============================================================================
# Main Entry Point
# ============================================================================

jarvis_think_and_act() {
    local task="$1"
    local working_dir="$2"

    echo "🧠 Jarvis analyzing task..."
    echo ""

    # Analyze the task
    local analysis
    analysis=$(analyze_task "$task" "$working_dir")

    # Extract decisions from analysis
    local mode=$(echo "$analysis" | jq -r '.mode // "single"')
    local needs_iteration=$(echo "$analysis" | jq -r '.needs_iteration // false')
    local needs_visual=$(echo "$analysis" | jq -r '.needs_visual // false')
    local needs_ultrathink=$(echo "$analysis" | jq -r '.needs_ultrathink // false')
    local suggested_agents=$(echo "$analysis" | jq -r '.suggested_agents // 1')
    local suggested_timeout=$(echo "$analysis" | jq -r '.suggested_timeout // 30')
    local complexity=$(echo "$analysis" | jq -r '.complexity_score // 0')

    # Log decisions (transparent but automatic)
    echo "📊 Analysis:"
    echo "   Complexity: $complexity/10"
    [[ "$mode" == "swarm" ]] && echo "   → Will use swarm ($suggested_agents agents)"
    [[ "$mode" == "single" ]] && echo "   → Will use single agent"
    [[ "$needs_iteration" == "true" ]] && echo "   → Will iterate until satisfied"
    [[ "$needs_visual" == "true" ]] && echo "   → Will verify visually"
    [[ "$needs_ultrathink" == "true" ]] && echo "   → Will use deep reasoning"
    echo ""

    # Build the enhanced prompt with autonomous context
    local enhanced_task
    enhanced_task=$(build_enhanced_prompt "$task" "$needs_iteration" "$needs_visual" "$needs_ultrathink" "$working_dir")

    # Execute based on analysis
    if [[ "$mode" == "swarm" ]]; then
        execute_swarm "$enhanced_task" "$working_dir" "$suggested_agents" "$suggested_timeout" "$needs_iteration"
    else
        execute_single "$enhanced_task" "$working_dir" "$suggested_timeout" "$needs_iteration"
    fi
}

# ============================================================================
# Prompt Enhancement
# ============================================================================

build_enhanced_prompt() {
    local task="$1"
    local needs_iteration="$2"
    local needs_visual="$3"
    local needs_ultrathink="$4"
    local working_dir="$5"

    local enhanced="$task"

    # Anti-laziness injection (opt-in via JARVIS_ANTI_LAZINESS_ENABLED)
    if [[ "${JARVIS_ANTI_LAZINESS_ENABLED:-0}" == "1" ]]; then
        local anti_laziness_prompt
        anti_laziness_prompt=$(get_anti_laziness_prompt 2>/dev/null || true)
        if [[ -n "$anti_laziness_prompt" ]]; then
            enhanced="${anti_laziness_prompt}

${enhanced}"
        fi
    fi

    # Inject relevant past learnings if context_injector is available
    local learning_context=""
    if [[ -f "$BRAIN_DIR/context_injector.py" ]]; then
        learning_context=$(python3 "$BRAIN_DIR/context_injector.py" "$task" --format=system --context-only 2>/dev/null || true)
        if [[ -n "$learning_context" ]]; then
            enhanced="$learning_context

$enhanced"
        fi
    fi

    # Add deep reasoning preamble
    if [[ "$needs_ultrathink" == "true" ]]; then
        enhanced="## Deep Reasoning Mode

Take time to deeply analyze this task before acting. Consider multiple approaches and their trade-offs.

$enhanced"
    fi

    # Add iteration self-assessment
    if [[ "$needs_iteration" == "true" ]]; then
        enhanced+="

## Self-Assessment Required

After completing the task, assess your own work:
- Did you fully accomplish the goal?
- Are there any remaining issues or improvements?
- Would you be genuinely satisfied with this result?

If not satisfied, continue improving until you are.
Create file '.jarvis-satisfied' when genuinely done with a summary of what was accomplished.
Create file '.jarvis-continue' with notes if more work is needed."
    fi

    # Add visual verification
    if [[ "$needs_visual" == "true" ]]; then
        local verify_url
        verify_url=$(detect_url_from_task "$task" "$working_dir")
        if [[ -n "$verify_url" ]]; then
            enhanced+="

## Visual Verification

After making changes, visually verify at: $verify_url
Use browser tools to take screenshots and confirm improvements look correct."
        fi
    fi

    # Add autonomy rules
    enhanced+="

## Agent Autonomy

You are an autonomous agent with full decision authority:
- **Tools**: Install any tools you need (brew, npm, pip)
- **Approach**: If blocked, find alternative approaches
- **Quality**: Check your own work before declaring done
- **Iteration**: If the result isn't good enough, keep improving"

    echo "$enhanced"
}

# ============================================================================
# URL Detection
# ============================================================================

detect_url_from_task() {
    local task="$1"
    local working_dir="$2"

    # Extract URL from task if present
    local url
    url=$(echo "$task" | grep -oE 'https?://[^ ]+|localhost:[0-9]+' | head -1)

    if [[ -n "$url" ]]; then
        # Add http if just localhost:port
        [[ "$url" != http* ]] && url="http://$url"
        echo "$url"
        return
    fi

    # Check for common dev server files
    if [[ -f "$working_dir/package.json" ]]; then
        # Check for dev server scripts
        local port
        port=$(grep -oE '"dev".*localhost:([0-9]+)' "$working_dir/package.json" 2>/dev/null | grep -oE '[0-9]+' | head -1)
        if [[ -n "$port" ]]; then
            echo "http://localhost:$port"
            return
        fi
    fi
}

# ============================================================================
# Single Agent Execution
# ============================================================================

execute_single() {
    local task="$1"
    local working_dir="$2"
    local timeout="$3"
    local iterate="$4"

    echo "🤖 Executing with single agent..."
    cd "$working_dir" || exit 1

    # Build model flag if specified
    local model_flag=""
    if [[ -n "${JARVIS_MODEL:-}" ]]; then
        model_flag="--model $JARVIS_MODEL"
        echo "   Using model: $JARVIS_MODEL"
    fi

    if [[ "$iterate" == "true" ]]; then
        execute_with_iteration "$task" "$working_dir" "$timeout"
    else
        # Single execution
        claude $model_flag --dangerously-skip-permissions "$task"
    fi
}

execute_with_iteration() {
    local task="$1"
    local working_dir="$2"
    local timeout="$3"

    # Build model flag if specified
    local model_flag=""
    if [[ -n "${JARVIS_MODEL:-}" ]]; then
        model_flag="--model $JARVIS_MODEL"
    fi

    local max_iterations=10
    local iteration=1

    while [[ $iteration -le $max_iterations ]]; do
        echo ""
        echo "════════════════════════════════════════════════════════════════"
        echo "  📍 Iteration $iteration of $max_iterations"
        echo "════════════════════════════════════════════════════════════════"
        echo ""

        local iter_task="$task

---
**Iteration**: $iteration of $max_iterations

**Completion signals**:
- Create '.jarvis-satisfied' when genuinely satisfied with the result
- Create '.jarvis-continue' with notes if more work is needed"

        # Clean up previous signals
        rm -f .jarvis-satisfied .jarvis-continue .jarvis-blocked

        # Run claude
        if ! claude $model_flag --dangerously-skip-permissions "$iter_task"; then
            echo "⚠️ Claude exited with error"
        fi

        # Mock data detection (opt-in via JARVIS_MOCK_DETECTION_ENABLED)
        if [[ "${JARVIS_MOCK_DETECTION_ENABLED:-0}" == "1" ]]; then
            if ! detect_mock_data "$working_dir" > /dev/null 2>&1; then
                echo "⚠️ Mock data detected. Forcing another iteration..."
                local mock_findings
                mock_findings=$(detect_mock_data "$working_dir" 2>&1 || true)
                echo "$mock_findings"
                # Append findings to task for next iteration
                task+="

---
**Mock data detected in iteration $iteration - FIX THESE:**
$mock_findings"
                ((iteration++))
                sleep 1
                continue
            fi
        fi

        # Check completion signals
        if [[ -f ".jarvis-satisfied" ]]; then
            # Validate signal file content (opt-in via JARVIS_SIGNAL_VALIDATION_ENABLED)
            if [[ "${JARVIS_SIGNAL_VALIDATION_ENABLED:-0}" == "1" ]]; then
                if ! validate_satisfaction_signal ".jarvis-satisfied" "$task" 2>&1; then
                    echo "⚠️ .jarvis-satisfied lacks sufficient evidence. Continuing..."
                    rm -f .jarvis-satisfied
                    ((iteration++))
                    sleep 1
                    continue
                fi
            fi

            echo ""
            echo "════════════════════════════════════════════════════════════════"
            echo "  ✅ Jarvis is satisfied after $iteration iterations"
            echo "════════════════════════════════════════════════════════════════"
            echo ""
            cat .jarvis-satisfied
            rm -f .jarvis-satisfied
            return 0
        fi

        if [[ -f ".jarvis-blocked" ]]; then
            echo ""
            echo "⛔ Jarvis is blocked:"
            cat .jarvis-blocked
            rm -f .jarvis-blocked
            return 1
        fi

        if [[ -f ".jarvis-continue" ]]; then
            echo ""
            echo "📝 Continuing with feedback from iteration $iteration..."
            # Append feedback to task for next iteration
            local feedback
            feedback=$(cat .jarvis-continue)
            task+="

---
**Feedback from iteration $iteration**:
$feedback"
            rm -f .jarvis-continue
        fi

        ((iteration++))
        sleep 1
    done

    echo ""
    echo "⚠️ Maximum iterations ($max_iterations) reached without satisfaction"
    return 1
}

# ============================================================================
# Swarm Execution
# ============================================================================

execute_swarm() {
    local task="$1"
    local working_dir="$2"
    local agent_count="$3"
    local timeout="$4"
    local iterate="$5"

    echo "🐝 Executing with swarm ($agent_count agents)..."

    # Check if durable swarm API is available
    if check_swarm_api; then
        submit_to_durable_swarm "$task" "$working_dir" "$agent_count" "$timeout" "$iterate"
    else
        # Fall back to legacy tmux swarm
        execute_legacy_swarm "$task" "$working_dir" "$agent_count"
    fi
}

check_swarm_api() {
    local api_url="${JARVIS_API_URL:-http://localhost:8001}"

    # First, try a simple health check
    if curl -s --max-time 2 "${api_url}/health" > /dev/null 2>&1; then
        return 0
    fi

    # API not available - attempt auto-start
    echo "   🔄 Durable swarm API not running, attempting auto-start..."

    if start_swarm_api; then
        # Wait for API to become ready (max 15 seconds)
        local attempts=0
        local max_attempts=15

        while [[ $attempts -lt $max_attempts ]]; do
            sleep 1
            if curl -s --max-time 2 "${api_url}/health" > /dev/null 2>&1; then
                echo "   ✅ Durable swarm API started successfully"
                return 0
            fi
            ((attempts++))
        done

        echo "   ⚠️ Swarm API started but not responding after ${max_attempts}s"
    fi

    return 1
}

start_swarm_api() {
    local dbos_dir="$(dirname "$BRAIN_DIR")/dbos"
    local pid_file="/tmp/jarvis-swarm-api.pid"
    local log_file="/tmp/jarvis-swarm-api.log"

    # Check if already running via PID file
    if [[ -f "$pid_file" ]]; then
        local existing_pid
        existing_pid=$(cat "$pid_file")
        if kill -0 "$existing_pid" 2>/dev/null; then
            echo "   📌 Swarm API already running (PID: $existing_pid)"
            return 0
        else
            rm -f "$pid_file"
        fi
    fi

    # Check if dbos directory exists
    if [[ ! -d "$dbos_dir" ]]; then
        echo "   ❌ DBOS directory not found: $dbos_dir"
        return 1
    fi

    # Check if Postgres is available (required for DBOS)
    if ! check_postgres; then
        echo "   📦 Starting Postgres container..."
        if ! start_postgres; then
            echo "   ❌ Failed to start Postgres - durable swarm requires Postgres"
            return 1
        fi
        sleep 3  # Give Postgres time to initialize
    fi

    # Check Python and dependencies
    if ! command -v python3 &> /dev/null; then
        echo "   ❌ Python3 not found"
        return 1
    fi

    # Check if uvicorn is installed (key dependency)
    if ! python3 -c "import uvicorn" 2>/dev/null; then
        echo "   📦 Installing DBOS dependencies..."
        pip3 install -q -r "$dbos_dir/requirements.txt" 2>/dev/null || {
            echo "   ❌ Failed to install dependencies"
            return 1
        }
    fi

    # Start the API server in background
    echo "   🚀 Starting durable swarm API server..."

    cd "$dbos_dir"
    nohup python3 main.py > "$log_file" 2>&1 &
    local api_pid=$!
    echo "$api_pid" > "$pid_file"

    # Disown so it survives shell exit
    disown "$api_pid" 2>/dev/null || true

    echo "   📝 API logs: $log_file"
    return 0
}

check_postgres() {
    # Check if Postgres is running on default port
    local pg_port="${POSTGRES_PORT:-5432}"

    # Try docker first (common case)
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -q 'jarvis-postgres'; then
        return 0
    fi

    # Check if port is open
    if command -v nc &> /dev/null; then
        nc -z localhost "$pg_port" 2>/dev/null && return 0
    elif command -v lsof &> /dev/null; then
        lsof -i ":$pg_port" &>/dev/null && return 0
    fi

    return 1
}

start_postgres() {
    # Check if Docker is available
    if ! command -v docker &> /dev/null; then
        echo "   ❌ Docker not found - please install Postgres manually"
        return 1
    fi

    # Check if container exists but is stopped
    if docker ps -a --format '{{.Names}}' | grep -q 'jarvis-postgres'; then
        echo "   🔄 Starting existing Postgres container..."
        docker start jarvis-postgres >/dev/null 2>&1
        return $?
    fi

    # Create and start new container
    echo "   📦 Creating Postgres container for DBOS..."
    docker run -d \
        --name jarvis-postgres \
        -e POSTGRES_DB=jarvis_dbos \
        -e POSTGRES_USER=postgres \
        -e POSTGRES_PASSWORD=postgres \
        -p 5432:5432 \
        postgres:16-alpine >/dev/null 2>&1

    # Set the database URL for the API
    export DBOS_DATABASE_URL="postgresql://postgres:postgres@localhost:5432/jarvis_dbos"

    return $?
}

submit_to_durable_swarm() {
    local task="$1"
    local working_dir="$2"
    local agent_count="$3"
    local timeout="$4"
    local iterate="$5"

    local api_url="${JARVIS_API_URL:-http://localhost:8001}"

    # Build request
    local request_json
    request_json=$(jq -n \
        --arg cmd "$task" \
        --arg dir "$working_dir" \
        --argjson max_agents "$agent_count" \
        --argjson max_minutes "$timeout" \
        '{
            command: $cmd,
            working_dir: $dir,
            max_agents: $max_agents,
            max_minutes: $max_minutes,
            enable_learning: true
        }')

    # Submit to API
    local response
    response=$(curl -s -w "\n%{http_code}" \
        -X POST \
        -H "Content-Type: application/json" \
        -d "$request_json" \
        "${api_url}/swarm")

    local http_code
    http_code=$(echo "$response" | tail -n1)
    local body
    body=$(echo "$response" | sed '$d')

    if [[ "$http_code" != "201" ]]; then
        echo "⚠️ Failed to submit to durable swarm, falling back to legacy..."
        execute_legacy_swarm "$task" "$working_dir" "$agent_count"
        return
    fi

    local swarm_id
    swarm_id=$(echo "$body" | jq -r '.swarm_id')
    echo "📋 Swarm created: $swarm_id"

    # Poll for completion
    poll_swarm_status "$swarm_id" "$api_url"
}

poll_swarm_status() {
    local swarm_id="$1"
    local api_url="$2"

    echo "⏳ Waiting for swarm to complete..."

    local status="planning"
    local prev_status=""

    while [[ "$status" == "planning" || "$status" == "running" ]]; do
        sleep 2
        local status_response
        status_response=$(curl -s "${api_url}/swarm/${swarm_id}")
        status=$(echo "$status_response" | jq -r '.status')

        if [[ "$status" != "$prev_status" ]]; then
            local completed
            completed=$(echo "$status_response" | jq -r '.completed_tasks')
            local total
            total=$(echo "$status_response" | jq -r '.total_tasks')
            echo "   Status: $status (${completed}/${total} tasks)"
            prev_status="$status"
        fi
    done

    echo ""
    if [[ "$status" == "completed" ]]; then
        echo "✅ Swarm completed successfully"
        curl -s "${api_url}/swarm/${swarm_id}" | jq '.'
        return 0
    else
        echo "❌ Swarm failed with status: $status"
        curl -s "${api_url}/swarm/${swarm_id}" | jq '.'
        return 1
    fi
}

execute_legacy_swarm() {
    local task="$1"
    local working_dir="$2"
    local agent_count="$3"

    local script_dir="$(dirname "$BRAIN_DIR")/bin"

    # Check for legacy swarm tools
    if [[ -x "$script_dir/swarm-coordinator" ]]; then
        echo "Using legacy tmux swarm..."

        # Create tasks file
        local tasks_file="/tmp/jarvis-swarm-$(date +%s).json"
        jq -n \
            --arg dir "$working_dir" \
            --arg prompt "$task" \
            '{
                config: { swarm: { enabled: true, output_dir: $dir } },
                tasks: [{ name: "jarvis-task", prompt: $prompt, dir: $dir }]
            }' > "$tasks_file"

        "$script_dir/swarm-coordinator" "$tasks_file"
    else
        echo "⚠️ No swarm backend available, running as single agent..."
        execute_single "$task" "$working_dir" 60 "false"
    fi
}

# ============================================================================
# Export for sourcing
# ============================================================================

# If run directly, show usage
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "jarvis-brain.sh - Source this file, don't run directly"
    echo ""
    echo "Usage:"
    echo "  source lib/jarvis-brain.sh"
    echo "  jarvis_think_and_act \"your task\" \"/path/to/working/dir\""
fi
