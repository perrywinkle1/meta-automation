#!/bin/bash
# anti-laziness-prompt.sh - Anti-laziness prompt injection and validation for Jarvis agents
#
# This module provides:
# - get_anti_laziness_prompt(): Returns the anti-laziness preamble to inject into prompts
# - validate_satisfaction_signal(): Validates .jarvis-satisfied file content
#
# All functions are opt-in via environment variables (see lib/jarvis-config.sh)

# ============================================================================
# Anti-Laziness Prompt Generation
# ============================================================================

get_anti_laziness_prompt() {
    cat << 'EOF'
## COMPLETION STANDARDS (Non-Negotiable)

You MUST satisfy ALL of these before creating .jarvis-satisfied:

1. **NO MOCK DATA**
   - No "TODO:", "FIXME:", "XXX:" comments
   - No placeholder values: "John Doe", "test@example.com", "example.com"
   - No unimplemented stubs: "pass", "return None", empty functions
   - No "lorem ipsum", "foo", "bar", "baz" placeholder text

2. **NO DEBUG CODE**
   - No console.log, print(), dbg!, println! in production code
   - Debug statements only in test files

3. **NO SHORTCUTS**
   - No hardcoded secrets: "password123", "api_key=xxx"
   - No commented-out code in final version
   - No incomplete error handling

4. **EVIDENCE REQUIRED**
   When creating .jarvis-satisfied, include:
   - List of files modified with line counts
   - Verification steps performed
   - Test output if applicable
   - Actual command output proving the work

5. **PRODUCTION-READY**
   Would you deploy this? If no, keep iterating.

The system WILL detect mock data and shortcuts. Do not waste iterations.
EOF
}

# ============================================================================
# Signal File Validation
# ============================================================================

validate_satisfaction_signal() {
    local signal_file="$1"
    # task_description is reserved for future use (e.g., task-specific validation)
    local _task_description="${2:-}"
    local min_length="${JARVIS_MIN_SATISFACTION_LENGTH:-100}"

    # Check 1: File exists and has content
    if [[ ! -s "$signal_file" ]]; then
        echo "VALIDATION FAILED: Empty satisfaction file"
        return 1
    fi

    # Check 2: Minimum content length
    local content_length
    content_length=$(wc -c < "$signal_file" | tr -d ' ')
    if [[ $content_length -lt $min_length ]]; then
        echo "VALIDATION FAILED: Content too short ($content_length < $min_length chars)"
        return 1
    fi

    # Check 3: Must contain evidence markers
    local content
    content=$(cat "$signal_file")

    local has_files=0
    local has_verification=0

    # Check for file modification evidence
    if echo "$content" | grep -qiE "(modified|changed|created|updated).*file|\.rs|\.py|\.ts|\.js|\.sh|\.go|\.md"; then
        has_files=1
    fi

    # Check for verification evidence
    if echo "$content" | grep -qiE "(tested|verified|confirmed|checked|pass|success|ran|executed|output)"; then
        has_verification=1
    fi

    if [[ $has_files -eq 0 ]] && [[ $has_verification -eq 0 ]]; then
        echo "VALIDATION FAILED: No evidence of files changed or verification performed"
        return 1
    fi

    # Check 4: Detect lazy completion patterns
    local lazy_patterns=(
        "will implement"
        "would need to"
        "should work"
        "can be tested"
        "you can verify"
        "this should"
        "might need"
    )

    for pattern in "${lazy_patterns[@]}"; do
        if echo "$content" | grep -qi "$pattern"; then
            echo "VALIDATION FAILED: Lazy pattern detected: '$pattern'"
            return 1
        fi
    done

    return 0
}

# ============================================================================
# Export Functions
# ============================================================================

export -f get_anti_laziness_prompt
export -f validate_satisfaction_signal

# If run directly, show usage
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "anti-laziness-prompt.sh - Source this file, don't run directly"
    echo ""
    echo "Usage:"
    echo "  source lib/anti-laziness-prompt.sh"
    echo "  prompt=\$(get_anti_laziness_prompt)"
    echo "  validate_satisfaction_signal .jarvis-satisfied \"task description\""
    echo ""
    echo "Example prompt injection:"
    echo "---"
    get_anti_laziness_prompt
fi
