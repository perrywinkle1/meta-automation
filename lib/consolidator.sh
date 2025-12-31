#!/bin/bash
#
# consolidator.sh - Memory consolidation system for Jarvis
#
# Periodically summarizes episodic memory into semantic patterns.
# Based on LangMem consolidation patterns and Reflexion architecture.
#
# Usage: source lib/consolidator.sh
#
# Environment Variables:
#   SWARM_FEATURE_CONSOLIDATION - Enable/disable (0|1, default: 1)
#   SWARM_FEATURE_SELF_IMPROVEMENT - Master switch (0|1, default: 1)
#   JARVIS_MEMORY_COLLECTION_EPISODES - Episodes collection name
#   JARVIS_MEMORY_COLLECTION_PATTERNS - Patterns collection name
#   JARVIS_CONSOLIDATION_THRESHOLD - Min episodes before consolidation (default: 10)
#
# Functions:
#   consolidate_memories - Main consolidation entry point
#   consolidate_task_type - Consolidate episodes for a specific task type
#

# Get script directory for relative imports
CONSOLIDATOR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source dependencies
if [[ -f "$CONSOLIDATOR_DIR/swarm-features.sh" ]]; then
    source "$CONSOLIDATOR_DIR/swarm-features.sh"
fi

if [[ -f "$CONSOLIDATOR_DIR/mcp-helpers.sh" ]]; then
    source "$CONSOLIDATOR_DIR/mcp-helpers.sh"
fi

if [[ -f "$CONSOLIDATOR_DIR/logging.sh" ]]; then
    source "$CONSOLIDATOR_DIR/logging.sh"
fi

# Configuration with defaults
JARVIS_MEMORY_COLLECTION_EPISODES="${JARVIS_MEMORY_COLLECTION_EPISODES:-jarvis-episodes}"
JARVIS_MEMORY_COLLECTION_PATTERNS="${JARVIS_MEMORY_COLLECTION_PATTERNS:-jarvis-patterns}"
JARVIS_CONSOLIDATION_THRESHOLD="${JARVIS_CONSOLIDATION_THRESHOLD:-10}"

# Internal: Check if consolidation is enabled
_consolidation_enabled() {
    if [[ "${SWARM_FEATURE_SELF_IMPROVEMENT:-1}" != "1" ]]; then
        return 1
    fi
    if [[ "${SWARM_FEATURE_CONSOLIDATION:-1}" != "1" ]]; then
        return 1
    fi
    return 0
}

# Internal: Log with consolidator prefix
_consolidator_log() {
    local level="$1"
    shift
    echo "[CONSOLIDATOR][$level] $*" >&2
}

# Call Claude for pattern extraction
# Arguments:
#   $1 - Prompt for Claude
# Returns:
#   Claude's response
call_claude() {
    local prompt="$1"
    local result

    # Try claude CLI with --print
    if command -v claude &>/dev/null; then
        result=$(echo "$prompt" | timeout 120 claude --print 2>/dev/null)
        if [[ $? -eq 0 && -n "$result" ]]; then
            echo "$result"
            return 0
        fi
    fi

    _consolidator_log "ERROR" "Failed to call Claude for pattern extraction"
    return 1
}

# Consolidate unconsolidated episodic memories into semantic patterns
# Arguments:
#   $1 - Session filter (optional, 'all' for all sessions)
#   $2 - Minimum episodes threshold (optional, default: JARVIS_CONSOLIDATION_THRESHOLD)
# Returns:
#   0 on success, 1 on error
consolidate_memories() {
    local session="${1:-all}"
    local threshold="${2:-$JARVIS_CONSOLIDATION_THRESHOLD}"

    # Feature flag check
    if ! _consolidation_enabled; then
        _consolidator_log "INFO" "Consolidation disabled by feature flags"
        return 0
    fi

    _consolidator_log "INFO" "Starting memory consolidation (session: $session, threshold: $threshold)"

    # Get unconsolidated episodes from jarvis-episodes
    local episodes
    episodes=$(mcp_chroma_get "$JARVIS_MEMORY_COLLECTION_EPISODES" "" 100 2>/dev/null)

    # Check for errors
    if echo "$episodes" | jq -e '.error' >/dev/null 2>&1; then
        _consolidator_log "ERROR" "Failed to fetch episodes: $(echo "$episodes" | jq -r '.error')"
        return 1
    fi

    # Filter to unconsolidated episodes only
    local unconsolidated
    unconsolidated=$(echo "$episodes" | jq '
        if .ids and .documents and .metadatas then
            .ids as $ids |
            .documents as $docs |
            .metadatas as $metas |
            [range(0; ($ids | length)) |
                select(($metas[.].consolidated // false) != true)
            ] as $indices |
            {
                ids: [$indices[] as $i | $ids[$i]],
                documents: [$indices[] as $i | $docs[$i]],
                metadatas: [$indices[] as $i | $metas[$i]]
            }
        else
            {ids: [], documents: [], metadatas: []}
        end
    ')

    local count
    count=$(echo "$unconsolidated" | jq '.ids | length')

    if [[ "$count" -lt "$threshold" ]]; then
        _consolidator_log "INFO" "Only $count unconsolidated episodes (threshold: $threshold), skipping"
        return 0
    fi

    _consolidator_log "INFO" "Found $count unconsolidated episodes, starting consolidation"

    # Group episodes by task_type
    local task_types
    task_types=$(echo "$unconsolidated" | jq -r '.metadatas | map(.task_type // "unknown") | unique | .[]')

    local consolidated_count=0
    local episode_ids_to_mark=()

    # Process each task type
    while IFS= read -r task_type; do
        [[ -z "$task_type" ]] && continue

        # Filter episodes for this task type
        local type_episodes
        type_episodes=$(echo "$unconsolidated" | jq --arg type "$task_type" '
            .ids as $ids |
            .documents as $docs |
            .metadatas as $metas |
            [range(0; ($ids | length)) |
                select(($metas[.].task_type // "unknown") == $type)
            ] as $indices |
            {
                ids: [$indices[] as $i | $ids[$i]],
                documents: [$indices[] as $i | $docs[$i]],
                metadatas: [$indices[] as $i | $metas[$i]]
            }
        ')

        local type_count
        type_count=$(echo "$type_episodes" | jq '.ids | length')

        # Need at least 3 episodes to extract patterns
        if [[ "$type_count" -ge 3 ]]; then
            _consolidator_log "INFO" "Consolidating $type_count episodes for task type: $task_type"

            if consolidate_task_type "$task_type" "$type_episodes"; then
                consolidated_count=$((consolidated_count + type_count))

                # Collect episode IDs to mark as consolidated
                local ids
                ids=$(echo "$type_episodes" | jq -r '.ids[]')
                while IFS= read -r id; do
                    [[ -n "$id" ]] && episode_ids_to_mark+=("$id")
                done <<< "$ids"
            fi
        else
            _consolidator_log "DEBUG" "Skipping task type '$task_type': only $type_count episodes (need 3+)"
        fi
    done <<< "$task_types"

    # Mark episodes as consolidated
    if [[ ${#episode_ids_to_mark[@]} -gt 0 ]]; then
        _consolidator_log "INFO" "Marking ${#episode_ids_to_mark[@]} episodes as consolidated"

        for id in "${episode_ids_to_mark[@]}"; do
            local metadata='[{"consolidated": true, "consolidated_at": '"$(date +%s)"'}]'
            mcp_chroma_update_documents "$JARVIS_MEMORY_COLLECTION_EPISODES" "[\"$id\"]" "" "$metadata" >/dev/null 2>&1
        done
    fi

    _consolidator_log "INFO" "Consolidation complete: processed $consolidated_count episodes"
    return 0
}

# Consolidate episodes for a specific task type
# Arguments:
#   $1 - Task type (required)
#   $2 - Episodes JSON (required, from consolidate_memories)
# Returns:
#   0 on success, 1 on error
consolidate_task_type() {
    local task_type="$1"
    local episodes="$2"

    if [[ -z "$task_type" || -z "$episodes" ]]; then
        _consolidator_log "ERROR" "Task type and episodes required"
        return 1
    fi

    # Feature flag check
    if ! _consolidation_enabled; then
        return 0
    fi

    local count
    count=$(echo "$episodes" | jq '.documents | length')

    # Extract episode content for Claude
    local episode_content
    episode_content=$(echo "$episodes" | jq -r '.documents | .[]' 2>/dev/null | head -20)

    if [[ -z "$episode_content" ]]; then
        _consolidator_log "WARN" "No episode content to consolidate"
        return 1
    fi

    # Use Claude to extract patterns
    local consolidation_prompt
    consolidation_prompt="You are analyzing $count task executions of type '$task_type'.

## Episodes
$episode_content

## Your Task
Extract generalizable patterns that appeared across multiple episodes:
1. What approaches consistently worked?
2. What anti-patterns should be avoided?
3. What's the most effective procedure?

Output ONLY a valid JSON array (no markdown, no explanation):
[
  {
    \"pattern\": \"Always X when doing Y because Z\",
    \"confidence\": 0.X,
    \"category\": \"$task_type\"
  }
]

Rules:
- confidence should be higher (0.7-0.9) if seen in more episodes
- Each pattern should be a single actionable insight
- Return 1-5 patterns maximum
- Return valid JSON only"

    local patterns_json
    patterns_json=$(call_claude "$consolidation_prompt")

    if [[ $? -ne 0 || -z "$patterns_json" ]]; then
        _consolidator_log "ERROR" "Failed to extract patterns for task type: $task_type"
        return 1
    fi

    # Try to extract JSON array from response (Claude might add extra text)
    local extracted_json
    extracted_json=$(echo "$patterns_json" | grep -o '\[.*\]' | head -1)

    if [[ -z "$extracted_json" ]]; then
        _consolidator_log "WARN" "Could not extract JSON from Claude response"
        return 1
    fi

    # Validate JSON
    if ! echo "$extracted_json" | jq -e '.' >/dev/null 2>&1; then
        _consolidator_log "WARN" "Invalid JSON from Claude for task type: $task_type"
        return 1
    fi

    # Process each pattern
    local patterns_added=0
    local patterns_boosted=0

    echo "$extracted_json" | jq -c '.[]' 2>/dev/null | while read -r pattern; do
        local content
        content=$(echo "$pattern" | jq -r '.pattern // empty')

        if [[ -z "$content" ]]; then
            continue
        fi

        local confidence
        confidence=$(echo "$pattern" | jq -r '.confidence // 0.7')

        local category
        category=$(echo "$pattern" | jq -r '.category // "'"$task_type"'"')

        # Check for duplicate patterns (distance < 0.15)
        local existing
        existing=$(mcp_chroma_query "$JARVIS_MEMORY_COLLECTION_PATTERNS" "[$(echo "$content" | jq -Rs .)]" 1)

        local distance=1.0
        if echo "$existing" | jq -e '.distances[0][0]' >/dev/null 2>&1; then
            distance=$(echo "$existing" | jq -r '.distances[0][0] // 1')
        fi

        # Use awk for floating point comparison (bc may not be available)
        local is_duplicate
        is_duplicate=$(awk -v d="$distance" 'BEGIN { print (d < 0.15) ? "1" : "0" }')

        if [[ "$is_duplicate" == "1" ]]; then
            # Similar pattern exists - boost confidence
            local existing_id
            existing_id=$(echo "$existing" | jq -r '.ids[0][0] // empty')

            if [[ -n "$existing_id" ]]; then
                local existing_conf
                existing_conf=$(echo "$existing" | jq -r '.metadatas[0][0].confidence // 0.5')

                # Boost confidence by 0.05, cap at 0.95
                local new_conf
                new_conf=$(awk -v c="$existing_conf" 'BEGIN {
                    nc = c + 0.05
                    if (nc > 0.95) nc = 0.95
                    printf "%.2f", nc
                }')

                local existing_count
                existing_count=$(echo "$existing" | jq -r '.metadatas[0][0].confirmation_count // 0')
                local new_count=$((existing_count + 1))

                local updated_metadata="[{\"confidence\": $new_conf, \"last_confirmed\": $(date +%s), \"confirmation_count\": $new_count}]"

                mcp_chroma_update_documents "$JARVIS_MEMORY_COLLECTION_PATTERNS" "[\"$existing_id\"]" "" "$updated_metadata" >/dev/null 2>&1

                _consolidator_log "DEBUG" "Boosted pattern confidence: $existing_id ($existing_conf -> $new_conf)"
                patterns_boosted=$((patterns_boosted + 1))
            fi
        else
            # New pattern - add it
            local id
            id="pattern-$(echo "$content" | md5sum 2>/dev/null | cut -c1-12 || echo "$(date +%s)-$RANDOM")"

            local metadata
            metadata=$(jq -n \
                --arg type "pattern" \
                --arg category "$category" \
                --argjson confidence "$confidence" \
                --argjson created_at "$(date +%s)" \
                --argjson confirmation_count 1 \
                '{
                    type: $type,
                    category: $category,
                    confidence: $confidence,
                    created_at: $created_at,
                    last_confirmed: $created_at,
                    confirmation_count: $confirmation_count
                }')

            local escaped_content
            escaped_content=$(echo "$content" | jq -Rs '.')

            mcp_chroma_add_documents "$JARVIS_MEMORY_COLLECTION_PATTERNS" "[$escaped_content]" "[\"$id\"]" "[$metadata]" >/dev/null 2>&1

            _consolidator_log "DEBUG" "Added new pattern: $id (confidence: $confidence)"
            patterns_added=$((patterns_added + 1))
        fi
    done

    _consolidator_log "INFO" "Task type '$task_type': added $patterns_added patterns, boosted $patterns_boosted"
    return 0
}

# Get consolidation statistics
# Returns: JSON with statistics
get_consolidation_stats() {
    if ! _consolidation_enabled; then
        echo '{"enabled": false}'
        return 0
    fi

    # Count episodes
    local episodes_result
    episodes_result=$(mcp_chroma_count "$JARVIS_MEMORY_COLLECTION_EPISODES" 2>/dev/null)
    local episode_count
    episode_count=$(echo "$episodes_result" | jq -r '.count // 0' 2>/dev/null || echo "0")

    # Count patterns
    local patterns_result
    patterns_result=$(mcp_chroma_count "$JARVIS_MEMORY_COLLECTION_PATTERNS" 2>/dev/null)
    local pattern_count
    pattern_count=$(echo "$patterns_result" | jq -r '.count // 0' 2>/dev/null || echo "0")

    jq -n \
        --argjson enabled true \
        --argjson episode_count "$episode_count" \
        --argjson pattern_count "$pattern_count" \
        --argjson threshold "$JARVIS_CONSOLIDATION_THRESHOLD" \
        '{
            enabled: $enabled,
            episodes_collection: "'"$JARVIS_MEMORY_COLLECTION_EPISODES"'",
            patterns_collection: "'"$JARVIS_MEMORY_COLLECTION_PATTERNS"'",
            episode_count: $episode_count,
            pattern_count: $pattern_count,
            consolidation_threshold: $threshold
        }'
}

# Initialize collections if they don't exist
init_consolidation_collections() {
    if ! _consolidation_enabled; then
        return 0
    fi

    _consolidator_log "INFO" "Initializing consolidation collections"

    # Create episodes collection
    mcp_chroma_create_collection "$JARVIS_MEMORY_COLLECTION_EPISODES" '{"description": "Jarvis episodic memory"}' >/dev/null 2>&1

    # Create patterns collection
    mcp_chroma_create_collection "$JARVIS_MEMORY_COLLECTION_PATTERNS" '{"description": "Jarvis semantic patterns"}' >/dev/null 2>&1

    return 0
}
