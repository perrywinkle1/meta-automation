#!/bin/bash
# context-distiller.sh - Distill full examples into minimal patterns
# Usage: distill_example "source-file" "output-pattern-file" "pattern-type"

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/logging.sh"

CLAUDE_CMD="${CLAUDE_CMD:-claude}"

extract_code_block() {
    sed -n '/^```/,/^```/p' | head -20
}

distill_example() {
    local source_file="$1"
    local output_file="$2"
    local pattern_type="$3"

    if [[ ! -f "$source_file" ]]; then
        log_error "Source file not found: $source_file"
        return 1
    fi

    local source_content
    source_content=$(cat "$source_file")

    local distill_prompt="Distill this code example into a minimal pattern template.

Requirements:
1. Keep ONLY the essential structure (one class or function)
2. Remove all business logic, keep only the pattern
3. Use generic names (EntityName, do_action, etc.)
4. Include brief comments for key points
5. Target: under 100 tokens total
6. Format: markdown with single fenced code block

Source ($pattern_type example):
```python
$source_content
```

Output a minimal pattern template:"

    local distilled
    distilled=$(echo "$distill_prompt" | $CLAUDE_CMD --print 2>/dev/null)

    if [[ -z "$distilled" ]]; then
        log_error "Distillation failed for $source_file"
        return 1
    fi

    {
        echo "# ${pattern_type^} Pattern"
        echo ""
        echo "$distilled" | extract_code_block
    } > "$output_file"

    log_info "Distilled $source_file -> $output_file"
}

distill_rules() {
    local source_file="$1"
    local output_file="$2"

    if [[ ! -f "$source_file" ]]; then
        log_error "Source file not found: $source_file"
        return 1
    fi

    local source_content
    source_content=$(cat "$source_file")

    local distill_prompt="Distill this CLAUDE.md into absolute essential rules only.

Requirements:
1. Maximum 300 tokens
2. Only MANDATORY rules (things that will break code if not followed)
3. Group into: Style, Structure, Error Handling, Forbidden
4. No examples longer than one line
5. Bullet points only, no prose

Source:
$source_content

Output minimal rules:"

    echo "$distill_prompt" | $CLAUDE_CMD --print > "$output_file" 2>/dev/null
    log_info "Distilled rules -> $output_file"
}

distill_all() {
    local source_dir="$1"
    local output_dir="$2"

    mkdir -p "$output_dir"

    for source_file in "$source_dir"/*-example.py; do
        if [[ -f "$source_file" ]]; then
            local basename
            basename=$(basename "$source_file" -example.py)
            local output_file="$output_dir/${basename}.md"
            distill_example "$source_file" "$output_file" "$basename"
        fi
    done
}
