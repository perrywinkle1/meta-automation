#!/bin/bash
#
# swarm-features.sh - Central feature flag definitions for Jarvis swarm
#
# This file defines all feature flags for the swarm system.
# Source this file early in any swarm script to get consistent defaults.
#
# Usage: source lib/swarm-features.sh
#
# Feature Flags:
#   SWARM_AUTONOMY_MODE       - Agent autonomy level: strict|permissive|full (default: permissive)
#   SWARM_FEATURE_QUALITY_GATES - Enable quality gate validation (default: 1 = enabled)
#   SWARM_FEATURE_SEMANTIC_MEMORY - Enable ChromaDB semantic memory (default: 0 = disabled)
#   SWARM_FEATURE_PLANNING    - Enable planning layer (default: 0 = disabled)
#   SWARM_FEATURE_AUTO_DECOMPOSE - Auto-decompose complex tasks (default: 0 = disabled)
#   SWARM_FEATURE_PATTERN_BROADCAST - Broadcast patterns to other agents (default: 1 = enabled)
#   SWARM_FEATURE_DEPS        - Enable task dependency handling (default: 1 = enabled)
#

# =============================================================================
# AUTONOMY CONFIGURATION
# =============================================================================

# Agent autonomy mode:
#   strict     - Agents follow allowlists strictly, no tool installation
#   permissive - Agents can install tools, find alternatives (DEFAULT)
#   full       - Agents have complete autonomy, minimal restrictions
SWARM_AUTONOMY_MODE="${SWARM_AUTONOMY_MODE:-permissive}"

# =============================================================================
# QUALITY & VERIFICATION
# =============================================================================

# Quality gates: Run validation after task completion
# 1 = enabled (default), 0 = disabled
SWARM_FEATURE_QUALITY_GATES="${SWARM_FEATURE_QUALITY_GATES:-1}"

# =============================================================================
# MEMORY & LEARNING
# =============================================================================

# Semantic memory: Use ChromaDB for pattern storage and similarity search
# 1 = enabled (default), 0 = disabled
SWARM_FEATURE_SEMANTIC_MEMORY="${SWARM_FEATURE_SEMANTIC_MEMORY:-1}"

# ChromaDB collection name for semantic memory
SWARM_MEMORY_COLLECTION="${SWARM_MEMORY_COLLECTION:-jarvis-patterns}"

# =============================================================================
# SELF-IMPROVEMENT LAYER
# =============================================================================

# Self-improvement master switch
# 1 = enabled (default), 0 = disabled
SWARM_FEATURE_SELF_IMPROVEMENT="${SWARM_FEATURE_SELF_IMPROVEMENT:-1}"

# Post-task reflection: Analyze outcomes and store learnings
# 1 = enabled (default), 0 = disabled
SWARM_FEATURE_REFLECTION="${SWARM_FEATURE_REFLECTION:-1}"

# Pre-task context retrieval: Query memory for relevant patterns
# 1 = enabled (default), 0 = disabled
SWARM_FEATURE_MEMORY_RETRIEVAL="${SWARM_FEATURE_MEMORY_RETRIEVAL:-1}"

# Periodic consolidation: Summarize episodic -> semantic memory
# 1 = enabled (default), 0 = disabled
SWARM_FEATURE_CONSOLIDATION="${SWARM_FEATURE_CONSOLIDATION:-1}"

# Procedure evolution: Update procedures based on performance (experimental)
# 0 = disabled (default), 1 = enabled
SWARM_FEATURE_PROCEDURE_EVOLUTION="${SWARM_FEATURE_PROCEDURE_EVOLUTION:-0}"

# Memory collection names
JARVIS_MEMORY_COLLECTION_EPISODES="${JARVIS_MEMORY_COLLECTION_EPISODES:-jarvis-episodes}"
JARVIS_MEMORY_COLLECTION_PATTERNS="${JARVIS_MEMORY_COLLECTION_PATTERNS:-jarvis-patterns}"
JARVIS_MEMORY_COLLECTION_PROCEDURES="${JARVIS_MEMORY_COLLECTION_PROCEDURES:-jarvis-procedures}"

# Consolidation settings
JARVIS_CONSOLIDATION_THRESHOLD="${JARVIS_CONSOLIDATION_THRESHOLD:-10}"

# Pattern broadcasting: Share discoveries with other agents
# 1 = enabled (default), 0 = disabled
SWARM_FEATURE_PATTERN_BROADCAST="${SWARM_FEATURE_PATTERN_BROADCAST:-1}"

# =============================================================================
# PLANNING & DECOMPOSITION
# =============================================================================

# Planning layer: Analyze tasks before spawning
# 0 = disabled (default), 1 = enabled
SWARM_FEATURE_PLANNING="${SWARM_FEATURE_PLANNING:-0}"

# Auto-decompose: Automatically break down complex tasks
# 0 = disabled (default), 1 = enabled (requires SWARM_FEATURE_PLANNING=1)
SWARM_FEATURE_AUTO_DECOMPOSE="${SWARM_FEATURE_AUTO_DECOMPOSE:-0}"

# =============================================================================
# TASK MANAGEMENT
# =============================================================================

# Task dependencies: Wait for dependent tasks before starting
# 1 = enabled (default), 0 = disabled
# Note: This is a central default; agent-wrapper may override based on JSON config
SWARM_FEATURE_DEPS_DEFAULT="${SWARM_FEATURE_DEPS_DEFAULT:-1}"

# Dynamic spawn: Allow tasks to spawn new tasks at runtime
# Set by swarm-harness based on configuration
SWARM_DYNAMIC_SPAWN="${SWARM_DYNAMIC_SPAWN:-0}"

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

# Check if a feature flag is enabled (for SWARM_FEATURE_* style flags)
# Usage: swarm_feature_enabled SEMANTIC_MEMORY
# Returns: 0 (true) if enabled, 1 (false) if disabled
swarm_feature_enabled() {
    local feature="$1"
    local default="${2:-0}"
    local var_name="SWARM_FEATURE_${feature}"
    local value="${!var_name:-$default}"
    [[ "$value" == "1" || "$value" == "true" || "$value" == "yes" ]]
}

# Get autonomy mode
get_autonomy_mode() {
    echo "${SWARM_AUTONOMY_MODE:-permissive}"
}

# Check if running in permissive mode (not strict)
is_permissive_mode() {
    [[ "${SWARM_AUTONOMY_MODE:-permissive}" != "strict" ]]
}

# Check if running in full autonomy mode
is_full_autonomy_mode() {
    [[ "${SWARM_AUTONOMY_MODE:-permissive}" == "full" ]]
}

# Log feature flags (for debugging)
log_feature_flags() {
    local log_file="${1:-/dev/stderr}"
    cat >> "$log_file" << EOF
[SWARM-FEATURES] Configuration:
  SWARM_AUTONOMY_MODE=$SWARM_AUTONOMY_MODE
  SWARM_FEATURE_QUALITY_GATES=$SWARM_FEATURE_QUALITY_GATES
  SWARM_FEATURE_SEMANTIC_MEMORY=$SWARM_FEATURE_SEMANTIC_MEMORY
  SWARM_MEMORY_COLLECTION=$SWARM_MEMORY_COLLECTION
  SWARM_FEATURE_SELF_IMPROVEMENT=$SWARM_FEATURE_SELF_IMPROVEMENT
  SWARM_FEATURE_REFLECTION=$SWARM_FEATURE_REFLECTION
  SWARM_FEATURE_MEMORY_RETRIEVAL=$SWARM_FEATURE_MEMORY_RETRIEVAL
  SWARM_FEATURE_CONSOLIDATION=$SWARM_FEATURE_CONSOLIDATION
  SWARM_FEATURE_PROCEDURE_EVOLUTION=$SWARM_FEATURE_PROCEDURE_EVOLUTION
  SWARM_FEATURE_PLANNING=$SWARM_FEATURE_PLANNING
  SWARM_FEATURE_AUTO_DECOMPOSE=$SWARM_FEATURE_AUTO_DECOMPOSE
  SWARM_FEATURE_PATTERN_BROADCAST=$SWARM_FEATURE_PATTERN_BROADCAST
  SWARM_FEATURE_DEPS_DEFAULT=$SWARM_FEATURE_DEPS_DEFAULT
  SWARM_DYNAMIC_SPAWN=$SWARM_DYNAMIC_SPAWN
EOF
}

# Validate feature flag configuration
validate_feature_flags() {
    local issues=()

    # Auto-decompose requires planning
    if [[ "${SWARM_FEATURE_AUTO_DECOMPOSE:-0}" == "1" && "${SWARM_FEATURE_PLANNING:-0}" != "1" ]]; then
        issues+=("SWARM_FEATURE_AUTO_DECOMPOSE=1 requires SWARM_FEATURE_PLANNING=1")
    fi

    # Semantic memory requires ChromaDB MCP
    if [[ "${SWARM_FEATURE_SEMANTIC_MEMORY:-0}" == "1" ]]; then
        if ! command -v curl &>/dev/null; then
            issues+=("SWARM_FEATURE_SEMANTIC_MEMORY=1 requires curl for ChromaDB MCP calls")
        fi
    fi

    # Report issues
    if [[ ${#issues[@]} -gt 0 ]]; then
        for issue in "${issues[@]}"; do
            echo "[SWARM-FEATURES] Warning: $issue" >&2
        done
        return 1
    fi
    return 0
}

# =============================================================================
# EXPORTS
# =============================================================================

export SWARM_AUTONOMY_MODE
export SWARM_FEATURE_QUALITY_GATES
export SWARM_FEATURE_SEMANTIC_MEMORY
export SWARM_MEMORY_COLLECTION
export SWARM_FEATURE_SELF_IMPROVEMENT
export SWARM_FEATURE_REFLECTION
export SWARM_FEATURE_MEMORY_RETRIEVAL
export SWARM_FEATURE_CONSOLIDATION
export SWARM_FEATURE_PROCEDURE_EVOLUTION
export JARVIS_MEMORY_COLLECTION_EPISODES
export JARVIS_MEMORY_COLLECTION_PATTERNS
export JARVIS_MEMORY_COLLECTION_PROCEDURES
export JARVIS_CONSOLIDATION_THRESHOLD
export SWARM_FEATURE_PLANNING
export SWARM_FEATURE_AUTO_DECOMPOSE
export SWARM_FEATURE_PATTERN_BROADCAST
export SWARM_FEATURE_DEPS_DEFAULT
export SWARM_DYNAMIC_SPAWN
