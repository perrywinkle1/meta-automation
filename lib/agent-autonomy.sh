#!/bin/bash
# agent-autonomy.sh - Autonomy rules for Jarvis agents
#
# Provides the autonomy prompt injection that gives agents
# decision-making authority over their own execution.

# ============================================================================
# Autonomy Prompt
# ============================================================================

get_autonomy_prompt() {
    cat << 'EOF'
## Agent Autonomy

You are an autonomous agent with full decision-making authority.

### Your Powers
- **Install tools**: Use `brew install`, `npm install -g`, `pip install` as needed
- **Creative solutions**: If one approach is blocked, find alternatives
- **Self-iteration**: If your result isn't good enough, improve it
- **Capability expansion**: You're not limited to pre-installed tools

### Self-Assessment Protocol
Before marking any task complete, verify:
1. Does the implementation actually work?
2. Is the code quality acceptable?
3. Are there obvious improvements remaining?
4. Would you be satisfied receiving this as a deliverable?

**If NO to any**: Keep working.
**If YES to all**: You may complete.

### Completion Signals
- `.jarvis-satisfied` - Create when genuinely done (include summary)
- `.jarvis-continue` - Create with notes if more work needed
- `.jarvis-blocked` - Create with reason if truly stuck

### Problem-Solving Hierarchy
1. Try the obvious approach first
2. If blocked, search for alternatives
3. If a tool is missing, install it
4. If permissions block you, find a workaround
5. Only report blocked after exhausting 3+ approaches
EOF
}

# ============================================================================
# Iteration Prompt
# ============================================================================

get_iteration_prompt() {
    local iteration="$1"
    local max_iterations="$2"
    local feedback="${3:-}"

    cat << EOF
---
## Iteration Status

**Current**: Iteration $iteration of $max_iterations

${feedback:+**Previous Feedback**:
$feedback
}
**Your Task**: Continue improving until genuinely satisfied.

**Signals**:
- Create '.jarvis-satisfied' with summary when done
- Create '.jarvis-continue' with notes to continue
EOF
}

# ============================================================================
# Visual Verification Prompt
# ============================================================================

get_visual_verification_prompt() {
    local url="$1"

    cat << EOF
---
## Visual Verification Required

After making changes, verify visually at: $url

Use browser tools to:
1. Navigate to the URL
2. Take a screenshot
3. Analyze if the changes look correct
4. Identify any visual issues

Only mark complete when the UI looks correct.
EOF
}

# ============================================================================
# Deep Reasoning Prompt
# ============================================================================

get_ultrathink_prompt() {
    cat << 'EOF'
## Deep Reasoning Mode

Before taking action, engage in thorough analysis:

1. **Understand**: What exactly is being asked?
2. **Explore**: What are all possible approaches?
3. **Evaluate**: What are the trade-offs of each?
4. **Plan**: What's the best sequence of steps?
5. **Execute**: Implement with the chosen approach
6. **Verify**: Does the result meet the goal?

Take your time. Quality over speed.
EOF
}

# ============================================================================
# Combined Prompt Builder
# ============================================================================

build_autonomous_prompt() {
    local base_task="$1"
    local needs_iteration="${2:-false}"
    local needs_visual="${3:-false}"
    local needs_ultrathink="${4:-false}"
    local verify_url="${5:-}"
    local iteration="${6:-1}"
    local max_iterations="${7:-10}"
    local feedback="${8:-}"

    local prompt="$base_task"

    # Add ultrathink preamble
    if [[ "$needs_ultrathink" == "true" ]]; then
        prompt="$(get_ultrathink_prompt)

$prompt"
    fi

    # Add core autonomy
    prompt+="

$(get_autonomy_prompt)"

    # Add visual verification
    if [[ "$needs_visual" == "true" && -n "$verify_url" ]]; then
        prompt+="

$(get_visual_verification_prompt "$verify_url")"
    fi

    # Add iteration context
    if [[ "$needs_iteration" == "true" ]]; then
        prompt+="

$(get_iteration_prompt "$iteration" "$max_iterations" "$feedback")"
    fi

    echo "$prompt"
}

# ============================================================================
# Export for sourcing
# ============================================================================

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "agent-autonomy.sh - Source this file or call functions directly"
    echo ""
    echo "Functions:"
    echo "  get_autonomy_prompt"
    echo "  get_iteration_prompt <iteration> <max>"
    echo "  get_visual_verification_prompt <url>"
    echo "  get_ultrathink_prompt"
    echo "  build_autonomous_prompt <task> [iterate] [visual] [ultrathink] [url] [iter] [max] [feedback]"
fi
