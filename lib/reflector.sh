#!/bin/bash
#
# reflector.sh - Post-task Reflection Engine based on Reflexion Architecture
#
# Implements verbal reinforcement learning where agents store textual
# reflections in episodic memory instead of updating weights. This enables
# self-improvement through learning from task outcomes.
#
# Usage: source lib/reflector.sh
#
# Environment Variables:
#   SWARM_FEATURE_REFLECTION - Enable/disable (0|1, default: 1)
#   SWARM_FEATURE_SELF_IMPROVEMENT - Master switch for all self-improvement
#   JARVIS_MEMORY_COLLECTION_EPISODES - Episode collection name
#   JARVIS_MEMORY_COLLECTION_PATTERNS - Pattern collection name
#   REFLECTOR_LOG_LEVEL - Logging level (DEBUG|INFO|WARN|ERROR)
#
# Functions:
#   reflect_on_task - Main reflection function (called after task completion)
#   call_claude - Call Claude for reflection generation
#   build_episode - Build episode document from task data
#   store_episode - Store episode in ChromaDB
#   store_pattern - Store extracted pattern in ChromaDB
#

# Get script directory for relative imports
REFLECTOR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source dependencies
if [[ -f "$REFLECTOR_DIR/swarm-features.sh" ]]; then
    # shellcheck source=./swarm-features.sh
    source "$REFLECTOR_DIR/swarm-features.sh"
fi

if [[ -f "$REFLECTOR_DIR/mcp-helpers.sh" ]]; then
    # shellcheck source=./mcp-helpers.sh
    source "$REFLECTOR_DIR/mcp-helpers.sh"
fi

if [[ -f "$REFLECTOR_DIR/logging.sh" ]]; then
    # shellcheck source=./logging.sh
    source "$REFLECTOR_DIR/logging.sh"
fi

# Configuration
REFLECTOR_LOG_LEVEL="${REFLECTOR_LOG_LEVEL:-INFO}"
REFLECTOR_TIMEOUT="${REFLECTOR_TIMEOUT:-120}"
REFLECTOR_PATTERN_THRESHOLD="${REFLECTOR_PATTERN_THRESHOLD:-0.6}"

# =============================================================================
# INTERNAL HELPERS
# =============================================================================

# Internal: Log messages with reflector prefix
_reflector_log() {
    local level="$1"
    shift

    # Check log level threshold
    case "$REFLECTOR_LOG_LEVEL" in
        DEBUG) ;;
        INFO)  [[ "$level" == "DEBUG" ]] && return ;;
        WARN)  [[ "$level" == "DEBUG" || "$level" == "INFO" ]] && return ;;
        ERROR) [[ "$level" != "ERROR" ]] && return ;;
    esac

    echo "[REFLECTOR][$level] $*" >&2
}

# Internal: Check if reflection is enabled
_reflection_enabled() {
    # Check master switch first
    if [[ "${SWARM_FEATURE_SELF_IMPROVEMENT:-1}" != "1" ]]; then
        return 1
    fi

    # Check reflection-specific flag
    if [[ "${SWARM_FEATURE_REFLECTION:-1}" != "1" ]]; then
        return 1
    fi

    return 0
}

# Internal: Generate unique episode ID
_generate_episode_id() {
    local session="${1:-unknown}"
    local task="${2:-unknown}"
    local timestamp
    timestamp=$(date +%s)
    echo "episode-${session}-${task}-${timestamp}-${RANDOM}"
}

# Internal: Generate unique pattern ID from content
_generate_pattern_id() {
    local content="$1"
    local hash
    hash=$(echo "$content" | md5sum 2>/dev/null | cut -c1-12 || echo "${RANDOM}${RANDOM}")
    echo "pattern-${hash}"
}

# Internal: Escape string for JSON embedding
_json_escape_string() {
    echo "$1" | jq -Rs '.'
}

# =============================================================================
# CLAUDE CALLER
# =============================================================================

# Call Claude for reflection generation
# Tries MCP Anthropic first, falls back to claude CLI
# Arguments:
#   $1 - Prompt to send to Claude
# Returns:
#   Text response from Claude, or empty on failure
call_claude() {
    local prompt="$1"
    local result=""
    local exit_code=0

    if [[ -z "$prompt" ]]; then
        _reflector_log "ERROR" "No prompt provided to call_claude"
        return 1
    fi

    _reflector_log "DEBUG" "Calling Claude for reflection..."

    # Try MCP Anthropic tool first
    # The mcp__anthropic__create_message tool expects messages array format
    local messages_json
    messages_json=$(jq -n --arg content "$prompt" '[{"role": "user", "content": $content}]')

    # Build the MCP call
    local mcp_prompt="Use the mcp__anthropic__create_message MCP tool with these parameters: {\"messages\": $messages_json, \"max_tokens\": 2048}. Return only the raw JSON result."

    result=$(timeout "$REFLECTOR_TIMEOUT" claude --print "$mcp_prompt" 2>/dev/null)
    exit_code=$?

    if [[ $exit_code -eq 0 && -n "$result" ]]; then
        # Try to extract the text content from MCP response
        local extracted
        extracted=$(echo "$result" | jq -r '.content[0].text // .text // .result // .' 2>/dev/null)

        if [[ -n "$extracted" && "$extracted" != "null" ]]; then
            _reflector_log "DEBUG" "Got response via MCP Anthropic"
            echo "$extracted"
            return 0
        fi
    fi

    _reflector_log "DEBUG" "MCP Anthropic failed or returned empty, falling back to claude CLI"

    # Fall back to direct claude CLI call
    result=$(echo "$prompt" | timeout "$REFLECTOR_TIMEOUT" claude --print 2>/dev/null)
    exit_code=$?

    if [[ $exit_code -eq 0 && -n "$result" ]]; then
        _reflector_log "DEBUG" "Got response via claude CLI"
        echo "$result"
        return 0
    fi

    _reflector_log "ERROR" "All Claude call methods failed (exit code: $exit_code)"
    return 1
}

# =============================================================================
# EPISODE STORAGE
# =============================================================================

# Store episode in ChromaDB
# Uses memory-core.sh if available, otherwise direct MCP calls
# Arguments:
#   $1 - Episode document (JSON string)
#   $2 - Episode metadata (JSON string)
# Returns:
#   0 on success, 1 on failure
store_episode() {
    local document="$1"
    local metadata="$2"

    if [[ -z "$document" ]]; then
        _reflector_log "ERROR" "No document provided to store_episode"
        return 1
    fi

    local collection="${JARVIS_MEMORY_COLLECTION_EPISODES:-jarvis-episodes}"
    local episode_id

    # Extract session and task from metadata for ID generation
    local session task
    session=$(echo "$metadata" | jq -r '.session // "unknown"' 2>/dev/null)
    task=$(echo "$metadata" | jq -r '.task_name // "unknown"' 2>/dev/null)
    episode_id=$(_generate_episode_id "$session" "$task")

    _reflector_log "DEBUG" "Storing episode $episode_id in $collection"

    # Check if memory-core.sh provides store_episode
    if type -t memory_store_episode &>/dev/null; then
        _reflector_log "DEBUG" "Using memory-core.sh store_episode"
        memory_store_episode "$episode_id" "$document" "$metadata"
        return $?
    fi

    # Direct MCP call as fallback
    # Escape document for JSON array
    local doc_escaped
    doc_escaped=$(_json_escape_string "$document")

    local documents="[$doc_escaped]"
    local ids="[\"$episode_id\"]"
    local metadatas="[$metadata]"

    # Ensure collection exists
    mcp_chroma_create_collection "$collection" '{"type": "episodic", "version": "1.0"}' >/dev/null 2>&1

    # Add document
    local result
    result=$(mcp_chroma_add_documents "$collection" "$documents" "$ids" "$metadatas" 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _reflector_log "ERROR" "Failed to store episode: $(echo "$result" | jq -r '.error')"
        return 1
    fi

    _reflector_log "INFO" "Stored episode $episode_id"
    return 0
}

# Store pattern in ChromaDB
# Arguments:
#   $1 - Pattern content (string)
#   $2 - Pattern metadata (JSON string)
# Returns:
#   0 on success, 1 on failure
store_pattern() {
    local content="$1"
    local metadata="$2"

    if [[ -z "$content" ]]; then
        _reflector_log "ERROR" "No content provided to store_pattern"
        return 1
    fi

    local collection="${JARVIS_MEMORY_COLLECTION_PATTERNS:-jarvis-patterns}"
    local pattern_id
    pattern_id=$(_generate_pattern_id "$content")

    _reflector_log "DEBUG" "Storing pattern $pattern_id in $collection"

    # Check if memory-core.sh provides store_pattern
    if type -t memory_store_pattern &>/dev/null; then
        _reflector_log "DEBUG" "Using memory-core.sh store_pattern"
        memory_store_pattern "$pattern_id" "$content" "$metadata"
        return $?
    fi

    # Direct MCP call as fallback
    local doc_escaped
    doc_escaped=$(_json_escape_string "$content")

    local documents="[$doc_escaped]"
    local ids="[\"$pattern_id\"]"
    local metadatas="[$metadata]"

    # Ensure collection exists
    mcp_chroma_create_collection "$collection" '{"type": "semantic", "version": "1.0"}' >/dev/null 2>&1

    # Check if similar pattern already exists
    local existing
    existing=$(mcp_chroma_query "$collection" "[$doc_escaped]" 1 2>/dev/null)

    local distance
    distance=$(echo "$existing" | jq -r '.distances[0][0] // 1' 2>/dev/null)

    # If very similar pattern exists (distance < 0.15), update confidence instead
    if [[ -n "$distance" ]] && (( $(echo "$distance < 0.15" | bc -l 2>/dev/null || echo 0) )); then
        local existing_id
        existing_id=$(echo "$existing" | jq -r '.ids[0][0] // ""' 2>/dev/null)

        if [[ -n "$existing_id" && "$existing_id" != "null" ]]; then
            _reflector_log "DEBUG" "Similar pattern exists ($existing_id), skipping duplicate"
            return 0
        fi
    fi

    # Add new pattern
    local result
    result=$(mcp_chroma_add_documents "$collection" "$documents" "$ids" "$metadatas" 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _reflector_log "ERROR" "Failed to store pattern: $(echo "$result" | jq -r '.error')"
        return 1
    fi

    _reflector_log "INFO" "Stored pattern $pattern_id"
    return 0
}

# =============================================================================
# REFLECTION GENERATION
# =============================================================================

# Build the reflection prompt for Claude
# Arguments:
#   $1 - Task prompt
#   $2 - Outcome (success|partial|failure)
#   $3 - Exit code
#   $4 - Duration in seconds
#   $5 - Log tail (last 100 lines)
# Returns:
#   Formatted prompt string
_build_reflection_prompt() {
    local task_prompt="$1"
    local outcome="$2"
    local exit_code="$3"
    local duration="$4"
    local log_tail="$5"

    cat <<EOF
You are a reflection agent analyzing a completed task.

## Task Prompt
$task_prompt

## Outcome
- Status: $outcome
- Exit Code: $exit_code
- Duration: ${duration}s

## Execution Log (last 100 lines)
$log_tail

## Your Task
Generate a structured reflection with:
1. **What Worked**: Specific techniques that led to success
2. **What Failed**: Approaches that didn't work and why
3. **Key Decisions**: Important choices made during execution
4. **Pattern Extracted**: A generalizable lesson (1-2 sentences)
5. **Importance Score**: 0.0-1.0 (how valuable is this for future tasks?)

Output ONLY valid JSON with no additional text:
{
  "what_worked": ["technique 1", "technique 2"],
  "what_failed": ["issue 1", "issue 2"],
  "key_decisions": ["decision 1", "decision 2"],
  "pattern": "The key insight that can be applied to future similar tasks",
  "importance": 0.7
}
EOF
}

# Parse reflection JSON from Claude's response
# Arguments:
#   $1 - Claude's response text
# Returns:
#   Parsed JSON or default structure on parse failure
_parse_reflection_response() {
    local response="$1"

    if [[ -z "$response" ]]; then
        _reflector_log "WARN" "Empty response from Claude"
        echo '{"what_worked":[],"what_failed":[],"key_decisions":[],"pattern":"Reflection generation failed","importance":0.0}'
        return 1
    fi

    # Try to extract JSON from the response
    # Claude might include markdown code blocks or extra text
    local json_content

    # First, try to parse the whole response as JSON
    if echo "$response" | jq -e '.' >/dev/null 2>&1; then
        json_content="$response"
    else
        # Try to extract JSON from markdown code block
        json_content=$(echo "$response" | sed -n '/^```json/,/^```$/p' | sed '1d;$d' 2>/dev/null)

        # If that didn't work, try to find JSON object in the text
        if ! echo "$json_content" | jq -e '.' >/dev/null 2>&1; then
            json_content=$(echo "$response" | grep -o '{[^}]*}' | head -1 2>/dev/null)
        fi

        # If still no luck, try to extract everything between first { and last }
        if ! echo "$json_content" | jq -e '.' >/dev/null 2>&1; then
            json_content=$(echo "$response" | sed -n '/{/,/}/p' 2>/dev/null)
        fi
    fi

    # Validate the extracted JSON has the required fields
    if echo "$json_content" | jq -e '.pattern and .importance' >/dev/null 2>&1; then
        # Normalize the JSON structure
        echo "$json_content" | jq '{
            what_worked: (.what_worked // []),
            what_failed: (.what_failed // []),
            key_decisions: (.key_decisions // []),
            pattern: (.pattern // ""),
            importance: ((.importance // 0.5) | tonumber | if . > 1 then 1 elif . < 0 then 0 else . end)
        }'
        return 0
    fi

    _reflector_log "WARN" "Failed to parse valid reflection JSON from response"
    echo '{"what_worked":[],"what_failed":[],"key_decisions":[],"pattern":"Reflection parsing failed","importance":0.0}'
    return 1
}

# =============================================================================
# MAIN REFLECTION FUNCTION
# =============================================================================

# Main reflection function - called after task completion
# Arguments:
#   $1 - task_dir: Directory containing task files (logs, etc.)
#   $2 - task_json: JSON string with task metadata
#   $3 - outcome: Task outcome (success|partial|failure)
# Returns:
#   0 on success, 1 on failure (non-fatal)
reflect_on_task() {
    local task_dir="$1"
    local task_json="$2"
    local outcome="$3"

    # Feature flag check - early return if disabled
    if ! _reflection_enabled; then
        _reflector_log "DEBUG" "Reflection disabled, skipping"
        return 0
    fi

    _reflector_log "INFO" "Starting reflection for outcome: $outcome"

    # Validate inputs
    if [[ -z "$task_json" ]]; then
        _reflector_log "ERROR" "No task_json provided"
        return 1
    fi

    if [[ -z "$outcome" ]]; then
        outcome="unknown"
    fi

    # Extract task data from JSON
    local prompt exit_code duration task_name task_type session
    prompt=$(echo "$task_json" | jq -r '.prompt // .command // "No prompt available"' 2>/dev/null)
    exit_code=$(echo "$task_json" | jq -r '.exit_code // 0' 2>/dev/null)
    duration=$(echo "$task_json" | jq -r '.duration_seconds // .duration // 0' 2>/dev/null)
    task_name=$(echo "$task_json" | jq -r '.task_name // .name // "unknown"' 2>/dev/null)
    task_type=$(echo "$task_json" | jq -r '.task_type // .type // "general"' 2>/dev/null)
    session=$(echo "$task_json" | jq -r '.session // .session_id // "unknown"' 2>/dev/null)

    # Get log tail if task_dir exists
    local log_tail="No logs available"
    if [[ -d "$task_dir" ]]; then
        local log_file=""
        # Try common log file names
        for candidate in "agent.log" "output.log" "task.log" "claude.log"; do
            if [[ -f "$task_dir/$candidate" ]]; then
                log_file="$task_dir/$candidate"
                break
            fi
        done

        if [[ -n "$log_file" ]]; then
            log_tail=$(tail -100 "$log_file" 2>/dev/null || echo "Could not read log file")
        fi
    fi

    # Build reflection prompt
    local reflection_prompt
    reflection_prompt=$(_build_reflection_prompt "$prompt" "$outcome" "$exit_code" "$duration" "$log_tail")

    # Call Claude for reflection
    _reflector_log "DEBUG" "Requesting reflection from Claude..."
    local claude_response
    claude_response=$(call_claude "$reflection_prompt")

    if [[ -z "$claude_response" ]]; then
        _reflector_log "ERROR" "Failed to get reflection from Claude"
        return 1
    fi

    # Parse the reflection response
    local reflection
    reflection=$(_parse_reflection_response "$claude_response")

    if [[ -z "$reflection" ]]; then
        _reflector_log "ERROR" "Failed to parse reflection"
        return 1
    fi

    _reflector_log "DEBUG" "Parsed reflection: $reflection"

    # Build episode document
    local episode_doc
    episode_doc=$(cat <<EOF
Task: $prompt
Approach: $(echo "$reflection" | jq -r '.what_worked | join("; ")' 2>/dev/null)
Outcome: ${outcome^^}
Duration: ${duration}s
Key decisions: $(echo "$reflection" | jq -r '.key_decisions | join("; ")' 2>/dev/null)
What failed: $(echo "$reflection" | jq -r '.what_failed | join("; ")' 2>/dev/null)
Pattern: $(echo "$reflection" | jq -r '.pattern' 2>/dev/null)
EOF
    )

    # Build episode metadata
    local importance
    importance=$(echo "$reflection" | jq -r '.importance // 0.5' 2>/dev/null)

    local episode_metadata
    episode_metadata=$(jq -n \
        --arg type "episode" \
        --arg task_type "$task_type" \
        --arg outcome "$outcome" \
        --argjson exit_code "$exit_code" \
        --argjson duration_seconds "$duration" \
        --arg session "$session" \
        --arg task_name "$task_name" \
        --argjson importance "$importance" \
        --argjson last_accessed "$(date +%s)" \
        --argjson access_count 1 \
        --argjson created_at "$(date +%s)" \
        '{
            type: $type,
            task_type: $task_type,
            outcome: $outcome,
            exit_code: $exit_code,
            duration_seconds: $duration_seconds,
            session: $session,
            task_name: $task_name,
            importance: $importance,
            last_accessed: $last_accessed,
            access_count: $access_count,
            created_at: $created_at
        }'
    )

    # Store episode
    _reflector_log "INFO" "Storing episode..."
    if ! store_episode "$episode_doc" "$episode_metadata"; then
        _reflector_log "WARN" "Failed to store episode (non-fatal)"
    fi

    # Extract and store pattern if importance > threshold
    local pattern_threshold="${REFLECTOR_PATTERN_THRESHOLD:-0.6}"

    if (( $(echo "$importance > $pattern_threshold" | bc -l 2>/dev/null || echo 0) )); then
        local pattern_content
        pattern_content=$(echo "$reflection" | jq -r '.pattern // ""' 2>/dev/null)

        if [[ -n "$pattern_content" && "$pattern_content" != "null" && "$pattern_content" != "" ]]; then
            _reflector_log "INFO" "Extracting pattern (importance $importance > $pattern_threshold)..."

            local pattern_metadata
            pattern_metadata=$(jq -n \
                --arg type "pattern" \
                --arg category "$task_type" \
                --argjson confidence "$importance" \
                --argjson created_at "$(date +%s)" \
                --argjson last_confirmed "$(date +%s)" \
                --argjson confirmation_count 1 \
                --arg source_episode "$task_name" \
                '{
                    type: $type,
                    category: $category,
                    confidence: $confidence,
                    created_at: $created_at,
                    last_confirmed: $last_confirmed,
                    confirmation_count: $confirmation_count,
                    source_episode: $source_episode
                }'
            )

            if ! store_pattern "$pattern_content" "$pattern_metadata"; then
                _reflector_log "WARN" "Failed to store pattern (non-fatal)"
            else
                _reflector_log "INFO" "Pattern stored successfully"
            fi
        fi
    else
        _reflector_log "DEBUG" "Importance $importance <= $pattern_threshold, skipping pattern extraction"
    fi

    _reflector_log "INFO" "Reflection complete for task: $task_name"
    return 0
}

# =============================================================================
# EXPORTS
# =============================================================================

# Export main functions for use by other scripts
export -f reflect_on_task
export -f call_claude
export -f store_episode
export -f store_pattern
