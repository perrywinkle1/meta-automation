#!/bin/bash
#
# quality-gate.sh - Validate task outputs before marking complete
#
# Usage: source lib/quality-gate.sh
#
# Functions:
#   run_quality_gates <task_dir> <validation_json> - Run all configured gates
#   check_files_exist <task_dir> <files_json> - Verify required files exist
#   run_validation_command <task_dir> <command> - Run validation command
#   run_lint_check <task_dir> <lint_cmd> - Run linter (warnings don't fail)
#   run_test_check <task_dir> <test_cmd> - Run tests (failures fail gate)
#

QUALITY_GATE_LOG="${QUALITY_GATE_LOG:-/dev/null}"

log_gate() {
    echo "[QUALITY-GATE] $(date '+%Y-%m-%d %H:%M:%S') $*" >> "$QUALITY_GATE_LOG"
}

check_files_exist() {
    local task_dir="$1"
    local files_json="$2"
    local missing=()

    # Handle empty or null input
    if [[ -z "$files_json" || "$files_json" == "null" || "$files_json" == "[]" ]]; then
        echo '{"check": "files_must_exist", "passed": true, "skipped": true}'
        return 0
    fi

    while IFS= read -r file; do
        [[ -z "$file" ]] && continue
        if [[ ! -f "$task_dir/$file" ]]; then
            missing+=("$file")
            log_gate "FAIL: Missing required file: $file"
        else
            log_gate "OK: Found required file: $file"
        fi
    done < <(echo "$files_json" | jq -r '.[]' 2>/dev/null)

    if [[ ${#missing[@]} -gt 0 ]]; then
        printf '%s\n' "${missing[@]}" | jq -R . | jq -s '{"check": "files_must_exist", "passed": false, "missing": .}'
        return 1
    fi
    echo '{"check": "files_must_exist", "passed": true}'
    return 0
}

run_validation_command() {
    local task_dir="$1"
    local cmd="$2"
    local output
    local exit_code

    # Handle empty command
    if [[ -z "$cmd" ]]; then
        echo '{"check": "command", "passed": true, "skipped": true}'
        return 0
    fi

    log_gate "Running validation command: $cmd"

    pushd "$task_dir" > /dev/null 2>&1 || {
        log_gate "FAIL: Could not change to task directory: $task_dir"
        jq -n --arg cmd "$cmd" --arg output "Could not change to task directory" \
            '{"check": "command", "passed": false, "command": $cmd, "exit_code": 1, "output": $output}'
        return 1
    }

    output=$(eval "$cmd" 2>&1)
    exit_code=$?
    popd > /dev/null 2>&1 || true

    if [[ $exit_code -ne 0 ]]; then
        log_gate "FAIL: Validation command failed with exit code $exit_code: $cmd"
        jq -n --arg cmd "$cmd" --arg output "$output" --argjson code "$exit_code" \
            '{"check": "command", "passed": false, "command": $cmd, "exit_code": $code, "output": $output}'
        return 1
    fi

    log_gate "OK: Validation command passed: $cmd"
    jq -n --arg cmd "$cmd" '{"check": "command", "passed": true, "command": $cmd}'
    return 0
}

run_lint_check() {
    local task_dir="$1"
    local lint_cmd="$2"
    local output
    local exit_code

    # Handle empty command
    if [[ -z "$lint_cmd" ]]; then
        echo '{"check": "lint", "passed": true, "skipped": true}'
        return 0
    fi

    log_gate "Running lint check: $lint_cmd"

    pushd "$task_dir" > /dev/null 2>&1 || {
        log_gate "WARN: Could not change to task directory for lint: $task_dir"
        jq -n --arg cmd "$lint_cmd" \
            '{"check": "lint", "passed": true, "warnings": false, "skipped": true, "command": $cmd}'
        return 0
    }

    output=$(eval "$lint_cmd" 2>&1)
    exit_code=$?
    popd > /dev/null 2>&1 || true

    # Lint warnings don't fail the gate, just record them
    if [[ $exit_code -ne 0 ]]; then
        log_gate "WARN: Lint issues found (exit code $exit_code)"
        jq -n --arg cmd "$lint_cmd" --arg output "$output" --argjson code "$exit_code" \
            '{"check": "lint", "passed": true, "warnings": true, "command": $cmd, "exit_code": $code, "output": $output}'
    else
        log_gate "OK: Lint check passed: $lint_cmd"
        jq -n --arg cmd "$lint_cmd" '{"check": "lint", "passed": true, "warnings": false, "command": $cmd}'
    fi
    return 0  # Lint never fails the gate
}

run_test_check() {
    local task_dir="$1"
    local test_cmd="$2"
    local output
    local exit_code

    # Handle empty command
    if [[ -z "$test_cmd" ]]; then
        echo '{"check": "test", "passed": true, "skipped": true}'
        return 0
    fi

    log_gate "Running test check: $test_cmd"

    pushd "$task_dir" > /dev/null 2>&1 || {
        log_gate "FAIL: Could not change to task directory for tests: $task_dir"
        jq -n --arg cmd "$test_cmd" --arg output "Could not change to task directory" \
            '{"check": "test", "passed": false, "command": $cmd, "exit_code": 1, "output": $output}'
        return 1
    }

    output=$(eval "$test_cmd" 2>&1)
    exit_code=$?
    popd > /dev/null 2>&1 || true

    if [[ $exit_code -ne 0 ]]; then
        log_gate "FAIL: Tests failed with exit code $exit_code"
        jq -n --arg cmd "$test_cmd" --arg output "$output" --argjson code "$exit_code" \
            '{"check": "test", "passed": false, "command": $cmd, "exit_code": $code, "output": $output}'
        return 1
    fi

    log_gate "OK: Tests passed: $test_cmd"
    jq -n --arg cmd "$test_cmd" '{"check": "test", "passed": true, "command": $cmd}'
    return 0
}

check_min_quality_score() {
    local task_dir="$1"
    local min_score="$2"
    local iterate_file="${task_dir}/.swarm-iterate.json"
    local actual_score

    # Handle empty or invalid min_score
    if [[ -z "$min_score" || "$min_score" == "null" ]]; then
        echo '{"check": "min_quality_score", "passed": true, "skipped": true}'
        return 0
    fi

    # Check if iterate file exists
    if [[ ! -f "$iterate_file" ]]; then
        log_gate "WARN: No iterate file found at $iterate_file, skipping quality score check"
        jq -n --argjson min "$min_score" \
            '{"check": "min_quality_score", "passed": true, "skipped": true, "reason": "no iterate file found", "min_required": $min}'
        return 0
    fi

    # Extract quality score from iterate file
    actual_score=$(jq -r '.quality_score // .score // 0' "$iterate_file" 2>/dev/null || echo "0")

    # Validate it's a number
    if ! [[ "$actual_score" =~ ^[0-9]+\.?[0-9]*$ ]]; then
        log_gate "WARN: Invalid quality score in iterate file: $actual_score"
        actual_score=0
    fi

    log_gate "Checking quality score: actual=$actual_score, min=$min_score"

    # Compare scores using bc for floating point comparison
    if command -v bc &>/dev/null; then
        if (( $(echo "$actual_score >= $min_score" | bc -l) )); then
            log_gate "OK: Quality score $actual_score >= $min_score"
            jq -n --argjson actual "$actual_score" --argjson min "$min_score" \
                '{"check": "min_quality_score", "passed": true, "actual_score": $actual, "min_required": $min}'
            return 0
        else
            log_gate "FAIL: Quality score $actual_score < $min_score"
            jq -n --argjson actual "$actual_score" --argjson min "$min_score" \
                '{"check": "min_quality_score", "passed": false, "actual_score": $actual, "min_required": $min}'
            return 1
        fi
    else
        # Fallback to integer comparison if bc not available
        local actual_int="${actual_score%%.*}"
        local min_int="${min_score%%.*}"
        if [[ "$actual_int" -ge "$min_int" ]]; then
            log_gate "OK: Quality score $actual_score >= $min_score (integer comparison)"
            jq -n --argjson actual "$actual_score" --argjson min "$min_score" \
                '{"check": "min_quality_score", "passed": true, "actual_score": $actual, "min_required": $min}'
            return 0
        else
            log_gate "FAIL: Quality score $actual_score < $min_score (integer comparison)"
            jq -n --argjson actual "$actual_score" --argjson min "$min_score" \
                '{"check": "min_quality_score", "passed": false, "actual_score": $actual, "min_required": $min}'
            return 1
        fi
    fi
}

# Main quality gate runner
run_quality_gates() {
    local task_dir="$1"
    local validation_json="$2"
    local results=()
    local all_passed=true

    log_gate "Starting quality gate checks for: $task_dir"

    # Skip if no validation config
    if [[ -z "$validation_json" || "$validation_json" == "{}" || "$validation_json" == "null" ]]; then
        log_gate "No validation config provided, skipping quality gates"
        echo '{"passed": true, "checks": [], "skipped": true}'
        return 0
    fi

    # Check files_must_exist
    local files_json
    files_json=$(echo "$validation_json" | jq -c '.files_must_exist // []' 2>/dev/null || echo '[]')
    if [[ "$files_json" != "[]" && "$files_json" != "null" ]]; then
        local result
        result=$(check_files_exist "$task_dir" "$files_json")
        results+=("$result")
        if echo "$result" | jq -e '.passed == false' > /dev/null 2>&1; then
            all_passed=false
        fi
    fi

    # Run validation command
    local cmd
    cmd=$(echo "$validation_json" | jq -r '.command // empty' 2>/dev/null || echo '')
    if [[ -n "$cmd" ]]; then
        local result
        result=$(run_validation_command "$task_dir" "$cmd")
        results+=("$result")
        if echo "$result" | jq -e '.passed == false' > /dev/null 2>&1; then
            all_passed=false
        fi
    fi

    # Run lint check
    local lint_cmd
    lint_cmd=$(echo "$validation_json" | jq -r '.lint // empty' 2>/dev/null || echo '')
    if [[ -n "$lint_cmd" ]]; then
        local result
        result=$(run_lint_check "$task_dir" "$lint_cmd")
        results+=("$result")
        # Note: lint warnings don't affect all_passed
    fi

    # Run test check
    local test_cmd
    test_cmd=$(echo "$validation_json" | jq -r '.test // empty' 2>/dev/null || echo '')
    if [[ -n "$test_cmd" ]]; then
        local result
        result=$(run_test_check "$task_dir" "$test_cmd")
        results+=("$result")
        if echo "$result" | jq -e '.passed == false' > /dev/null 2>&1; then
            all_passed=false
        fi
    fi

    # Check minimum quality score
    local min_score
    min_score=$(echo "$validation_json" | jq -r '.min_quality_score // empty' 2>/dev/null || echo '')
    if [[ -n "$min_score" && "$min_score" != "null" ]]; then
        local result
        result=$(check_min_quality_score "$task_dir" "$min_score")
        results+=("$result")
        if echo "$result" | jq -e '.passed == false' > /dev/null 2>&1; then
            all_passed=false
        fi
    fi

    # Combine results
    local checks_json
    if [[ ${#results[@]} -eq 0 ]]; then
        checks_json="[]"
    else
        checks_json=$(printf '%s\n' "${results[@]}" | jq -s '.')
    fi

    if [[ "$all_passed" == "true" ]]; then
        log_gate "All quality gates PASSED"
        jq -n --argjson checks "$checks_json" '{"passed": true, "checks": $checks}'
        return 0
    else
        log_gate "Quality gates FAILED"
        jq -n --argjson checks "$checks_json" '{"passed": false, "checks": $checks}'
        return 1
    fi
}

# Export functions for use in other scripts
export -f log_gate
export -f check_files_exist
export -f run_validation_command
export -f run_lint_check
export -f run_test_check
export -f check_min_quality_score
export -f run_quality_gates
