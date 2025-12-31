#!/bin/bash
#
# mcp-helpers.sh - Wrapper functions for MCP tool calls
#
# These functions wrap MCP server calls for use in bash scripts.
# They use the claude CLI with --print to execute MCP tools.
#
# Usage: source lib/mcp-helpers.sh
#
# Environment Variables:
#   MCP_TIMEOUT - Timeout for MCP calls in seconds (default: 30)
#
# Functions:
#   mcp_chroma_create_collection - Create or get a ChromaDB collection
#   mcp_chroma_list_collections - List all collections
#   mcp_chroma_add_documents - Add documents to a collection
#   mcp_chroma_query - Query for similar documents
#   mcp_chroma_get - Get documents by ID
#   mcp_chroma_delete_documents - Delete documents
#   mcp_chroma_count - Count documents in a collection
#

# Configuration
MCP_TIMEOUT="${MCP_TIMEOUT:-30}"
MCP_DEBUG="${MCP_DEBUG:-0}"

# Internal: Log debug messages
_mcp_debug() {
    if [[ "$MCP_DEBUG" == "1" ]]; then
        echo "[MCP DEBUG] $*" >&2
    fi
}

# Internal: Helper to call MCP tools via Claude
# Arguments:
#   $1 - Tool name (e.g., mcp__chroma__create_collection)
#   $2 - JSON parameters string
# Returns:
#   JSON result from MCP call, or error JSON on failure
_mcp_call() {
    local tool="$1"
    local args="$2"
    local prompt="Use the $tool MCP tool with these parameters: $args. Return only the raw JSON result, no explanation."

    _mcp_debug "Calling $tool with: $args"

    local result
    result=$(timeout "$MCP_TIMEOUT" claude --print "$prompt" 2>/dev/null)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        _mcp_debug "MCP call failed with exit code: $exit_code"
        echo '{"error": "MCP call failed", "exit_code": '"$exit_code"'}'
        return 1
    fi

    # Try to validate JSON output
    if echo "$result" | jq -e '.' >/dev/null 2>&1; then
        echo "$result"
    else
        # Return result as-is if not valid JSON (might be raw text)
        _mcp_debug "Non-JSON result: $result"
        echo '{"result": '"$(echo "$result" | jq -Rs '.')"'}'
    fi
}

# Internal: Escape a string for JSON embedding
# Arguments:
#   $1 - String to escape
# Returns:
#   JSON-escaped string (with quotes)
_json_escape() {
    echo "$1" | jq -Rs '.'
}

#
# ChromaDB Functions
#

# Create or get a ChromaDB collection
# Arguments:
#   $1 - Collection name (required)
#   $2 - Metadata JSON object (optional, default: {})
# Returns:
#   JSON with collection info or error
mcp_chroma_create_collection() {
    local name="$1"
    local metadata="${2:-{}}"

    if [[ -z "$name" ]]; then
        echo '{"error": "Collection name required"}'
        return 1
    fi

    _mcp_call "mcp__chroma__create_collection" "{\"name\": \"$name\", \"metadata\": $metadata, \"get_or_create\": true}"
}

# List all ChromaDB collections
# Returns:
#   JSON array of collection names and metadata
mcp_chroma_list_collections() {
    _mcp_call "mcp__chroma__list_collections" "{}"
}

# Get information about a specific collection
# Arguments:
#   $1 - Collection name (required)
# Returns:
#   JSON with collection details
mcp_chroma_get_collection() {
    local name="$1"

    if [[ -z "$name" ]]; then
        echo '{"error": "Collection name required"}'
        return 1
    fi

    _mcp_call "mcp__chroma__get_collection" "{\"name\": \"$name\"}"
}

# Add documents to a collection
# ChromaDB will automatically generate embeddings
# Arguments:
#   $1 - Collection name (required)
#   $2 - Documents JSON array (required, e.g., '["doc1", "doc2"]')
#   $3 - IDs JSON array (optional, auto-generated if not provided)
#   $4 - Metadatas JSON array (optional)
# Returns:
#   JSON with operation result
mcp_chroma_add_documents() {
    local collection="$1"
    local documents="$2"
    local ids="$3"
    local metadatas="$4"

    if [[ -z "$collection" ]]; then
        echo '{"error": "Collection name required"}'
        return 1
    fi

    if [[ -z "$documents" ]]; then
        echo '{"error": "Documents array required"}'
        return 1
    fi

    local params="{\"collection_name\": \"$collection\", \"documents\": $documents"

    if [[ -n "$ids" && "$ids" != "null" ]]; then
        params+=", \"ids\": $ids"
    fi

    if [[ -n "$metadatas" && "$metadatas" != "null" ]]; then
        params+=", \"metadatas\": $metadatas"
    fi

    params+="}"

    _mcp_call "mcp__chroma__add_documents" "$params"
}

# Query for similar documents using semantic search
# Arguments:
#   $1 - Collection name (required)
#   $2 - Query texts JSON array (required, e.g., '["search query"]')
#   $3 - Number of results (optional, default: 5)
#   $4 - Include fields JSON array (optional, default: documents, metadatas, distances)
# Returns:
#   JSON with query results including similar documents and distances
mcp_chroma_query() {
    local collection="$1"
    local query_texts="$2"
    local n_results="${3:-5}"
    local include="${4:-[\"documents\", \"metadatas\", \"distances\"]}"

    if [[ -z "$collection" ]]; then
        echo '{"error": "Collection name required"}'
        return 1
    fi

    if [[ -z "$query_texts" ]]; then
        echo '{"error": "Query texts array required"}'
        return 1
    fi

    _mcp_call "mcp__chroma__query" "{\"collection_name\": \"$collection\", \"query_texts\": $query_texts, \"n_results\": $n_results, \"include\": $include}"
}

# Get documents by ID or with filters
# Arguments:
#   $1 - Collection name (required)
#   $2 - IDs JSON array (optional, gets all if not provided)
#   $3 - Limit (optional, default: 100)
# Returns:
#   JSON with matching documents
mcp_chroma_get() {
    local collection="$1"
    local ids="$2"
    local limit="${3:-100}"

    if [[ -z "$collection" ]]; then
        echo '{"error": "Collection name required"}'
        return 1
    fi

    local params="{\"collection_name\": \"$collection\", \"limit\": $limit"

    if [[ -n "$ids" && "$ids" != "null" && "$ids" != "" ]]; then
        params+=", \"ids\": $ids"
    fi

    params+="}"

    _mcp_call "mcp__chroma__get" "$params"
}

# Delete documents from a collection by ID
# Arguments:
#   $1 - Collection name (required)
#   $2 - IDs JSON array (required)
# Returns:
#   JSON with operation result
mcp_chroma_delete_documents() {
    local collection="$1"
    local ids="$2"

    if [[ -z "$collection" ]]; then
        echo '{"error": "Collection name required"}'
        return 1
    fi

    if [[ -z "$ids" ]]; then
        echo '{"error": "IDs array required"}'
        return 1
    fi

    _mcp_call "mcp__chroma__delete_documents" "{\"collection_name\": \"$collection\", \"ids\": $ids}"
}

# Count documents in a collection
# Arguments:
#   $1 - Collection name (required)
# Returns:
#   JSON with count
mcp_chroma_count() {
    local collection="$1"

    if [[ -z "$collection" ]]; then
        echo '{"error": "Collection name required"}'
        return 1
    fi

    _mcp_call "mcp__chroma__count" "{\"collection_name\": \"$collection\"}"
}

# Update documents in a collection
# Arguments:
#   $1 - Collection name (required)
#   $2 - IDs JSON array (required)
#   $3 - Documents JSON array (optional)
#   $4 - Metadatas JSON array (optional)
# Returns:
#   JSON with operation result
mcp_chroma_update_documents() {
    local collection="$1"
    local ids="$2"
    local documents="$3"
    local metadatas="$4"

    if [[ -z "$collection" ]]; then
        echo '{"error": "Collection name required"}'
        return 1
    fi

    if [[ -z "$ids" ]]; then
        echo '{"error": "IDs array required"}'
        return 1
    fi

    local params="{\"collection_name\": \"$collection\", \"ids\": $ids"

    if [[ -n "$documents" && "$documents" != "null" ]]; then
        params+=", \"documents\": $documents"
    fi

    if [[ -n "$metadatas" && "$metadatas" != "null" ]]; then
        params+=", \"metadatas\": $metadatas"
    fi

    params+="}"

    _mcp_call "mcp__chroma__update_documents" "$params"
}

# Peek at documents in a collection (for debugging)
# Arguments:
#   $1 - Collection name (required)
#   $2 - Limit (optional, default: 10)
# Returns:
#   JSON with sample documents
mcp_chroma_peek() {
    local collection="$1"
    local limit="${2:-10}"

    if [[ -z "$collection" ]]; then
        echo '{"error": "Collection name required"}'
        return 1
    fi

    _mcp_call "mcp__chroma__peek_collection" "{\"collection_name\": \"$collection\", \"limit\": $limit}"
}

# Delete a collection
# Arguments:
#   $1 - Collection name (required)
# Returns:
#   JSON with operation result
mcp_chroma_delete_collection() {
    local name="$1"

    if [[ -z "$name" ]]; then
        echo '{"error": "Collection name required"}'
        return 1
    fi

    _mcp_call "mcp__chroma__delete_collection" "{\"name\": \"$name\"}"
}
