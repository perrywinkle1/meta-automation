#!/bin/bash
#
# memory-retriever.sh - Pre-task context retrieval with combined scoring
#
# Queries ChromaDB collections (episodes, patterns, procedures) and returns
# relevant context for prompt injection. Uses combined scoring based on:
# - Relevance (semantic similarity from ChromaDB)
# - Recency (time decay over 7 days)
# - Importance (from metadata)
#
# Usage: source lib/memory-retriever.sh
#
# Environment Variables:
#   SWARM_FEATURE_MEMORY_RETRIEVAL - Enable/disable (0|1, default: 1)
#   JARVIS_MEMORY_COLLECTION_EPISODES - Episodes collection name
#   JARVIS_MEMORY_COLLECTION_PATTERNS - Patterns collection name
#   JARVIS_MEMORY_COLLECTION_PROCEDURES - Procedures collection name
#
# Functions:
#   retrieve_context - Main entry point for context retrieval
#   rank_memories - Combined scoring algorithm
#   format_context - Output formatter for prompt injection
#

# Get script directory for relative imports
MEMORY_RETRIEVER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source dependencies
if [[ -f "$MEMORY_RETRIEVER_DIR/swarm-features.sh" ]]; then
    # shellcheck source=./swarm-features.sh
    source "$MEMORY_RETRIEVER_DIR/swarm-features.sh"
fi

if [[ -f "$MEMORY_RETRIEVER_DIR/mcp-helpers.sh" ]]; then
    # shellcheck source=./mcp-helpers.sh
    source "$MEMORY_RETRIEVER_DIR/mcp-helpers.sh"
else
    echo "[WARN] mcp-helpers.sh not found, memory retrieval will be disabled" >&2
    SWARM_FEATURE_MEMORY_RETRIEVAL=0
fi

# Configuration with defaults from swarm-features.sh
JARVIS_MEMORY_COLLECTION_EPISODES="${JARVIS_MEMORY_COLLECTION_EPISODES:-jarvis-episodes}"
JARVIS_MEMORY_COLLECTION_PATTERNS="${JARVIS_MEMORY_COLLECTION_PATTERNS:-jarvis-patterns}"
JARVIS_MEMORY_COLLECTION_PROCEDURES="${JARVIS_MEMORY_COLLECTION_PROCEDURES:-jarvis-procedures}"

# Scoring weights (based on ChromaDB cookbook recommendations)
readonly RETRIEVER_WEIGHT_RELEVANCE="${RETRIEVER_WEIGHT_RELEVANCE:-0.5}"
readonly RETRIEVER_WEIGHT_RECENCY="${RETRIEVER_WEIGHT_RECENCY:-0.25}"
readonly RETRIEVER_WEIGHT_IMPORTANCE="${RETRIEVER_WEIGHT_IMPORTANCE:-0.25}"

# Recency decay period in seconds (7 days)
readonly RETRIEVER_RECENCY_DECAY_PERIOD="${RETRIEVER_RECENCY_DECAY_PERIOD:-604800}"

# Debug flag
RETRIEVER_DEBUG="${RETRIEVER_DEBUG:-0}"

# Internal: Log debug messages
_retriever_debug() {
    if [[ "$RETRIEVER_DEBUG" == "1" ]]; then
        echo "[MEMORY-RETRIEVER][DEBUG] $*" >&2
    fi
}

# Internal: Log info messages
_retriever_log() {
    local level="$1"
    shift
    echo "[MEMORY-RETRIEVER][$level] $*" >&2
}

# Internal: Check if memory retrieval is enabled
_retrieval_enabled() {
    [[ "${SWARM_FEATURE_MEMORY_RETRIEVAL:-1}" == "1" ]]
}

# Internal: Escape string for JSON
_json_escape_string() {
    local str="$1"
    echo "$str" | jq -Rs '.'
}

# =============================================================================
# RANKING FUNCTION
# =============================================================================

# Rank memories using combined scoring
# Combined score = 0.5*relevance + 0.25*recency + 0.25*importance
#
# Arguments:
#   $1 - JSON array of memories with documents, metadatas, distances
# Returns:
#   JSON array sorted by combined score (descending)
rank_memories() {
    local memories_json="$1"
    local now
    now=$(date +%s)

    if [[ -z "$memories_json" || "$memories_json" == "null" || "$memories_json" == "{}" ]]; then
        echo "[]"
        return 0
    fi

    # Check if we have valid data structure
    local has_documents
    has_documents=$(echo "$memories_json" | jq -r 'if .documents and .documents[0] then "yes" else "no" end' 2>/dev/null)

    if [[ "$has_documents" != "yes" ]]; then
        _retriever_debug "No documents found in memories JSON"
        echo "[]"
        return 0
    fi

    # Calculate combined scores and sort
    # Relevance: 1 - distance (distance is 0-2 for cosine, lower is better)
    # Recency: exponential decay over RETRIEVER_RECENCY_DECAY_PERIOD
    # Importance: from metadata (default 0.5)
    local ranked
    ranked=$(echo "$memories_json" | jq --argjson now "$now" \
        --argjson decay_period "$RETRIEVER_RECENCY_DECAY_PERIOD" \
        --argjson w_relevance "$RETRIEVER_WEIGHT_RELEVANCE" \
        --argjson w_recency "$RETRIEVER_WEIGHT_RECENCY" \
        --argjson w_importance "$RETRIEVER_WEIGHT_IMPORTANCE" '
        # Extract arrays from first query result
        .documents[0] as $docs |
        .metadatas[0] as $metas |
        .distances[0] as $dists |

        # Map to objects with scores
        [range(0; ($docs | length))] |
        map({
            document: $docs[.],
            metadata: $metas[.],
            distance: ($dists[.] // 1),

            # Calculate relevance score (1 - normalized distance)
            # ChromaDB cosine distance is 0-2, normalize to 0-1
            relevance: (1 - (($dists[.] // 1) / 2)),

            # Calculate recency score with decay
            # Uses last_accessed or timestamp, defaults to 0 (old)
            recency: (
                ($metas[.].last_accessed // $metas[.].timestamp // 0) as $accessed |
                if $accessed == 0 then
                    0
                else
                    # Exponential decay over decay_period
                    (1 - ((($now - $accessed) / $decay_period) | if . < 0 then 0 elif . > 1 then 1 else . end))
                end
            ),

            # Get importance from metadata (default 0.5)
            importance: ($metas[.].importance // $metas[.].confidence // 0.5)
        }) |

        # Calculate combined score
        map(. + {
            combined_score: (
                (.relevance * $w_relevance) +
                (.recency * $w_recency) +
                (.importance * $w_importance)
            )
        }) |

        # Sort by combined score descending
        sort_by(-.combined_score)
    ' 2>/dev/null)

    if [[ -z "$ranked" || "$ranked" == "null" ]]; then
        echo "[]"
        return 0
    fi

    echo "$ranked"
}

# =============================================================================
# QUERY FUNCTIONS
# =============================================================================

# Query episodes collection for successful task executions
# Arguments:
#   $1 - Query text
#   $2 - Limit (optional, default: 10)
# Returns:
#   Raw ChromaDB response
_query_episodes() {
    local query_text="$1"
    local limit="${2:-10}"

    if [[ -z "$query_text" ]]; then
        echo '{"documents": [[]], "metadatas": [[]], "distances": [[]]}'
        return 0
    fi

    local escaped_query
    escaped_query=$(_json_escape_string "$query_text")
    local query_texts="[$escaped_query]"

    _retriever_debug "Querying episodes: $JARVIS_MEMORY_COLLECTION_EPISODES"

    # Query for successful episodes
    # Note: ChromaDB where filter for outcome=success
    local result
    result=$(mcp_chroma_query "$JARVIS_MEMORY_COLLECTION_EPISODES" "$query_texts" "$limit" 2>/dev/null)

    if [[ -z "$result" ]] || echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _retriever_debug "Episodes query failed or returned error"
        echo '{"documents": [[]], "metadatas": [[]], "distances": [[]]}'
        return 0
    fi

    # Filter for successful outcomes in post-processing
    # (ChromaDB MCP may not support complex where clauses)
    local filtered
    filtered=$(echo "$result" | jq '
        if .documents and .documents[0] then
            .documents[0] as $docs |
            .metadatas[0] as $metas |
            .distances[0] as $dists |
            [range(0; ($docs | length)) |
                select($metas[.].outcome == "success" or $metas[.].outcome == null)
            ] as $indices |
            {
                documents: [[$indices[] as $i | $docs[$i]]],
                metadatas: [[$indices[] as $i | $metas[$i]]],
                distances: [[$indices[] as $i | $dists[$i]]]
            }
        else
            {documents: [[]], metadatas: [[]], distances: [[]]}
        end
    ' 2>/dev/null)

    echo "${filtered:-$result}"
}

# Query patterns collection
# Arguments:
#   $1 - Query text
#   $2 - Task type for filtering (optional)
#   $3 - Limit (optional, default: 10)
# Returns:
#   Raw ChromaDB response
_query_patterns() {
    local query_text="$1"
    local task_type="$2"
    local limit="${3:-10}"

    if [[ -z "$query_text" ]]; then
        echo '{"documents": [[]], "metadatas": [[]], "distances": [[]]}'
        return 0
    fi

    local escaped_query
    escaped_query=$(_json_escape_string "$query_text")
    local query_texts="[$escaped_query]"

    _retriever_debug "Querying patterns: $JARVIS_MEMORY_COLLECTION_PATTERNS"

    local result
    result=$(mcp_chroma_query "$JARVIS_MEMORY_COLLECTION_PATTERNS" "$query_texts" "$limit" 2>/dev/null)

    if [[ -z "$result" ]] || echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _retriever_debug "Patterns query failed or returned error"
        echo '{"documents": [[]], "metadatas": [[]], "distances": [[]]}'
        return 0
    fi

    # Filter by task type/category if specified
    if [[ -n "$task_type" && "$task_type" != "general" && "$task_type" != "unknown" ]]; then
        local filtered
        filtered=$(echo "$result" | jq --arg type "$task_type" '
            if .documents and .documents[0] then
                .documents[0] as $docs |
                .metadatas[0] as $metas |
                .distances[0] as $dists |
                [range(0; ($docs | length)) |
                    select($metas[.].category == $type or $metas[.].task_type == $type or $metas[.].category == null)
                ] as $indices |
                if ($indices | length) > 0 then
                    {
                        documents: [[$indices[] as $i | $docs[$i]]],
                        metadatas: [[$indices[] as $i | $metas[$i]]],
                        distances: [[$indices[] as $i | $dists[$i]]]
                    }
                else
                    # Fall back to all results if no type matches
                    .
                end
            else
                {documents: [[]], metadatas: [[]], distances: [[]]}
            end
        ' 2>/dev/null)
        echo "${filtered:-$result}"
    else
        echo "$result"
    fi
}

# Query procedures collection for task-specific procedures
# Arguments:
#   $1 - Task type
# Returns:
#   Raw ChromaDB response
_query_procedures() {
    local task_type="$1"

    if [[ -z "$task_type" || "$task_type" == "unknown" ]]; then
        task_type="general"
    fi

    local escaped_query
    escaped_query=$(_json_escape_string "$task_type")
    local query_texts="[$escaped_query]"

    _retriever_debug "Querying procedures: $JARVIS_MEMORY_COLLECTION_PROCEDURES"

    local result
    result=$(mcp_chroma_query "$JARVIS_MEMORY_COLLECTION_PROCEDURES" "$query_texts" 1 2>/dev/null)

    if [[ -z "$result" ]] || echo "$result" | jq -e '.error' >/dev/null 2>&1; then
        _retriever_debug "Procedures query failed or returned error"
        echo '{"documents": [[]], "metadatas": [[]], "distances": [[]]}'
        return 0
    fi

    echo "$result"
}

# =============================================================================
# CONTEXT FORMATTER
# =============================================================================

# Format retrieved context for prompt injection
# Arguments:
#   $1 - Ranked episodes JSON array
#   $2 - Ranked patterns JSON array
#   $3 - Procedures query result
#   $4 - Limit per section (optional, default: 5)
# Returns:
#   Formatted markdown string
format_context() {
    local episodes="$1"
    local patterns="$2"
    local procedures="$3"
    local limit="${4:-5}"

    local output=""

    # Format episodes section
    local episode_count
    episode_count=$(echo "$episodes" | jq 'length // 0' 2>/dev/null)

    if [[ "$episode_count" -gt 0 ]]; then
        output+="## Relevant Past Experiences\n\n"

        local episode_items
        episode_items=$(echo "$episodes" | jq -r --argjson limit "$limit" '
            .[0:$limit] | .[] |
            "- " +
            (if .metadata.task_type then "[" + .metadata.task_type + "] " else "" end) +
            (.document | split("\n")[0] | .[0:200]) +
            (if (.combined_score // 0) > 0 then " (score: " + ((.combined_score * 100) | floor | tostring) + "%)" else "" end)
        ' 2>/dev/null)

        if [[ -n "$episode_items" ]]; then
            output+="$episode_items\n"
        fi
        output+="\n"
    fi

    # Format patterns section
    local pattern_count
    pattern_count=$(echo "$patterns" | jq 'length // 0' 2>/dev/null)

    if [[ "$pattern_count" -gt 0 ]]; then
        output+="## Learned Patterns\n\n"

        local pattern_items
        pattern_items=$(echo "$patterns" | jq -r --argjson limit "$limit" '
            .[0:$limit] | .[] |
            "- " +
            (if .metadata.category then "[" + .metadata.category + "] " else "" end) +
            (.document | .[0:300]) +
            (if (.metadata.confidence // 0) > 0 then " (confidence: " + ((.metadata.confidence * 100) | floor | tostring) + "%)" else "" end)
        ' 2>/dev/null)

        if [[ -n "$pattern_items" ]]; then
            output+="$pattern_items\n"
        fi
        output+="\n"
    fi

    # Format procedures section
    local procedure_doc
    procedure_doc=$(echo "$procedures" | jq -r '.documents[0][0] // empty' 2>/dev/null)

    if [[ -n "$procedure_doc" && "$procedure_doc" != "null" ]]; then
        output+="## Recommended Procedure\n\n"
        output+="$procedure_doc\n"
    fi

    # Return output or empty string
    if [[ -n "$output" ]]; then
        echo -e "$output"
    else
        echo ""
    fi
}

# =============================================================================
# MAIN RETRIEVAL FUNCTION
# =============================================================================

# Retrieve context for a task
# Main entry point - queries all collections and returns formatted context
#
# Arguments:
#   $1 - Task prompt (required)
#   $2 - Task type (optional, default: "general")
#   $3 - Limit per section (optional, default: 5)
# Returns:
#   Formatted markdown context for prompt injection, or empty string if disabled
retrieve_context() {
    local task_prompt="$1"
    local task_type="${2:-general}"
    local limit="${3:-5}"

    # Check feature flag
    if ! _retrieval_enabled; then
        _retriever_debug "Memory retrieval disabled via feature flag"
        echo ""
        return 0
    fi

    # Validate input
    if [[ -z "$task_prompt" ]]; then
        _retriever_debug "No task prompt provided"
        echo ""
        return 0
    fi

    _retriever_debug "Retrieving context for task type: $task_type"
    _retriever_debug "Prompt preview: ${task_prompt:0:100}..."

    # Query all collections in parallel (using subshells)
    local episodes_raw patterns_raw procedures_raw

    # Query episodes (successful only)
    episodes_raw=$(_query_episodes "$task_prompt" "$((limit * 2))")

    # Query patterns (filtered by task type)
    patterns_raw=$(_query_patterns "$task_prompt" "$task_type" "$((limit * 2))")

    # Query procedures (for this task type)
    procedures_raw=$(_query_procedures "$task_type")

    # Check if all collections returned empty
    local total_docs=0
    total_docs=$(($(echo "$episodes_raw" | jq '.documents[0] | length // 0' 2>/dev/null) + \
                  $(echo "$patterns_raw" | jq '.documents[0] | length // 0' 2>/dev/null) + \
                  $(echo "$procedures_raw" | jq '.documents[0] | length // 0' 2>/dev/null)))

    if [[ "$total_docs" -eq 0 ]]; then
        _retriever_debug "No documents found in any collection"
        echo ""
        return 0
    fi

    # Rank memories using combined scoring
    local ranked_episodes ranked_patterns

    ranked_episodes=$(rank_memories "$episodes_raw")
    ranked_patterns=$(rank_memories "$patterns_raw")

    _retriever_debug "Ranked episodes: $(echo "$ranked_episodes" | jq 'length // 0')"
    _retriever_debug "Ranked patterns: $(echo "$ranked_patterns" | jq 'length // 0')"

    # Format context for prompt injection
    local formatted_context
    formatted_context=$(format_context "$ranked_episodes" "$ranked_patterns" "$procedures_raw" "$limit")

    echo "$formatted_context"
}

# =============================================================================
# UTILITY FUNCTIONS
# =============================================================================

# Get memory retrieval statistics
# Returns: JSON with retrieval status and stats
get_retrieval_stats() {
    local stats='{}'

    stats=$(jq -n \
        --argjson enabled "$(_retrieval_enabled && echo "true" || echo "false")" \
        --arg episodes_collection "$JARVIS_MEMORY_COLLECTION_EPISODES" \
        --arg patterns_collection "$JARVIS_MEMORY_COLLECTION_PATTERNS" \
        --arg procedures_collection "$JARVIS_MEMORY_COLLECTION_PROCEDURES" \
        --argjson w_relevance "$RETRIEVER_WEIGHT_RELEVANCE" \
        --argjson w_recency "$RETRIEVER_WEIGHT_RECENCY" \
        --argjson w_importance "$RETRIEVER_WEIGHT_IMPORTANCE" \
        '{
            enabled: $enabled,
            collections: {
                episodes: $episodes_collection,
                patterns: $patterns_collection,
                procedures: $procedures_collection
            },
            scoring_weights: {
                relevance: $w_relevance,
                recency: $w_recency,
                importance: $w_importance
            }
        }'
    )

    echo "$stats"
}

# Test retrieval connectivity
# Returns: 0 if all collections are accessible, 1 otherwise
test_retrieval_connectivity() {
    if ! _retrieval_enabled; then
        echo "disabled"
        return 1
    fi

    local success=0

    # Test each collection
    for collection in "$JARVIS_MEMORY_COLLECTION_EPISODES" \
                      "$JARVIS_MEMORY_COLLECTION_PATTERNS" \
                      "$JARVIS_MEMORY_COLLECTION_PROCEDURES"; do
        local result
        result=$(mcp_chroma_get_collection "$collection" 2>/dev/null)

        if echo "$result" | jq -e '.error' >/dev/null 2>&1; then
            _retriever_log "WARN" "Collection not accessible: $collection"
            success=1
        fi
    done

    if [[ "$success" -eq 0 ]]; then
        echo "operational"
    else
        echo "partial"
    fi

    return "$success"
}

# =============================================================================
# EXPORTS
# =============================================================================

# Export main function for use by other scripts
export -f retrieve_context
export -f rank_memories
export -f format_context
export -f get_retrieval_stats
export -f test_retrieval_connectivity
