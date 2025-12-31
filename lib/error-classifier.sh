#!/bin/bash
#
# error-classifier.sh - Classify Claude API errors for appropriate handling
#
# Usage: source lib/error-classifier.sh
#
# Functions:
#   classify_error <content>      - Returns error type string
#   is_auth_error <classification> - Returns 0 if auth error, 1 otherwise
#   get_recovery_hint <classification> - Returns user-friendly recovery hint
#
# Error Types:
#   AUTH_EXPIRED    - OAuth token has expired
#   AUTH_INVALID    - Authentication error (invalid credentials)
#   RATE_LIMITED    - API rate limit exceeded
#   NETWORK_ERROR   - Network connectivity issues
#   BUDGET_TIMEOUT  - Task exceeded max_minutes budget
#   TASK_ERROR      - General task failure
#   SUCCESS         - No error detected
#

# Classify error content and return error type
# Arguments:
#   $1 - Content to classify (stderr output, log content, etc.)
# Returns:
#   Prints error classification string to stdout
#   Return code: 0 for success/task_error, 1 for auth, 2 for rate limit, 3 for network
classify_error() {
    local content="$1"

    # Check for empty content (likely success)
    if [[ -z "$content" ]]; then
        echo "SUCCESS"
        return 0
    fi

    # Auth errors - highest priority
    if echo "$content" | grep -q "OAuth token has expired"; then
        echo "AUTH_EXPIRED"
        return 1
    fi

    if echo "$content" | grep -qi "authentication_error\|invalid.*api.*key\|invalid.*key"; then
        echo "AUTH_INVALID"
        return 1
    fi

    # Rate limiting
    if echo "$content" | grep -qi "rate_limit"; then
        echo "RATE_LIMITED"
        return 2
    fi

    # Network errors
    if echo "$content" | grep -qE "(ECONNREFUSED|ETIMEDOUT|getaddrinfo|network|connection refused)"; then
        echo "NETWORK_ERROR"
        return 3
    fi

    # Budget timeout (set by swarm-harness)
    if echo "$content" | grep -q "BUDGET_TIMEOUT"; then
        echo "BUDGET_TIMEOUT"
        return 0
    fi

    # Default to task error for any other content
    echo "TASK_ERROR"
    return 0
}

# Check if classification indicates an auth error
# Arguments:
#   $1 - Classification string from classify_error
# Returns:
#   0 if auth error, 1 otherwise
is_auth_error() {
    local classification="$1"
    [[ "$classification" == "AUTH_EXPIRED" || "$classification" == "AUTH_INVALID" ]]
}

# Get user-friendly recovery hint for error classification
# Arguments:
#   $1 - Classification string from classify_error
# Returns:
#   Prints recovery hint to stdout
get_recovery_hint() {
    local classification="$1"
    case "$classification" in
        AUTH_EXPIRED)
            echo "OAuth token expired. Run: claude /login"
            ;;
        AUTH_INVALID)
            echo "Authentication invalid. Run: claude /login"
            ;;
        RATE_LIMITED)
            echo "Rate limit exceeded. Wait and retry, or reduce concurrency"
            ;;
        NETWORK_ERROR)
            echo "Network error. Check connectivity to api.anthropic.com"
            ;;
        BUDGET_TIMEOUT)
            echo "Task exceeded time budget. Consider increasing max_minutes or breaking into smaller tasks"
            ;;
        TASK_ERROR)
            echo "Task failed. Check task logs for details"
            ;;
        SUCCESS)
            echo "No error"
            ;;
        *)
            echo "Unknown error. Check logs for details"
            ;;
    esac
}
