#!/bin/bash
# mock-detector.sh - Mock data and shortcut detection for Jarvis
#
# This module scans code for:
# - TODO/FIXME comments
# - Placeholder data (John Doe, example.com)
# - Unimplemented macros (Rust: unimplemented!, todo!)
# - Debug statements in production code
# - Hardcoded secrets
# - Empty implementations
#
# Returns non-zero if mock data is detected.

# ============================================================================
# Mock Data Detection
# ============================================================================

detect_mock_data() {
    local working_dir="${1:-.}"
    local errors=0
    local findings=""

    # Pattern 1: TODO/FIXME comments
    local todos
    todos=$(grep -rn "TODO\|FIXME\|XXX" "$working_dir" \
        --include="*.rs" --include="*.py" --include="*.ts" --include="*.js" \
        --include="*.tsx" --include="*.jsx" --include="*.sh" --include="*.go" \
        2>/dev/null | grep -v "\.git" | grep -v "node_modules" | head -5)
    if [[ -n "$todos" ]]; then
        findings+="TODO/FIXME comments found:\n$todos\n\n"
        ((errors++))
    fi

    # Pattern 2: Placeholder data
    local placeholders
    placeholders=$(grep -rn "John Doe\|Jane Doe\|test@example\.com\|example\.com\|placeholder\|lorem ipsum" "$working_dir" \
        --include="*.rs" --include="*.py" --include="*.ts" --include="*.js" \
        --include="*.tsx" --include="*.jsx" --include="*.sh" --include="*.go" \
        2>/dev/null | grep -v "\.git" | grep -v "node_modules" | grep -vi "test" | head -5)
    if [[ -n "$placeholders" ]]; then
        findings+="Placeholder data found:\n$placeholders\n\n"
        ((errors++))
    fi

    # Pattern 3: Unimplemented macros (Rust)
    local unimplemented
    unimplemented=$(grep -rn 'unimplemented!\|todo!()' "$working_dir" \
        --include="*.rs" \
        2>/dev/null | grep -v "\.git" | grep -v "test" | grep -v "#\[test\]" | head -5)
    if [[ -n "$unimplemented" ]]; then
        findings+="Unimplemented macros found:\n$unimplemented\n\n"
        ((errors++))
    fi

    # Pattern 4: Debug statements in production (excluding test files)
    local debug_stmts
    debug_stmts=$(grep -rn 'println!\|dbg!\|console\.log\|print(' "$working_dir" \
        --include="*.rs" --include="*.ts" --include="*.py" --include="*.js" \
        2>/dev/null | grep -v "\.git" | grep -v "node_modules" | \
        grep -v "test" | grep -v "spec" | grep -v "#\[test\]" | \
        grep -v "_test\.py" | grep -v "\.test\." | head -5)
    if [[ -n "$debug_stmts" ]]; then
        findings+="Debug statements in production code:\n$debug_stmts\n\n"
        ((errors++))
    fi

    # Pattern 5: Hardcoded secrets (outside of config/env files)
    local secrets
    secrets=$(grep -rn 'password\s*=\s*"\|api_key\s*=\s*"\|secret\s*=\s*"\|token\s*=\s*"' "$working_dir" \
        --include="*.rs" --include="*.py" --include="*.ts" --include="*.js" \
        --include="*.go" --include="*.sh" \
        2>/dev/null | grep -v "\.git" | grep -v "\.env" | grep -v "config" | \
        grep -v "example" | grep -v "test" | grep -v "node_modules" | head -5)
    if [[ -n "$secrets" ]]; then
        findings+="Potential hardcoded secrets:\n$secrets\n\n"
        ((errors++))
    fi

    # Pattern 6: Empty function bodies (Python pass, JS/TS empty blocks)
    local empty_impls
    empty_impls=$(grep -rn '^\s*pass\s*$' "$working_dir" \
        --include="*.py" \
        2>/dev/null | grep -v "\.git" | grep -v "test" | head -3)
    if [[ -n "$empty_impls" ]]; then
        findings+="Empty implementations (pass statements):\n$empty_impls\n\n"
        ((errors++))
    fi

    # Pattern 7: foo/bar/baz placeholder names
    local dummy_names
    dummy_names=$(grep -rn '\bfoo\b\|\bbar\b\|\bbaz\b\|\bqux\b\|\bdummy\b\|\bfake\b' "$working_dir" \
        --include="*.rs" --include="*.py" --include="*.ts" --include="*.js" \
        --include="*.tsx" --include="*.jsx" --include="*.go" \
        2>/dev/null | grep -v "\.git" | grep -v "node_modules" | \
        grep -v "test" | grep -v "spec" | grep -v "mock" | head -5)
    if [[ -n "$dummy_names" ]]; then
        findings+="Placeholder variable names found:\n$dummy_names\n\n"
        ((errors++))
    fi

    # Output results
    if [[ $errors -gt 0 ]]; then
        echo "MOCK DATA DETECTED ($errors pattern types):"
        echo -e "$findings"
        return 1
    fi

    echo "No mock data detected."
    return 0
}

# ============================================================================
# Quick Check (for use in pipelines)
# ============================================================================

has_mock_data() {
    local working_dir="${1:-.}"
    detect_mock_data "$working_dir" > /dev/null 2>&1
    return $?
}

# ============================================================================
# Export Functions
# ============================================================================

export -f detect_mock_data
export -f has_mock_data

# If run directly, scan current directory or provided path
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    target_dir="${1:-.}"
    echo "Scanning for mock data in: $target_dir"
    echo "---"
    detect_mock_data "$target_dir"
    exit $?
fi
