#!/bin/bash
# jarvis-config.sh - Centralized configuration for Jarvis orchestrator
#
# This file defines default values for all Jarvis configuration flags.
# All values can be overridden via environment variables.
#
# Usage:
#   source lib/jarvis-config.sh
#   # Then check ${JARVIS_*} variables

# ============================================================================
# Anti-Laziness Enforcement Configuration
# ============================================================================
# These flags control opt-in anti-laziness features that require agents to
# provide evidence of work completion and detect mock/placeholder data.

# Master switch for anti-laziness enforcement
# When enabled, prompts will include anti-laziness instructions
# Default: 0 (disabled for backwards compatibility)
export JARVIS_ANTI_LAZINESS_ENABLED="${JARVIS_ANTI_LAZINESS_ENABLED:-0}"

# Detect placeholder/mock data in code changes
# When enabled, scans for TODO, FIXME, placeholder text, debug statements
# Default: 0 (disabled, but recommended when anti-laziness is enabled)
export JARVIS_MOCK_DETECTION_ENABLED="${JARVIS_MOCK_DETECTION_ENABLED:-0}"

# Require evidence in .jarvis-satisfied files
# When enabled, satisfaction signals must contain proof of work
# Default: 0 (disabled for backwards compatibility)
export JARVIS_EVIDENCE_REQUIRED="${JARVIS_EVIDENCE_REQUIRED:-0}"

# Validate signal file content before accepting completion
# When enabled, .jarvis-satisfied and .jarvis-overnight-done are validated
# Default: 0 (disabled for backwards compatibility)
export JARVIS_SIGNAL_VALIDATION_ENABLED="${JARVIS_SIGNAL_VALIDATION_ENABLED:-0}"

# Minimum character count required in .jarvis-satisfied
# Files shorter than this are rejected as insufficient evidence
# Default: 100 characters
export JARVIS_MIN_SATISFACTION_LENGTH="${JARVIS_MIN_SATISFACTION_LENGTH:-100}"

# ============================================================================
# Convenience: Enable All Anti-Laziness Features
# ============================================================================
# If JARVIS_ANTI_LAZINESS_ENABLED is set, enable the related sub-features
# unless they are explicitly set to 0.

if [[ "${JARVIS_ANTI_LAZINESS_ENABLED:-0}" == "1" ]]; then
    # Auto-enable sub-features when master switch is on (unless explicitly disabled)
    : "${JARVIS_MOCK_DETECTION_ENABLED:=1}"
    : "${JARVIS_EVIDENCE_REQUIRED:=1}"
    : "${JARVIS_SIGNAL_VALIDATION_ENABLED:=1}"

    # Re-export with resolved values
    export JARVIS_MOCK_DETECTION_ENABLED
    export JARVIS_EVIDENCE_REQUIRED
    export JARVIS_SIGNAL_VALIDATION_ENABLED
fi

# ============================================================================
# General Jarvis Configuration
# ============================================================================

# Claude model to use (empty = use CLI default)
export JARVIS_MODEL="${JARVIS_MODEL:-}"

# API URL for durable swarm backend
export JARVIS_API_URL="${JARVIS_API_URL:-http://localhost:8001}"

# Jarvis home directory
export JARVIS_HOME="${JARVIS_HOME:-$HOME/.jarvis}"

# ============================================================================
# Usage Information
# ============================================================================

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    cat << 'EOF'
jarvis-config.sh - Jarvis Configuration

This file defines default values for Jarvis configuration.
Source it in other scripts or set environment variables to override.

ANTI-LAZINESS FLAGS:
  JARVIS_ANTI_LAZINESS_ENABLED     Master switch (default: 0)
  JARVIS_MOCK_DETECTION_ENABLED    Detect mock/placeholder data (default: 0)
  JARVIS_EVIDENCE_REQUIRED         Require proof of work (default: 0)
  JARVIS_SIGNAL_VALIDATION_ENABLED Validate completion signals (default: 0)
  JARVIS_MIN_SATISFACTION_LENGTH   Min chars in .jarvis-satisfied (default: 100)

GENERAL FLAGS:
  JARVIS_MODEL                     Claude model to use (default: CLI default)
  JARVIS_API_URL                   Durable swarm API URL (default: localhost:8001)
  JARVIS_HOME                      Jarvis home directory (default: ~/.jarvis)

EXAMPLE USAGE:
  # Enable all anti-laziness features
  export JARVIS_ANTI_LAZINESS_ENABLED=1

  # Or enable individual features
  export JARVIS_SIGNAL_VALIDATION_ENABLED=1
  export JARVIS_MOCK_DETECTION_ENABLED=1

  # Then run jarvis
  jarvis "implement feature X"
EOF
fi
