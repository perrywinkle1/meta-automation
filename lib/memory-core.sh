#!/bin/bash
#
# memory-core.sh - Core memory infrastructure for Jarvis self-improvement
#
# Provides ChromaDB collection management and storage functions.
# Based on Reflexion architecture with 3 memory types:
#   - Episodic: Task execution records
#   - Semantic: Extracted patterns
#   - Procedural: Evolved procedures
#
# Usage: source lib/memory-core.sh
#
# Environment Variables (from swarm-features.sh):
#   SWARM_FEATURE_SELF_IMPROVEMENT - Master switch for self-improvement layer
#   SWARM_FEATURE_SEMANTIC_MEMORY - Enable ChromaDB semantic memory
#   JARVIS_MEMORY_COLLECTION_EPISODES - Episodes collection name
#   JARVIS_MEMORY_COLLECTION_PATTERNS - Patterns collection name
#   JARVIS_MEMORY_COLLECTION_PROCEDURES - Procedures collection name
#
# Functions:
#   init_memory_collections - Initialize all 3 ChromaDB collections
#   store_episode - Store task execution record
#   store_pattern - Store extracted pattern/lesson
#   store_procedure - Store/update evolved procedure
#

# Get script directory for relative imports
MEMORY_CORE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source dependencies
# shellcheck source=./swarm-features.sh
if [[ -f "$MEMORY_CORE_DIR/swarm-features.sh" ]]; then
    source "$MEMORY_CORE_DIR/swarm-features.sh"
else
    echo "[WARN] swarm-features.sh not found, using defaults" >&2
    SWARM_FEATURE_SELF_IMPROVEMENT="${SWARM_FEATURE_SELF_IMPROVEMENT:-0}"
    SWARM_FEATURE_SEMANTIC_MEMORY="${SWARM_FEATURE_SEMANTIC_MEMORY:-0}"
fi

# shellcheck source=./mcp-helpers.sh
if [[ -f "$MEMORY_CORE_DIR/mcp-helpers.sh" ]]; then
    source "$MEMORY_CORE_DIR/mcp-helpers.sh"
else
    echo "[ERROR] mcp-helpers.sh not found, memory-core requires MCP helpers" >&2
    SWARM_FEATURE_SELF_IMPROVEMENT=0
    SWARM_FEATURE_SEMANTIC_MEMORY=0
fi

# Source logging if available
# shellcheck source=./logging.sh
if [[ -f "$MEMORY_CORE_DIR/logging.sh" ]]; then
    source "$MEMORY_CORE_DIR/logging.sh"
else
    # Fallback logging functions
    log_info() { echo "[INFO] $*"; }
    log_warn() { echo "[WARN] $*" >&2; }
    log_error() { echo "[ERROR] $*" >&2; }
fi

# =============================================================================
# INTERNAL HELPERS
# =============================================================================

# Check if memory features are enabled
_memory_enabled() {
    [[ "${SWARM_FEATURE_SELF_IMPROVEMENT:-0}" == "1" ]] && \
    [[ "${SWARM_FEATURE_SEMANTIC_MEMORY:-0}" == "1" ]]
}

# Generate a unique document ID
# Arguments:
#   $1 - Prefix (episode, pattern, procedure)
#   $2 - Session ID (optional)
#   $3 - Task name (optional)
# Returns:
#   Unique ID string
_generate_memory_id() {
    local prefix="$1"
    local session="${2:-unknown}"
    local task="${3:-unknown}"

    # Sanitize inputs for ID
    session="${session//[^a-zA-Z0-9_-]/_}"
    task="${task//[^a-zA-Z0-9_-]/_}"

    # Create unique ID with timestamp and random component
    echo "${prefix}-${session}-${task}-$(date +%s)-${RANDOM}"
}

# Log memory operation with consistent prefix
_memory_log() {
    local level="$1"
    shift
    echo "[MEMORY-CORE][$level] $*" >&2
}

# =============================================================================
# COLLECTION INITIALIZATION
# =============================================================================

# Initialize all 3 ChromaDB collections for Jarvis memory
# Creates jarvis-episodes, jarvis-patterns, and jarvis-procedures
# Uses get_or_create=true so it's idempotent
# Returns:
#   0 on success, 1 if disabled or any collection fails
init_memory_collections() {
    if ! _memory_enabled; then
        _memory_log "INFO" "Memory features disabled, skipping collection init"
        return 0
    fi

    local failed=0
    local timestamp
    timestamp=$(date +%s)

    # Collection names from feature flags or defaults
    local episodes_collection="${JARVIS_MEMORY_COLLECTION_EPISODES:-jarvis-episodes}"
    local patterns_collection="${JARVIS_MEMORY_COLLECTION_PATTERNS:-jarvis-patterns}"
    local procedures_collection="${JARVIS_MEMORY_COLLECTION_PROCEDURES:-jarvis-procedures}"

    # Initialize Episodes Collection
    _memory_log "INFO" "Initializing collection: $episodes_collection"
    local episodes_metadata
    episodes_metadata=$(cat <<EOF
{
    "description": "Task execution records for Jarvis self-improvement",
    "memory_type": "episodic",
    "version": "1.0",
    "created": $timestamp,
    "purpose": "Store complete task execution context and outcomes"
}
EOF
)

    local result
    result=$(mcp_chroma_create_collection "$episodes_collection" "$episodes_metadata" 2>/dev/null)
    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _memory_log "ERROR" "Failed to create $episodes_collection: $(echo "$result" | jq -r '.error')"
        failed=1
    else
        _memory_log "INFO" "Collection ready: $episodes_collection"
    fi

    # Initialize Patterns Collection
    _memory_log "INFO" "Initializing collection: $patterns_collection"
    local patterns_metadata
    patterns_metadata=$(cat <<EOF
{
    "description": "Extracted patterns and lessons from task executions",
    "memory_type": "semantic",
    "version": "1.0",
    "created": $timestamp,
    "purpose": "Store generalizable knowledge from episodic memory"
}
EOF
)

    result=$(mcp_chroma_create_collection "$patterns_collection" "$patterns_metadata" 2>/dev/null)
    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _memory_log "ERROR" "Failed to create $patterns_collection: $(echo "$result" | jq -r '.error')"
        failed=1
    else
        _memory_log "INFO" "Collection ready: $patterns_collection"
    fi

    # Initialize Procedures Collection
    _memory_log "INFO" "Initializing collection: $procedures_collection"
    local procedures_metadata
    procedures_metadata=$(cat <<EOF
{
    "description": "Evolved procedures and system prompts for task types",
    "memory_type": "procedural",
    "version": "1.0",
    "created": $timestamp,
    "purpose": "Store optimized procedures based on performance data"
}
EOF
)

    result=$(mcp_chroma_create_collection "$procedures_collection" "$procedures_metadata" 2>/dev/null)
    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _memory_log "ERROR" "Failed to create $procedures_collection: $(echo "$result" | jq -r '.error')"
        failed=1
    else
        _memory_log "INFO" "Collection ready: $procedures_collection"
    fi

    if [[ $failed -eq 1 ]]; then
        _memory_log "WARN" "Some collections failed to initialize"
        return 1
    fi

    _memory_log "INFO" "All memory collections initialized successfully"
    return 0
}

# =============================================================================
# EPISODE STORAGE
# =============================================================================

# Store a task execution episode in episodic memory
# Arguments:
#   $1 - task_json: JSON string with task details (prompt, command, etc.)
#   $2 - reflection_json: JSON string with reflection output
#   $3 - outcome: success, partial, or failure
# Returns:
#   0 on success, 1 on failure
store_episode() {
    local task_json="$1"
    local reflection_json="$2"
    local outcome="$3"

    if ! _memory_enabled; then
        return 0
    fi

    if [[ -z "$task_json" ]]; then
        _memory_log "ERROR" "task_json is required for store_episode"
        return 1
    fi

    # Extract fields from task JSON
    local task_type task_name prompt exit_code duration session
    task_type=$(echo "$task_json" | jq -r '.task_type // .metadata.task_type // "unknown"' 2>/dev/null)
    task_name=$(echo "$task_json" | jq -r '.name // .task_name // "unknown"' 2>/dev/null)
    prompt=$(echo "$task_json" | jq -r '.prompt // .command // ""' 2>/dev/null)
    exit_code=$(echo "$task_json" | jq -r '.exit_code // 0' 2>/dev/null)
    duration=$(echo "$task_json" | jq -r '.duration_seconds // .duration // 0' 2>/dev/null)
    session=$(echo "$task_json" | jq -r '.session // .session_id // "unknown"' 2>/dev/null)

    # Extract importance from reflection if available
    local importance
    importance=$(echo "$reflection_json" | jq -r '.importance // 0.5' 2>/dev/null)

    # Validate importance is a number between 0 and 1
    if ! [[ "$importance" =~ ^[0-9]*\.?[0-9]+$ ]] || \
       (( $(echo "$importance < 0" | bc -l) )) || \
       (( $(echo "$importance > 1" | bc -l) )); then
        importance="0.5"
    fi

    # Generate unique ID
    local doc_id
    doc_id=$(_generate_memory_id "episode" "$session" "$task_name")

    # Build document content
    local document_content
    document_content=$(cat <<EOF
Task: $task_name
Type: $task_type
Prompt: $prompt
Outcome: $outcome
Exit Code: $exit_code
Duration: ${duration}s
EOF
)

    # Add reflection content if available
    if [[ -n "$reflection_json" && "$reflection_json" != "null" && "$reflection_json" != "{}" ]]; then
        local what_worked what_failed key_decisions pattern_text
        what_worked=$(echo "$reflection_json" | jq -r '.what_worked // [] | if type == "array" then join(", ") else . end' 2>/dev/null)
        what_failed=$(echo "$reflection_json" | jq -r '.what_failed // [] | if type == "array" then join(", ") else . end' 2>/dev/null)
        key_decisions=$(echo "$reflection_json" | jq -r '.key_decisions // [] | if type == "array" then join(", ") else . end' 2>/dev/null)
        pattern_text=$(echo "$reflection_json" | jq -r '.pattern // ""' 2>/dev/null)

        document_content+="
What Worked: $what_worked
What Failed: $what_failed
Key Decisions: $key_decisions
Pattern: $pattern_text"
    fi

    # Escape document for JSON
    local escaped_document
    escaped_document=$(echo "$document_content" | jq -Rs '.')

    local documents="[$escaped_document]"
    local ids="[\"$doc_id\"]"

    # Build metadata
    local timestamp
    timestamp=$(date +%s)
    local metadata
    metadata=$(jq -n \
        --arg type "episode" \
        --arg task_type "$task_type" \
        --arg outcome "$outcome" \
        --argjson exit_code "$exit_code" \
        --argjson duration_seconds "$duration" \
        --arg session "$session" \
        --arg task_name "$task_name" \
        --argjson importance "$importance" \
        --argjson last_accessed "$timestamp" \
        --argjson access_count 1 \
        --argjson created_at "$timestamp" \
        --argjson consolidated false \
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
            created_at: $created_at,
            consolidated: $consolidated
        }'
    )
    local metadatas="[$metadata]"

    # Store in ChromaDB
    local collection="${JARVIS_MEMORY_COLLECTION_EPISODES:-jarvis-episodes}"
    local result
    result=$(mcp_chroma_add_documents "$collection" "$documents" "$ids" "$metadatas" 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _memory_log "ERROR" "Failed to store episode: $(echo "$result" | jq -r '.error')"
        return 1
    fi

    _memory_log "DEBUG" "Stored episode $doc_id (outcome: $outcome, importance: $importance)"
    return 0
}

# =============================================================================
# PATTERN STORAGE
# =============================================================================

# Store an extracted pattern in semantic memory
# Arguments:
#   $1 - pattern_content: The pattern text (generalized lesson)
#   $2 - category: Category for the pattern (e.g., react, testing, debugging)
#   $3 - confidence: Confidence score 0.0-1.0
#   $4 - source_episodes: JSON array of source episode IDs (optional)
# Returns:
#   0 on success, 1 on failure
store_pattern() {
    local pattern_content="$1"
    local category="${2:-general}"
    local confidence="${3:-0.5}"
    local source_episodes="${4:-[]}"

    if ! _memory_enabled; then
        return 0
    fi

    if [[ -z "$pattern_content" ]]; then
        _memory_log "ERROR" "pattern_content is required for store_pattern"
        return 1
    fi

    # Validate confidence is a number between 0 and 1
    if ! [[ "$confidence" =~ ^[0-9]*\.?[0-9]+$ ]] || \
       (( $(echo "$confidence < 0" | bc -l) )) || \
       (( $(echo "$confidence > 1" | bc -l) )); then
        confidence="0.5"
    fi

    # Validate source_episodes is valid JSON array
    if ! echo "$source_episodes" | jq -e '.' >/dev/null 2>&1; then
        source_episodes="[]"
    fi

    # Generate unique ID based on content hash for deduplication
    local content_hash
    content_hash=$(echo "$pattern_content" | md5 2>/dev/null || echo "$pattern_content" | md5sum 2>/dev/null | cut -c1-12)
    local doc_id="pattern-${content_hash:0:12}-$(date +%s)"

    # Escape pattern content for JSON
    local escaped_content
    escaped_content=$(echo "$pattern_content" | jq -Rs '.')

    local documents="[$escaped_content]"
    local ids="[\"$doc_id\"]"

    # Build metadata
    local timestamp
    timestamp=$(date +%s)
    local metadata
    metadata=$(jq -n \
        --arg type "pattern" \
        --arg category "$category" \
        --argjson confidence "$confidence" \
        --argjson source_episodes "$source_episodes" \
        --argjson created_at "$timestamp" \
        --argjson last_confirmed "$timestamp" \
        --argjson confirmation_count 1 \
        '{
            type: $type,
            category: $category,
            confidence: $confidence,
            source_episodes: $source_episodes,
            created_at: $created_at,
            last_confirmed: $last_confirmed,
            confirmation_count: $confirmation_count
        }'
    )
    local metadatas="[$metadata]"

    # Store in ChromaDB
    local collection="${JARVIS_MEMORY_COLLECTION_PATTERNS:-jarvis-patterns}"
    local result
    result=$(mcp_chroma_add_documents "$collection" "$documents" "$ids" "$metadatas" 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _memory_log "ERROR" "Failed to store pattern: $(echo "$result" | jq -r '.error')"
        return 1
    fi

    _memory_log "DEBUG" "Stored pattern $doc_id (category: $category, confidence: $confidence)"
    return 0
}

# =============================================================================
# PROCEDURE STORAGE
# =============================================================================

# Store or update a procedure in procedural memory
# Arguments:
#   $1 - task_type: The type of task this procedure applies to
#   $2 - procedure_content: The procedure text (markdown recommended)
#   $3 - version: Version number (optional, increments if not provided)
# Returns:
#   0 on success, 1 on failure
store_procedure() {
    local task_type="$1"
    local procedure_content="$2"
    local version="${3:-}"

    if ! _memory_enabled; then
        return 0
    fi

    if [[ -z "$task_type" ]]; then
        _memory_log "ERROR" "task_type is required for store_procedure"
        return 1
    fi

    if [[ -z "$procedure_content" ]]; then
        _memory_log "ERROR" "procedure_content is required for store_procedure"
        return 1
    fi

    # Sanitize task_type for use in ID
    local sanitized_type="${task_type//[^a-zA-Z0-9_-]/_}"

    # Use a stable ID for upsert behavior (one procedure per task type)
    local doc_id="procedure-${sanitized_type}"

    # Determine version
    if [[ -z "$version" ]]; then
        # Try to get current version and increment
        local collection="${JARVIS_MEMORY_COLLECTION_PROCEDURES:-jarvis-procedures}"
        local existing
        existing=$(mcp_chroma_get "$collection" "[\"$doc_id\"]" 1 2>/dev/null)

        if echo "$existing" | jq -e '.ids[0] | length > 0' >/dev/null 2>&1; then
            local current_version
            current_version=$(echo "$existing" | jq -r '.metadatas[0].version // 0' 2>/dev/null)
            version=$((current_version + 1))
            _memory_log "DEBUG" "Incrementing procedure version from $current_version to $version"
        else
            version=1
        fi
    fi

    # Escape procedure content for JSON
    local escaped_content
    escaped_content=$(echo "$procedure_content" | jq -Rs '.')

    local documents="[$escaped_content]"
    local ids="[\"$doc_id\"]"

    # Build metadata
    local timestamp
    timestamp=$(date +%s)
    local metadata
    metadata=$(jq -n \
        --arg type "procedure" \
        --arg task_type "$task_type" \
        --argjson version "$version" \
        --argjson effectiveness_score 0.5 \
        --argjson last_updated "$timestamp" \
        --argjson created_at "$timestamp" \
        '{
            type: $type,
            task_type: $task_type,
            version: $version,
            effectiveness_score: $effectiveness_score,
            last_updated: $last_updated,
            created_at: $created_at
        }'
    )
    local metadatas="[$metadata]"

    # Delete existing procedure if present (to update)
    local collection="${JARVIS_MEMORY_COLLECTION_PROCEDURES:-jarvis-procedures}"
    mcp_chroma_delete_documents "$collection" "[\"$doc_id\"]" 2>/dev/null

    # Add new/updated procedure
    local result
    result=$(mcp_chroma_add_documents "$collection" "$documents" "$ids" "$metadatas" 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _memory_log "ERROR" "Failed to store procedure: $(echo "$result" | jq -r '.error')"
        return 1
    fi

    _memory_log "DEBUG" "Stored procedure $doc_id (task_type: $task_type, version: $version)"
    return 0
}

# =============================================================================
# UTILITY FUNCTIONS
# =============================================================================

# Get memory system status
# Returns: JSON with status of all collections
get_memory_status() {
    if ! _memory_enabled; then
        jq -n '{enabled: false, reason: "Self-improvement or semantic memory disabled"}'
        return 0
    fi

    local episodes_collection="${JARVIS_MEMORY_COLLECTION_EPISODES:-jarvis-episodes}"
    local patterns_collection="${JARVIS_MEMORY_COLLECTION_PATTERNS:-jarvis-patterns}"
    local procedures_collection="${JARVIS_MEMORY_COLLECTION_PROCEDURES:-jarvis-procedures}"

    local episodes_count patterns_count procedures_count
    episodes_count=$(mcp_chroma_count "$episodes_collection" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo "0")
    patterns_count=$(mcp_chroma_count "$patterns_collection" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo "0")
    procedures_count=$(mcp_chroma_count "$procedures_collection" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo "0")

    jq -n \
        --argjson enabled true \
        --arg episodes_collection "$episodes_collection" \
        --argjson episodes_count "$episodes_count" \
        --arg patterns_collection "$patterns_collection" \
        --argjson patterns_count "$patterns_count" \
        --arg procedures_collection "$procedures_collection" \
        --argjson procedures_count "$procedures_count" \
        '{
            enabled: $enabled,
            collections: {
                episodes: {
                    name: $episodes_collection,
                    count: $episodes_count
                },
                patterns: {
                    name: $patterns_collection,
                    count: $patterns_count
                },
                procedures: {
                    name: $procedures_collection,
                    count: $procedures_count
                }
            }
        }'
}
