#!/bin/bash
# task-analyzer.sh - Intelligent task analysis for automatic mode selection
#
# Analyzes a task and returns recommended execution parameters as JSON

analyze_task() {
    local task="$1"
    local working_dir="$2"
    local context="${3:-}"

    # Lowercase for matching
    local task_lower=$(echo "$task" | tr '[:upper:]' '[:lower:]')

    # Initialize scores
    local complexity_score=0
    local needs_iteration=false
    local needs_ultrathink=false
    local needs_visual=false
    local needs_swarm=false
    local suggested_agents=1
    local suggested_timeout=30

    # === COMPLEXITY ANALYSIS ===

    # Word count as base complexity
    local word_count=$(echo "$task" | wc -w | tr -d ' ')
    if [[ $word_count -gt 100 ]]; then
        complexity_score=$((complexity_score + 3))
    elif [[ $word_count -gt 50 ]]; then
        complexity_score=$((complexity_score + 2))
    elif [[ $word_count -gt 20 ]]; then
        complexity_score=$((complexity_score + 1))
    fi

    # Multiple files/components mentioned
    local file_mentions=$(echo "$task" | grep -oE '[a-zA-Z0-9_/-]+\.(ts|tsx|js|jsx|py|sh|css|html|vue|svelte|go|rs)' | wc -l | tr -d ' ')
    if [[ $file_mentions -gt 5 ]]; then
        complexity_score=$((complexity_score + 3))
        needs_swarm=true
    elif [[ $file_mentions -gt 2 ]]; then
        complexity_score=$((complexity_score + 2))
    fi

    # === ITERATION DETECTION ===

    # Keywords suggesting iteration needed
    if echo "$task_lower" | grep -qE '(until|iterate|keep|loop|satisfied|perfect|polish|refine|improve|fix all|ensure|verify|test|passing)'; then
        needs_iteration=true
    fi

    # Test/validation related
    if echo "$task_lower" | grep -qE '(test|spec|assert|expect|should pass|must pass|all tests|coverage)'; then
        needs_iteration=true
    fi

    # === ULTRATHINK DETECTION ===

    # Deep reasoning keywords
    if echo "$task_lower" | grep -qE '(architect|design|plan|strategy|think|analyze|evaluate|compare|best approach|trade.?off|complex|difficult)'; then
        needs_ultrathink=true
    fi

    # Creative/subjective tasks
    if echo "$task_lower" | grep -qE '(beautiful|elegant|clean|polish|aesthetic|user.?experience|ux|ui design|look.?and.?feel)'; then
        needs_ultrathink=true
        needs_iteration=true
    fi

    # === VISUAL VERIFICATION DETECTION ===

    # UI-related keywords
    if echo "$task_lower" | grep -qE '(ui|frontend|website|webpage|page|screen|component|button|form|layout|css|style|visual|display|render|browser)'; then
        needs_visual=true
    fi

    # URL mentioned
    if echo "$task" | grep -qE '(localhost|http://|https://|:3000|:3030|:8080|:5173)'; then
        needs_visual=true
    fi

    # === SWARM DETECTION ===

    # Multi-component work
    if echo "$task_lower" | grep -qE '(full.?stack|end.?to.?end|frontend.+backend|api.+ui|database.+server|multiple|several|all files|entire|whole|complete system)'; then
        needs_swarm=true
        complexity_score=$((complexity_score + 2))
    fi

    # Explicit parallelization
    if echo "$task_lower" | grep -qE '(parallel|concurrent|simultaneously|at the same time|multiple agents)'; then
        needs_swarm=true
    fi

    # Large refactoring
    if echo "$task_lower" | grep -qE '(refactor|restructure|reorganize|migrate|upgrade|overhaul)'; then
        complexity_score=$((complexity_score + 2))
        needs_swarm=true
    fi

    # === DETERMINE MODE ===

    local mode="single"

    if [[ "$needs_swarm" == "true" ]] || [[ $complexity_score -ge 5 ]]; then
        mode="swarm"
        # Calculate agent count based on complexity
        if [[ $complexity_score -ge 8 ]]; then
            suggested_agents=8
        elif [[ $complexity_score -ge 5 ]]; then
            suggested_agents=5
        else
            suggested_agents=3
        fi
    fi

    # Adjust timeout based on complexity and iteration
    if [[ "$needs_iteration" == "true" ]]; then
        suggested_timeout=$((suggested_timeout * 2))
    fi
    if [[ "$needs_ultrathink" == "true" ]]; then
        suggested_timeout=$((suggested_timeout + 30))
    fi
    if [[ $complexity_score -ge 5 ]]; then
        suggested_timeout=$((suggested_timeout + 30))
    fi

    # Cap timeout
    if [[ $suggested_timeout -gt 120 ]]; then
        suggested_timeout=120
    fi

    # === LAZINESS RISK ASSESSMENT ===

    local laziness_risk=0

    # Vague improvement tasks tend to get lazy completions
    if echo "$task_lower" | grep -qE '(polish|improve|refine|better|cleaner|nicer|enhance|optimize)'; then
        laziness_risk=$((laziness_risk + 2))
    fi

    # UI tasks often get mock screenshots or incomplete implementations
    if echo "$task_lower" | grep -qE '(ui|interface|visual|design|style|css|layout)'; then
        laziness_risk=$((laziness_risk + 1))
    fi

    # Tasks with no clear success criteria
    if ! echo "$task_lower" | grep -qE '(test|verify|ensure|must|should|check|confirm|pass|fail)'; then
        laziness_risk=$((laziness_risk + 1))
    fi

    # Tasks asking to "add" or "create" without specifics
    if echo "$task_lower" | grep -qE '(add a|add some|create a|make a|build a)' && \
       ! echo "$task_lower" | grep -qE '(that|which|with|using)'; then
        laziness_risk=$((laziness_risk + 1))
    fi

    # Determine if evidence should be required
    local requires_evidence="false"
    if [[ $laziness_risk -ge 2 ]]; then
        requires_evidence="true"
    fi

    # === OUTPUT JSON ===

    cat << EOF
{
    "mode": "$mode",
    "complexity_score": $complexity_score,
    "needs_iteration": $needs_iteration,
    "needs_ultrathink": $needs_ultrathink,
    "needs_visual": $needs_visual,
    "suggested_agents": $suggested_agents,
    "suggested_timeout": $suggested_timeout,
    "laziness_risk": $laziness_risk,
    "requires_evidence": $requires_evidence,
    "analysis": {
        "word_count": $word_count,
        "file_mentions": $file_mentions
    }
}
EOF
}

# If run directly, analyze the provided task
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    if [[ -z "$1" ]]; then
        echo "Usage: task-analyzer.sh <task> [working_dir]" >&2
        exit 1
    fi
    analyze_task "$1" "${2:-$(pwd)}"
fi
