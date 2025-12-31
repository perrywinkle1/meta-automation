# Spec: Authentication Resilience & Timeout Enforcement

## Problem Statement

The meta-automation swarm system has critical gaps in handling Claude API authentication failures:

1. **Expired OAuth tokens cause silent 6+ hour hangs** instead of fast failures
2. **Heartbeats continue reporting "running"** even when Claude cannot make API calls
3. **Budget timeouts (`max_minutes`) are not enforced** as hard limits
4. **No pre-flight credential validation** before starting long-running jobs
5. **No error classification** - auth errors treated same as task failures

## Success Criteria

- [ ] Pre-flight auth check validates credentials before swarm starts
- [ ] Tasks exceeding `max_minutes` are terminated with clear error
- [ ] Auth errors (401) cause immediate task failure with specific error code
- [ ] Heartbeat stops when Claude process exits (success or failure)
- [ ] Supervisor detects auth failures and can pause/abort swarm
- [ ] Clear error messages guide user to resolution (`/login`)

---

## Implementation Plan

### 1. Pre-Flight Auth Check (`bin/claude-preflight`)

**Purpose**: Validate Claude API credentials before starting any swarm operation.

**Location**: New file `bin/claude-preflight`

**Interface**:
```bash
claude-preflight [--timeout <seconds>] [--quiet]
# Exit codes:
#   0 = auth valid
#   1 = auth expired/invalid
#   2 = network error
#   3 = unknown error
```

**Implementation**:
```bash
#!/bin/bash
# Attempt a minimal Claude API call to validate auth
# Use claude with a tiny prompt and --max-turns 1
# Parse output for auth errors

TIMEOUT="${1:-10}"
RESULT=$(timeout "$TIMEOUT" claude --print "echo ok" 2>&1)

if echo "$RESULT" | grep -q "OAuth token has expired"; then
    echo "AUTH_EXPIRED"
    exit 1
fi

if echo "$RESULT" | grep -q "authentication_error"; then
    echo "AUTH_INVALID"
    exit 1
fi

if echo "$RESULT" | grep -q "ok"; then
    echo "AUTH_VALID"
    exit 0
fi

echo "AUTH_UNKNOWN: $RESULT"
exit 3
```

**Integration Points**:
- Called by `bin/jarvis` before generating tasks
- Called by `bin/swarm-coordinator` before initializing Redis
- Can be called manually: `./bin/claude-preflight`

---

### 2. Budget Timeout Enforcement (`bin/swarm-harness`)

**Purpose**: Kill tasks that exceed their `max_minutes` budget.

**Current State**: `--budget` is passed but only used for context injection.

**Changes to `bin/swarm-harness`**:

```bash
# Parse budget JSON for max_minutes
MAX_MINUTES=$(echo "$BUDGET_JSON" | jq -r '.max_minutes // 0')
TIMEOUT_SECONDS=$((MAX_MINUTES * 60))

# If timeout specified, wrap Claude execution
if [[ "$TIMEOUT_SECONDS" -gt 0 ]]; then
    timeout --signal=TERM --kill-after=30 "$TIMEOUT_SECONDS" "${CLAUDE_CMD[@]}" < "$PROMPT_FILE"
    EXIT_CODE=$?
    if [[ $EXIT_CODE -eq 124 ]]; then
        echo "BUDGET_TIMEOUT: Task exceeded max_minutes=$MAX_MINUTES" >&2
        # Write timeout result
        jq -n --arg reason "budget_timeout" --argjson minutes "$MAX_MINUTES" \
            '{status: "failed", reason: $reason, max_minutes: $minutes}' > "$RESULT_FILE"
    fi
else
    "${CLAUDE_CMD[@]}" < "$PROMPT_FILE"
    EXIT_CODE=$?
fi
```

**Exit Codes**:
- `124` = timeout (from `timeout` command)
- `125` = timeout command itself failed
- Other = Claude's exit code

---

### 3. Auth-Aware Error Detection (`lib/error-classifier.sh`)

**Purpose**: Classify errors from Claude output to enable appropriate handling.

**Location**: New file `lib/error-classifier.sh`

**Interface**:
```bash
source lib/error-classifier.sh

classify_error "$stderr_content"
# Returns one of:
#   AUTH_EXPIRED
#   AUTH_INVALID
#   RATE_LIMITED
#   NETWORK_ERROR
#   TASK_ERROR
#   SUCCESS
```

**Implementation**:
```bash
#!/bin/bash

classify_error() {
    local content="$1"

    if echo "$content" | grep -q "OAuth token has expired"; then
        echo "AUTH_EXPIRED"
        return 1
    fi

    if echo "$content" | grep -q "authentication_error"; then
        echo "AUTH_INVALID"
        return 1
    fi

    if echo "$content" | grep -q "rate_limit"; then
        echo "RATE_LIMITED"
        return 2
    fi

    if echo "$content" | grep -q -E "(ECONNREFUSED|ETIMEDOUT|getaddrinfo)"; then
        echo "NETWORK_ERROR"
        return 3
    fi

    echo "TASK_ERROR"
    return 0
}

is_auth_error() {
    local classification="$1"
    [[ "$classification" == "AUTH_EXPIRED" || "$classification" == "AUTH_INVALID" ]]
}

get_recovery_hint() {
    local classification="$1"
    case "$classification" in
        AUTH_EXPIRED|AUTH_INVALID)
            echo "Run: claude /login"
            ;;
        RATE_LIMITED)
            echo "Wait and retry, or reduce concurrency"
            ;;
        NETWORK_ERROR)
            echo "Check network connectivity to api.anthropic.com"
            ;;
        *)
            echo "Check task logs for details"
            ;;
    esac
}
```

---

### 4. Heartbeat Lifecycle Fix (`agent-scripts/agent-wrapper.sh`)

**Problem**: Heartbeat loop runs independently of Claude process.

**Current Code** (lines 431-436):
```bash
(
    while true; do
        report_heartbeat ...
        sleep "$SWARM_HEARTBEAT_INTERVAL"
    done
) &
HEARTBEAT_PID=$!
```

**Fixed Code**:
```bash
# Create a named pipe to signal heartbeat termination
HEARTBEAT_PIPE=$(mktemp -u)
mkfifo "$HEARTBEAT_PIPE"

(
    while true; do
        # Check if parent process wants us to stop
        if read -t 0 <> "$HEARTBEAT_PIPE" 2>/dev/null; then
            break
        fi
        report_heartbeat "$SWARM_SESSION" "$SWARM_AGENT_ID" "$SWARM_TASK_NAME" "running"
        sleep "$SWARM_HEARTBEAT_INTERVAL"
    done
    rm -f "$HEARTBEAT_PIPE"
) &
HEARTBEAT_PID=$!

# ... run Claude ...

# Signal heartbeat to stop (non-blocking write)
echo "stop" > "$HEARTBEAT_PIPE" 2>/dev/null || true
kill "$HEARTBEAT_PID" 2>/dev/null || true
wait "$HEARTBEAT_PID" 2>/dev/null || true
rm -f "$HEARTBEAT_PIPE"
```

**Alternative (simpler)**: Use process group and trap:
```bash
# Run heartbeat with explicit exit condition
(
    trap 'exit 0' TERM
    while true; do
        report_heartbeat ...
        sleep "$SWARM_HEARTBEAT_INTERVAL" &
        wait $!  # Interruptible sleep
    done
) &
HEARTBEAT_PID=$!

# ... run Claude ...

# Clean termination
kill "$HEARTBEAT_PID" 2>/dev/null
wait "$HEARTBEAT_PID" 2>/dev/null || true
```

---

### 5. Fast-Fail on Auth Errors (`agent-scripts/agent-wrapper.sh`)

**Purpose**: Detect auth errors immediately after Claude exits and report appropriately.

**Changes after Claude execution**:
```bash
# After Claude exits, classify the error
source "$SCRIPT_DIR/../lib/error-classifier.sh"

STDERR_CONTENT=""
if [[ -f "$OUTPUT_FILE" ]]; then
    STDERR_CONTENT=$(cat "$OUTPUT_FILE")
fi

ERROR_CLASS=$(classify_error "$STDERR_CONTENT")

if is_auth_error "$ERROR_CLASS"; then
    RECOVERY_HINT=$(get_recovery_hint "$ERROR_CLASS")
    echo "AUTH_FAILURE: $ERROR_CLASS - $RECOVERY_HINT" >&2

    # Report auth failure to Redis for supervisor
    swarm_redis RPUSH "swarm:${SWARM_SESSION}:auth_failures" \
        "$(jq -n --arg agent "$SWARM_AGENT_ID" --arg task "$SWARM_TASK_NAME" \
                 --arg error "$ERROR_CLASS" --arg hint "$RECOVERY_HINT" \
                 '{agent: $agent, task: $task, error: $error, hint: $hint, ts: now}')" \
        >/dev/null

    # Use special exit code for auth failures
    EXIT_CODE=78  # EX_CONFIG from sysexits.h
fi
```

---

### 6. Supervisor Auth Monitoring (`bin/swarm-supervisor`)

**Purpose**: Watch for auth failures and pause swarm if detected.

**New monitoring in supervisor loop**:
```bash
check_auth_failures() {
    local session="$1"
    local auth_failures
    auth_failures=$(swarm_redis LLEN "swarm:${session}:auth_failures" 2>/dev/null || echo "0")

    if [[ "$auth_failures" -gt 0 ]]; then
        echo "WARNING: $auth_failures auth failure(s) detected" >&2

        # Get the most recent failure
        local latest
        latest=$(swarm_redis LINDEX "swarm:${session}:auth_failures" -1 2>/dev/null)
        local hint
        hint=$(echo "$latest" | jq -r '.hint // "Run: claude /login"')

        echo "SWARM_PAUSED: Authentication failure. $hint" >&2

        # Set pause flag
        swarm_redis SET "swarm:${session}:paused" "auth_failure" >/dev/null

        return 1
    fi
    return 0
}

# In main loop:
if ! check_auth_failures "$SESSION"; then
    # Wait for user intervention or token refresh
    echo "Swarm paused. Waiting for auth to be restored..."
    while [[ $(swarm_redis GET "swarm:${SESSION}:paused") == "auth_failure" ]]; do
        sleep 10
        # Check if auth is now valid
        if claude-preflight --quiet; then
            swarm_redis DEL "swarm:${SESSION}:paused" >/dev/null
            swarm_redis DEL "swarm:${SESSION}:auth_failures" >/dev/null
            echo "Auth restored. Resuming swarm."
            break
        fi
    done
fi
```

---

### 7. Integration: Update `bin/jarvis`

**Add pre-flight check before starting**:
```bash
# After argument parsing, before creating tasks file:

JARVIS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREFLIGHT_BIN="$JARVIS_DIR/claude-preflight"

if [[ -x "$PREFLIGHT_BIN" ]]; then
    echo "Validating Claude API credentials..."
    if ! "$PREFLIGHT_BIN" --timeout 15; then
        echo "ERROR: Claude API authentication failed." >&2
        echo "Please run: claude /login" >&2
        exit 1
    fi
    echo "Credentials valid."
fi
```

---

### 8. Integration: Update `bin/swarm-coordinator`

**Add pre-flight check and timeout propagation**:
```bash
# At start of coordinator:
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREFLIGHT_BIN="$SCRIPT_DIR/claude-preflight"

if [[ -x "$PREFLIGHT_BIN" ]]; then
    if ! "$PREFLIGHT_BIN" --timeout 15 --quiet; then
        echo "ERROR: Claude API authentication invalid. Run: claude /login" >&2
        exit 1
    fi
fi
```

---

## File Changes Summary

| File | Change Type | Description |
|------|-------------|-------------|
| `bin/claude-preflight` | NEW | Pre-flight auth validation |
| `lib/error-classifier.sh` | NEW | Error classification utilities |
| `bin/jarvis` | MODIFY | Add pre-flight check |
| `bin/swarm-coordinator` | MODIFY | Add pre-flight check |
| `bin/swarm-harness` | MODIFY | Add timeout enforcement |
| `bin/swarm-supervisor` | MODIFY | Add auth failure monitoring |
| `agent-scripts/agent-wrapper.sh` | MODIFY | Fix heartbeat lifecycle, add error classification |

---

## Testing Plan

### Unit Tests

1. **claude-preflight**:
   - Test with valid credentials → exit 0
   - Test with expired token → exit 1
   - Test with network timeout → exit 2

2. **error-classifier.sh**:
   - Test AUTH_EXPIRED detection
   - Test RATE_LIMITED detection
   - Test NETWORK_ERROR detection

3. **swarm-harness timeout**:
   - Task with max_minutes=1, sleep 90s → should be killed at 60s
   - Task with no max_minutes → should run indefinitely

### Integration Tests

1. **Full flow with valid auth**:
   - `jarvis "echo test" --dir /tmp/test` → should succeed

2. **Pre-flight rejection**:
   - Invalidate token, run jarvis → should fail immediately with clear message

3. **Mid-run auth expiration**:
   - Start long task, expire token mid-run → should fail fast, not hang

4. **Timeout enforcement**:
   - Task with max_minutes=1 doing infinite loop → killed at 60s

---

## Rollout Plan

1. **Phase 1**: Implement `claude-preflight` and `error-classifier.sh` (non-breaking)
2. **Phase 2**: Integrate pre-flight into `jarvis` and `swarm-coordinator`
3. **Phase 3**: Add timeout enforcement to `swarm-harness`
4. **Phase 4**: Fix heartbeat lifecycle in `agent-wrapper.sh`
5. **Phase 5**: Add auth monitoring to `swarm-supervisor`

Each phase can be tested independently before proceeding.

---

## Exit Codes Reference

| Code | Meaning | Source |
|------|---------|--------|
| 0 | Success | All |
| 1 | General failure | All |
| 78 | Auth/config error | agent-wrapper (EX_CONFIG) |
| 124 | Timeout | swarm-harness (from `timeout`) |
| 125 | Timeout command failed | swarm-harness |

---

## Redis Keys Added

| Key | Type | Purpose |
|-----|------|---------|
| `swarm:{session}:auth_failures` | List | Track auth failures for supervisor |
| `swarm:{session}:paused` | String | Pause flag with reason |
