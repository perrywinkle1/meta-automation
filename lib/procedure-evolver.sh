#!/bin/bash
#
# procedure-evolver.sh - Procedure evolution system for Jarvis
#
# Updates procedural memory (system prompts) based on performance data.
# Implements self-improving procedures that get better over time.
#
# Usage: source lib/procedure-evolver.sh
#
# Environment Variables:
#   SWARM_FEATURE_PROCEDURE_EVOLUTION - Enable/disable (0|1, default: 0)
#   SWARM_FEATURE_SELF_IMPROVEMENT - Master switch (0|1, default: 1)
#   JARVIS_MEMORY_COLLECTION_EPISODES - Episodes collection name
#   JARVIS_MEMORY_COLLECTION_PATTERNS - Patterns collection name
#   JARVIS_MEMORY_COLLECTION_PROCEDURES - Procedures collection name
#
# Functions:
#   evolve_procedures - Evolve procedure for a task type based on performance
#   get_procedure - Get current procedure for a task type
#   validate_procedure - Validate procedure content
#   get_procedure_stats - Get procedure statistics
#

# Get script directory for relative imports
EVOLVER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source dependencies
if [[ -f "$EVOLVER_DIR/swarm-features.sh" ]]; then
    source "$EVOLVER_DIR/swarm-features.sh"
fi

if [[ -f "$EVOLVER_DIR/mcp-helpers.sh" ]]; then
    source "$EVOLVER_DIR/mcp-helpers.sh"
fi

if [[ -f "$EVOLVER_DIR/logging.sh" ]]; then
    source "$EVOLVER_DIR/logging.sh"
fi

# Configuration with defaults
JARVIS_MEMORY_COLLECTION_EPISODES="${JARVIS_MEMORY_COLLECTION_EPISODES:-jarvis-episodes}"
JARVIS_MEMORY_COLLECTION_PATTERNS="${JARVIS_MEMORY_COLLECTION_PATTERNS:-jarvis-patterns}"
JARVIS_MEMORY_COLLECTION_PROCEDURES="${JARVIS_MEMORY_COLLECTION_PROCEDURES:-jarvis-procedures}"

# Minimum procedure length (characters)
PROCEDURE_MIN_LENGTH=100

# Internal: Check if procedure evolution is enabled
_evolution_enabled() {
    if [[ "${SWARM_FEATURE_SELF_IMPROVEMENT:-1}" != "1" ]]; then
        return 1
    fi
    if [[ "${SWARM_FEATURE_PROCEDURE_EVOLUTION:-0}" != "1" ]]; then
        return 1
    fi
    return 0
}

# Internal: Log with evolver prefix
_evolver_log() {
    local level="$1"
    shift
    echo "[PROCEDURE-EVOLVER][$level] $*" >&2
}

# Call Claude for procedure generation
# Arguments:
#   $1 - Prompt for Claude
# Returns:
#   Claude's response
call_claude() {
    local prompt="$1"
    local result

    # Try claude CLI with --print
    if command -v claude &>/dev/null; then
        result=$(echo "$prompt" | timeout 180 claude --print 2>/dev/null)
        if [[ $? -eq 0 && -n "$result" ]]; then
            echo "$result"
            return 0
        fi
    fi

    _evolver_log "ERROR" "Failed to call Claude for procedure evolution"
    return 1
}

# Validate procedure content
# Arguments:
#   $1 - Procedure content to validate
# Returns:
#   0 if valid, 1 if invalid
validate_procedure() {
    local procedure="$1"

    if [[ -z "$procedure" ]]; then
        _evolver_log "WARN" "Empty procedure"
        return 1
    fi

    # Check minimum length
    local length=${#procedure}
    if [[ $length -lt $PROCEDURE_MIN_LENGTH ]]; then
        _evolver_log "WARN" "Procedure too short: $length chars (min: $PROCEDURE_MIN_LENGTH)"
        return 1
    fi

    # Check for numbered steps (must have at least one numbered step)
    if ! echo "$procedure" | grep -qE '^[0-9]+\.' ; then
        _evolver_log "WARN" "Procedure must contain numbered steps (e.g., '1. Step one')"
        return 1
    fi

    # Count numbered steps
    local step_count
    step_count=$(echo "$procedure" | grep -cE '^[0-9]+\.' || echo "0")

    if [[ "$step_count" -lt 2 ]]; then
        _evolver_log "WARN" "Procedure must have at least 2 steps (found: $step_count)"
        return 1
    fi

    _evolver_log "DEBUG" "Procedure validated: $length chars, $step_count steps"
    return 0
}

# Get current procedure for a task type
# Arguments:
#   $1 - Task type (required)
# Returns:
#   Procedure content or empty string
get_procedure() {
    local task_type="$1"

    if [[ -z "$task_type" ]]; then
        echo ""
        return 1
    fi

    local result
    result=$(mcp_chroma_query "$JARVIS_MEMORY_COLLECTION_PROCEDURES" "[\"$task_type procedure\"]" 1 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        echo ""
        return 1
    fi

    local procedure
    procedure=$(echo "$result" | jq -r '.documents[0][0] // empty' 2>/dev/null)

    echo "$procedure"
}

# Evolve procedures for a task type based on performance data
# Arguments:
#   $1 - Task type (required)
# Returns:
#   0 on success, 1 on error
evolve_procedures() {
    local task_type="$1"

    if [[ -z "$task_type" ]]; then
        _evolver_log "ERROR" "Task type required"
        return 1
    fi

    # Feature flag check
    if ! _evolution_enabled; then
        _evolver_log "INFO" "Procedure evolution disabled by feature flags"
        return 0
    fi

    _evolver_log "INFO" "Starting procedure evolution for: $task_type"

    # Get current procedure
    local current_result
    current_result=$(mcp_chroma_query "$JARVIS_MEMORY_COLLECTION_PROCEDURES" "[\"$task_type\"]" 1 2>/dev/null)

    local current_procedure="No procedure exists"
    local current_version=0
    local procedure_id="procedure-$task_type"

    if ! echo "$current_result" | jq -e '.error' >/dev/null 2>&1; then
        local doc
        doc=$(echo "$current_result" | jq -r '.documents[0][0] // empty')
        if [[ -n "$doc" ]]; then
            current_procedure="$doc"
            current_version=$(echo "$current_result" | jq -r '.metadatas[0][0].version // 0' 2>/dev/null)
            procedure_id=$(echo "$current_result" | jq -r '.ids[0][0] // "procedure-'"$task_type"'"' 2>/dev/null)
        fi
    fi

    # Get recent successful episodes for this task type
    local successes
    successes=$(mcp_chroma_query "$JARVIS_MEMORY_COLLECTION_EPISODES" "[\"$task_type successful task\"]" 20 2>/dev/null)

    local success_docs=""
    if ! echo "$successes" | jq -e '.error' >/dev/null 2>&1; then
        # Filter for success outcomes
        success_docs=$(echo "$successes" | jq -r '
            if .documents[0] and .metadatas[0] then
                .documents[0] as $docs |
                .metadatas[0] as $metas |
                [range(0; ($docs | length)) |
                    select(($metas[.].outcome // "") == "success" or ($metas[.].task_type // "") == "'"$task_type"'")
                ] as $indices |
                [$indices[] as $i | $docs[$i]] |
                .[0:10] |
                .[]
            else
                ""
            end
        ' 2>/dev/null | head -10)
    fi

    # Get recent failures
    local failures
    failures=$(mcp_chroma_query "$JARVIS_MEMORY_COLLECTION_EPISODES" "[\"$task_type failed error\"]" 10 2>/dev/null)

    local failure_docs=""
    if ! echo "$failures" | jq -e '.error' >/dev/null 2>&1; then
        failure_docs=$(echo "$failures" | jq -r '
            if .documents[0] and .metadatas[0] then
                .documents[0] as $docs |
                .metadatas[0] as $metas |
                [range(0; ($docs | length)) |
                    select(($metas[.].outcome // "") == "failure")
                ] as $indices |
                [$indices[] as $i | $docs[$i]] |
                .[0:5] |
                .[]
            else
                ""
            end
        ' 2>/dev/null | head -5)
    fi

    # Get relevant patterns
    local patterns
    patterns=$(mcp_chroma_query "$JARVIS_MEMORY_COLLECTION_PATTERNS" "[\"$task_type best practices\"]" 10 2>/dev/null)

    local pattern_docs=""
    if ! echo "$patterns" | jq -e '.error' >/dev/null 2>&1; then
        pattern_docs=$(echo "$patterns" | jq -r '
            if .documents[0] then
                .documents[0] | .[0:10] | .[]
            else
                ""
            end
        ' 2>/dev/null | head -10)
    fi

    # Check if we have enough data to evolve
    if [[ -z "$success_docs" && -z "$pattern_docs" ]]; then
        _evolver_log "INFO" "Not enough data to evolve procedure for: $task_type"
        return 0
    fi

    # Generate evolved procedure using Claude
    local evolution_prompt
    evolution_prompt="You are evolving a procedure for '$task_type' tasks.

## Current Procedure (v$current_version)
$current_procedure

## Recent Successes
${success_docs:-No recent successes recorded}

## Recent Failures
${failure_docs:-No recent failures recorded}

## Learned Patterns
${pattern_docs:-No patterns available}

## Your Task
Create an improved procedure that:
1. Incorporates successful patterns from the data
2. Avoids failure patterns
3. Is actionable and specific with numbered steps
4. Builds on the current procedure (don't start from scratch unless it's new)

Output a markdown document with the new procedure. The procedure MUST:
- Have a clear title/header
- Include numbered steps (1., 2., 3., etc.)
- Be at least 100 characters
- Be practical and actionable

Example format:
## $task_type Procedure

1. First step description
2. Second step description
3. Third step description

Write only the procedure, no additional commentary."

    local new_procedure
    new_procedure=$(call_claude "$evolution_prompt")

    if [[ $? -ne 0 || -z "$new_procedure" ]]; then
        _evolver_log "ERROR" "Failed to generate evolved procedure"
        return 1
    fi

    # Validate the new procedure
    if ! validate_procedure "$new_procedure"; then
        _evolver_log "WARN" "New procedure failed validation, keeping current version"
        return 1
    fi

    # Prepare new version
    local new_version=$((current_version + 1))

    # Create metadata
    local metadata
    metadata=$(jq -n \
        --arg type "procedure" \
        --arg task_type "$task_type" \
        --argjson version "$new_version" \
        --argjson last_updated "$(date +%s)" \
        --argjson previous_version "$current_version" \
        '{
            type: $type,
            task_type: $task_type,
            version: $version,
            last_updated: $last_updated,
            previous_version: $previous_version
        }')

    # Escape procedure content for JSON
    local escaped_procedure
    escaped_procedure=$(echo "$new_procedure" | jq -Rs '.')

    # Upsert the procedure (delete old, add new)
    # First try to delete existing
    mcp_chroma_delete_documents "$JARVIS_MEMORY_COLLECTION_PROCEDURES" "[\"$procedure_id\"]" >/dev/null 2>&1

    # Add new procedure
    local result
    result=$(mcp_chroma_add_documents "$JARVIS_MEMORY_COLLECTION_PROCEDURES" "[$escaped_procedure]" "[\"$procedure_id\"]" "[$metadata]" 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _evolver_log "ERROR" "Failed to save evolved procedure: $(echo "$result" | jq -r '.error')"
        return 1
    fi

    _evolver_log "INFO" "Evolved procedure for '$task_type' to v$new_version (${#new_procedure} chars)"
    return 0
}

# List all procedures
# Returns: JSON with procedures
list_procedures() {
    if ! _evolution_enabled; then
        echo '{"enabled": false}'
        return 0
    fi

    local result
    result=$(mcp_chroma_get "$JARVIS_MEMORY_COLLECTION_PROCEDURES" "" 100 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        echo '{"error": "Failed to list procedures"}'
        return 1
    fi

    echo "$result"
}

# Get procedure statistics
# Returns: JSON with statistics
get_procedure_stats() {
    if ! _evolution_enabled; then
        echo '{"enabled": false, "feature_flag": "SWARM_FEATURE_PROCEDURE_EVOLUTION"}'
        return 0
    fi

    # Count procedures
    local count_result
    count_result=$(mcp_chroma_count "$JARVIS_MEMORY_COLLECTION_PROCEDURES" 2>/dev/null)
    local count
    count=$(echo "$count_result" | jq -r '.count // 0' 2>/dev/null || echo "0")

    # Get procedure list with versions
    local procedures
    procedures=$(mcp_chroma_get "$JARVIS_MEMORY_COLLECTION_PROCEDURES" "" 100 2>/dev/null)

    local task_types="[]"
    if ! echo "$procedures" | jq -e '.error' >/dev/null 2>&1; then
        task_types=$(echo "$procedures" | jq '
            if .metadatas then
                .metadatas | map({
                    task_type: (.task_type // "unknown"),
                    version: (.version // 0),
                    last_updated: (.last_updated // 0)
                })
            else
                []
            end
        ' 2>/dev/null || echo "[]")
    fi

    jq -n \
        --argjson enabled true \
        --argjson count "$count" \
        --argjson procedures "$task_types" \
        '{
            enabled: $enabled,
            collection: "'"$JARVIS_MEMORY_COLLECTION_PROCEDURES"'",
            procedure_count: $count,
            procedures: $procedures
        }'
}

# Initialize procedures collection
init_procedures_collection() {
    if ! _evolution_enabled; then
        return 0
    fi

    _evolver_log "INFO" "Initializing procedures collection"

    mcp_chroma_create_collection "$JARVIS_MEMORY_COLLECTION_PROCEDURES" '{"description": "Jarvis procedural memory"}' >/dev/null 2>&1

    return 0
}

# Create a default procedure for a task type
# Arguments:
#   $1 - Task type (required)
#   $2 - Initial procedure content (required)
# Returns:
#   0 on success, 1 on error
create_default_procedure() {
    local task_type="$1"
    local procedure="$2"

    if [[ -z "$task_type" || -z "$procedure" ]]; then
        _evolver_log "ERROR" "Task type and procedure required"
        return 1
    fi

    if ! _evolution_enabled; then
        _evolver_log "INFO" "Procedure evolution disabled"
        return 0
    fi

    # Validate procedure
    if ! validate_procedure "$procedure"; then
        _evolver_log "ERROR" "Invalid procedure content"
        return 1
    fi

    local procedure_id="procedure-$task_type"

    local metadata
    metadata=$(jq -n \
        --arg type "procedure" \
        --arg task_type "$task_type" \
        --argjson version 1 \
        --argjson created_at "$(date +%s)" \
        --argjson last_updated "$(date +%s)" \
        '{
            type: $type,
            task_type: $task_type,
            version: $version,
            created_at: $created_at,
            last_updated: $last_updated
        }')

    local escaped_procedure
    escaped_procedure=$(echo "$procedure" | jq -Rs '.')

    local result
    result=$(mcp_chroma_add_documents "$JARVIS_MEMORY_COLLECTION_PROCEDURES" "[$escaped_procedure]" "[\"$procedure_id\"]" "[$metadata]" 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _evolver_log "ERROR" "Failed to create procedure: $(echo "$result" | jq -r '.error')"
        return 1
    fi

    _evolver_log "INFO" "Created default procedure for: $task_type"
    return 0
}
