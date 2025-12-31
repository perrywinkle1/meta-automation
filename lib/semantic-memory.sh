#!/bin/bash
#
# semantic-memory.sh - Semantic memory layer using ChromaDB
#
# Provides semantic search for patterns and learnings across sessions.
# Uses ChromaDB via MCP for vector storage and similarity search.
# Enables cross-session learning by storing and retrieving patterns
# based on semantic similarity rather than exact type matching.
#
# Usage: source lib/semantic-memory.sh
#
# Environment Variables:
#   SWARM_FEATURE_SEMANTIC_MEMORY - Enable/disable (0|1, default: 0)
#   SWARM_MEMORY_COLLECTION - ChromaDB collection name (default: jarvis-patterns)
#   SEMANTIC_MEMORY_QUERY_LIMIT - Default query limit (default: 10)
#
# Functions:
#   init_semantic_memory - Ensure collection exists
#   store_pattern_embedding - Store a pattern with embeddings
#   query_similar_patterns - Find similar patterns via semantic search
#   get_relevant_patterns - Get patterns formatted for prompt injection
#   store_learning - Store a learning/insight from task execution
#   query_learnings - Query learnings by context
#   cleanup_old_patterns - Remove old patterns (maintenance)
#   get_memory_stats - Get memory statistics
#

# Get script directory for relative imports
SEMANTIC_MEMORY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source MCP helpers if available
if [[ -f "$SEMANTIC_MEMORY_DIR/mcp-helpers.sh" ]]; then
    # shellcheck source=./mcp-helpers.sh
    source "$SEMANTIC_MEMORY_DIR/mcp-helpers.sh"
else
    echo "[WARN] mcp-helpers.sh not found, semantic memory will be disabled" >&2
    SWARM_FEATURE_SEMANTIC_MEMORY=0
fi

# Configuration
SWARM_MEMORY_COLLECTION="${SWARM_MEMORY_COLLECTION:-jarvis-patterns}"
SEMANTIC_MEMORY_ENABLED="${SWARM_FEATURE_SEMANTIC_MEMORY:-0}"
SEMANTIC_MEMORY_QUERY_LIMIT="${SEMANTIC_MEMORY_QUERY_LIMIT:-10}"

# Pattern types for categorization
readonly PATTERN_TYPE_ERROR_FIX="error_fix"
readonly PATTERN_TYPE_APPROACH="approach"
readonly PATTERN_TYPE_LEARNING="learning"
readonly PATTERN_TYPE_OPTIMIZATION="optimization"
readonly PATTERN_TYPE_WORKAROUND="workaround"

# Internal: Check if semantic memory is enabled
_semantic_memory_enabled() {
    [[ "$SEMANTIC_MEMORY_ENABLED" == "1" ]]
}

# Internal: Log messages with semantic memory prefix
_sm_log() {
    local level="$1"
    shift
    echo "[SEMANTIC-MEMORY][$level] $*" >&2
}

# Internal: Generate a unique document ID
_generate_doc_id() {
    local prefix="$1"
    local session="${2:-unknown}"
    local task="${3:-unknown}"

    # Create a unique ID with timestamp and random component
    echo "${prefix}-${session}-${task}-$(date +%s)-${RANDOM}"
}

# Initialize semantic memory collection
# Creates the collection if it doesn't exist
# Returns: 0 on success, 1 if disabled or failed
init_semantic_memory() {
    if ! _semantic_memory_enabled; then
        return 0
    fi

    local metadata
    metadata=$(cat <<EOF
{
    "description": "Jarvis swarm pattern memory",
    "version": "1.0",
    "created": $(date +%s),
    "purpose": "Cross-session learning and pattern matching"
}
EOF
)

    local result
    result=$(mcp_chroma_create_collection "$SWARM_MEMORY_COLLECTION" "$metadata" 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _sm_log "WARN" "Failed to initialize collection: $(echo "$result" | jq -r '.error')"
        return 1
    fi

    _sm_log "INFO" "Semantic memory initialized: $SWARM_MEMORY_COLLECTION"
    return 0
}

# Store a pattern with embeddings
# ChromaDB will automatically generate embeddings from the content
# Arguments:
#   $1 - Pattern type (error_fix, approach, learning, optimization, workaround)
#   $2 - Pattern content (the actual pattern text)
#   $3 - Source task ID (optional)
#   $4 - Session ID (optional)
#   $5 - Additional metadata JSON (optional)
# Returns: 0 on success, 1 on failure
store_pattern_embedding() {
    local pattern_type="$1"
    local pattern_content="$2"
    local source_task="${3:-unknown}"
    local session="${4:-unknown}"
    local extra_metadata="${5:-{}}"

    if ! _semantic_memory_enabled; then
        return 0
    fi

    if [[ -z "$pattern_content" ]]; then
        _sm_log "ERROR" "Pattern content is required"
        return 1
    fi

    # Generate unique ID
    local doc_id
    doc_id=$(_generate_doc_id "pattern" "$session" "$source_task")

    # Escape content for JSON
    local escaped_content
    escaped_content=$(echo "$pattern_content" | jq -Rs '.')

    # Build documents array
    local documents="[$escaped_content]"
    local ids="[\"$doc_id\"]"

    # Build metadata with timestamp and type
    local metadata
    metadata=$(jq -n \
        --arg type "$pattern_type" \
        --arg task "$source_task" \
        --arg session "$session" \
        --argjson timestamp "$(date +%s)" \
        --argjson extra "$extra_metadata" \
        '{type: $type, task: $task, session: $session, timestamp: $timestamp} + $extra'
    )
    local metadatas="[$metadata]"

    # Store in ChromaDB
    local result
    result=$(mcp_chroma_add_documents "$SWARM_MEMORY_COLLECTION" "$documents" "$ids" "$metadatas" 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _sm_log "ERROR" "Failed to store pattern: $(echo "$result" | jq -r '.error')"
        return 1
    fi

    _sm_log "DEBUG" "Stored pattern $doc_id (type: $pattern_type)"
    return 0
}

# Query for similar patterns using semantic search
# Arguments:
#   $1 - Query text (required)
#   $2 - Maximum results (optional, default: SEMANTIC_MEMORY_QUERY_LIMIT)
#   $3 - Pattern type filter (optional)
# Returns: JSON with matching patterns
query_similar_patterns() {
    local query="$1"
    local limit="${2:-$SEMANTIC_MEMORY_QUERY_LIMIT}"
    local type_filter="$3"

    if ! _semantic_memory_enabled; then
        echo '{"documents": [[]], "metadatas": [[]], "distances": [[]], "disabled": true}'
        return 0
    fi

    if [[ -z "$query" ]]; then
        echo '{"error": "Query text required"}'
        return 1
    fi

    # Escape query for JSON
    local escaped_query
    escaped_query=$(echo "$query" | jq -Rs '.')
    local query_texts="[$escaped_query]"

    # Query ChromaDB
    local result
    result=$(mcp_chroma_query "$SWARM_MEMORY_COLLECTION" "$query_texts" "$limit")

    # Check for errors
    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _sm_log "WARN" "Query failed: $(echo "$result" | jq -r '.error')"
        echo '{"documents": [[]], "metadatas": [[]], "distances": [[]], "error": true}'
        return 1
    fi

    # If type filter is specified, filter results
    if [[ -n "$type_filter" ]]; then
        result=$(echo "$result" | jq --arg type "$type_filter" '
            if .documents and .documents[0] then
                .documents[0] as $docs |
                .metadatas[0] as $metas |
                .distances[0] as $dists |
                [range(0; ($docs | length)) | select($metas[.].type == $type)] as $indices |
                {
                    documents: [[$indices[] as $i | $docs[$i]]],
                    metadatas: [[$indices[] as $i | $metas[$i]]],
                    distances: [[$indices[] as $i | $dists[$i]]]
                }
            else
                .
            end
        ')
    fi

    echo "$result"
}

# Get patterns relevant to a task prompt (formatted for prompt injection)
# Returns formatted text suitable for including in agent prompts
# Arguments:
#   $1 - Task prompt/description (required)
#   $2 - Task type (optional, for context)
#   $3 - Maximum patterns to return (optional, default: 5)
# Returns: Formatted text with relevant patterns
get_relevant_patterns() {
    local task_prompt="$1"
    local task_type="${2:-unknown}"
    local max_patterns="${3:-5}"

    if ! _semantic_memory_enabled; then
        echo "Semantic memory disabled"
        return 0
    fi

    if [[ -z "$task_prompt" ]]; then
        echo "No task prompt provided"
        return 0
    fi

    # Query for similar patterns
    local results
    results=$(query_similar_patterns "$task_prompt" "$max_patterns")

    # Check if we got valid results
    if [[ -z "$results" || "$results" == "{}" || "$results" == "null" ]]; then
        echo "No relevant patterns found"
        return 0
    fi

    # Check for error or disabled state
    if echo "$results" | jq -e '.error // .disabled' >/dev/null 2>&1; then
        echo "No relevant patterns available"
        return 0
    fi

    # Check if documents array is empty
    local doc_count
    doc_count=$(echo "$results" | jq -r '.documents[0] | length // 0' 2>/dev/null)
    if [[ "$doc_count" -eq 0 ]]; then
        echo "No relevant patterns found"
        return 0
    fi

    # Format results for prompt injection
    local formatted
    formatted=$(echo "$results" | jq -r '
        if .documents and .documents[0] and (.documents[0] | length) > 0 then
            .documents[0] as $docs |
            .metadatas[0] as $metas |
            .distances[0] as $dists |
            [range(0; ($docs | length)) |
                {
                    type: ($metas[.].type // "unknown"),
                    content: ($docs[.] // ""),
                    relevance: (1 - (($dists[.] // 1) | tonumber))
                }
            ] |
            sort_by(-.relevance) |
            .[] |
            "- [" + .type + "] (relevance: " + (.relevance * 100 | floor | tostring) + "%) " + .content
        else
            "No patterns found"
        end
    ' 2>/dev/null)

    if [[ -z "$formatted" || "$formatted" == "null" ]]; then
        echo "No relevant patterns found"
    else
        echo "$formatted"
    fi
}

# Store a learning/insight from task execution
# Convenience function for storing learnings
# Arguments:
#   $1 - Learning content (required)
#   $2 - Context/task description (required)
#   $3 - Session ID (optional)
#   $4 - Success indicator (optional, default: true)
# Returns: 0 on success, 1 on failure
store_learning() {
    local learning="$1"
    local context="$2"
    local session="${3:-unknown}"
    local success="${4:-true}"

    if [[ -z "$learning" || -z "$context" ]]; then
        return 1
    fi

    local extra_metadata
    extra_metadata=$(jq -n \
        --arg context "$context" \
        --argjson success "$success" \
        '{context: $context, success: $success}'
    )

    store_pattern_embedding "$PATTERN_TYPE_LEARNING" "$learning" "learning" "$session" "$extra_metadata"
}

# Query learnings by context
# Arguments:
#   $1 - Context query (required)
#   $2 - Limit (optional, default: 5)
# Returns: JSON with relevant learnings
query_learnings() {
    local context="$1"
    local limit="${2:-5}"

    query_similar_patterns "$context" "$limit" "$PATTERN_TYPE_LEARNING"
}

# Store an error fix pattern
# Convenience function for storing error fixes
# Arguments:
#   $1 - Error description (required)
#   $2 - Fix description (required)
#   $3 - Task ID (optional)
#   $4 - Session ID (optional)
# Returns: 0 on success, 1 on failure
store_error_fix() {
    local error_desc="$1"
    local fix_desc="$2"
    local task_id="${3:-unknown}"
    local session="${4:-unknown}"

    if [[ -z "$error_desc" || -z "$fix_desc" ]]; then
        return 1
    fi

    local content="Error: $error_desc | Fix: $fix_desc"
    local extra_metadata
    extra_metadata=$(jq -n \
        --arg error "$error_desc" \
        --arg fix "$fix_desc" \
        '{error_description: $error, fix_description: $fix}'
    )

    store_pattern_embedding "$PATTERN_TYPE_ERROR_FIX" "$content" "$task_id" "$session" "$extra_metadata"
}

# Cleanup old patterns (for maintenance)
# Arguments:
#   $1 - Maximum age in days (optional, default: 90)
# Returns: Number of patterns deleted
cleanup_old_patterns() {
    local max_age_days="${1:-90}"

    if ! _semantic_memory_enabled; then
        echo "0"
        return 0
    fi

    local cutoff_timestamp=$(($(date +%s) - (max_age_days * 86400)))

    # Get all patterns
    local all_patterns
    all_patterns=$(mcp_chroma_get "$SWARM_MEMORY_COLLECTION" "" 1000)

    # Check for valid response
    if echo "$all_patterns" | jq -e '.error' >/dev/null 2>&1; then
        _sm_log "WARN" "Failed to get patterns for cleanup"
        echo "0"
        return 1
    fi

    # Extract IDs of old patterns
    local old_ids
    old_ids=$(echo "$all_patterns" | jq -c --argjson cutoff "$cutoff_timestamp" '
        if .ids and .metadatas then
            .ids as $ids |
            .metadatas as $metas |
            [range(0; ($ids | length)) |
                select(($metas[.].timestamp // 0) < $cutoff) |
                $ids[.]
            ]
        else
            []
        end
    ' 2>/dev/null)

    if [[ -z "$old_ids" || "$old_ids" == "[]" || "$old_ids" == "null" ]]; then
        echo "0"
        return 0
    fi

    local count
    count=$(echo "$old_ids" | jq 'length')

    # Delete old patterns
    local result
    result=$(mcp_chroma_delete_documents "$SWARM_MEMORY_COLLECTION" "$old_ids")

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _sm_log "WARN" "Failed to delete old patterns"
        echo "0"
        return 1
    fi

    _sm_log "INFO" "Cleaned up $count old patterns (older than $max_age_days days)"
    echo "$count"
}

# Get memory statistics
# Returns: JSON with memory statistics
get_memory_stats() {
    if ! _semantic_memory_enabled; then
        jq -n '{enabled: false, reason: "SWARM_FEATURE_SEMANTIC_MEMORY not set to 1"}'
        return 0
    fi

    # Get document count
    local count_result
    count_result=$(mcp_chroma_count "$SWARM_MEMORY_COLLECTION" 2>/dev/null)

    local count=0
    if ! echo "$count_result" | jq -e '.error' >/dev/null 2>&1; then
        count=$(echo "$count_result" | jq -r '.count // 0' 2>/dev/null || echo "0")
    fi

    # Get collection info
    local collection_info
    collection_info=$(mcp_chroma_get_collection "$SWARM_MEMORY_COLLECTION" 2>/dev/null)

    # Build stats response
    jq -n \
        --argjson enabled true \
        --arg collection "$SWARM_MEMORY_COLLECTION" \
        --argjson count "$count" \
        --argjson query_limit "$SEMANTIC_MEMORY_QUERY_LIMIT" \
        '{
            enabled: $enabled,
            collection: $collection,
            document_count: $count,
            default_query_limit: $query_limit
        }'
}

# Check if semantic memory is operational
# Returns: 0 if operational, 1 if not
check_semantic_memory() {
    if ! _semantic_memory_enabled; then
        echo "disabled"
        return 1
    fi

    # Try to get collection info as a health check
    local result
    result=$(mcp_chroma_get_collection "$SWARM_MEMORY_COLLECTION" 2>/dev/null)

    if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        echo "error"
        return 1
    fi

    echo "operational"
    return 0
}
