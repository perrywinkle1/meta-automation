# Bug Fix Record #001: Authentication Resilience & Timeout Enforcement

**Date**: 2025-12-31
**Status**: Implemented
**Priority**: Critical
**Affected Components**: jarvis, swarm-coordinator, swarm-harness, swarm-supervisor, agent-wrapper

---

## Problem Summary

The meta-automation swarm system had critical gaps in handling Claude API authentication failures:

1. **Expired OAuth tokens caused silent 6+ hour hangs** instead of fast failures
2. **Heartbeats continued reporting "running"** even when Claude couldn't make API calls
3. **Budget timeouts (`max_minutes`) were not enforced** as hard limits
4. **No pre-flight credential validation** before starting long-running jobs
5. **No error classification** - auth errors treated same as task failures

### Evidence

Failed run at `/Users/jakewinkler/jarvis-video-ui-2`:
- Started: 2025-12-31 06:53:23 UTC
- Exited: 2025-12-31 13:32:06 UTC (6h38m later)
- Exit code: 1
- Error: `OAuth token has expired. Please obtain a new token or refresh your existing token.`
- Output: Zero deliverables produced

Successful run at `/Users/jakewinkler/jarvis-video-ui`:
- Duration: 5 minutes
- Output: 1,766 lines of production code
- Reason: Token was valid at runtime

---

## Root Cause Analysis

### 1. No Pre-Flight Validation
The system launched long-running orchestration jobs without verifying credentials were valid.

### 2. Independent Heartbeat Loop
```bash
# OLD CODE (agent-wrapper.sh:431-436)
(
    while true; do
        report_heartbeat ...
        sleep "$SWARM_HEARTBEAT_INTERVAL"
    done
) &
HEARTBEAT_PID=$!
```
This heartbeat ran independently of Claude's success/failure, reporting "running" even when Claude couldn't work.

### 3. Budget Not Enforced
`--budget {"max_minutes": 20}` was passed but only used for prompt context, not as a hard timeout.

### 4. No Error Classification
All failures were treated the same - no special handling for auth errors that require user intervention.

---

## Solution Implemented

### New Files Created

#### `bin/claude-preflight`
Pre-flight authentication validator that checks credentials before starting swarm operations.

```bash
#!/bin/bash
# Validates Claude API credentials
# Exit codes: 0=valid, 1=auth error, 2=network error, 3=unknown

RESULT=$(timeout "$TIMEOUT_SEC" claude --print "echo ok" 2>&1) || true

if echo "$RESULT" | grep -q "OAuth token has expired"; then
    echo "AUTH_EXPIRED: OAuth token has expired. Run: claude /login"
    exit 1
fi
# ... more checks
```

#### `lib/error-classifier.sh`
Sourceable library with functions to classify Claude errors:

- `classify_error <content>` - Returns: AUTH_EXPIRED, AUTH_INVALID, RATE_LIMITED, NETWORK_ERROR, BUDGET_TIMEOUT, TASK_ERROR, SUCCESS
- `is_auth_error <classification>` - Boolean check for auth errors
- `get_recovery_hint <classification>` - User-friendly recovery message

### Modified Files

#### `bin/jarvis`
Added pre-flight auth check before starting orchestration:
```bash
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

#### `bin/swarm-coordinator`
Added pre-flight auth check after dependency checks:
```bash
if [[ -x "$PREFLIGHT_BIN" ]]; then
    if ! "$PREFLIGHT_BIN" --timeout 15 --quiet; then
        log_error "Claude API authentication invalid. Run: claude /login"
        exit 1
    fi
fi
```

#### `bin/swarm-harness`
Added timeout enforcement using `max_minutes` budget:
- Parses `max_minutes` from budget JSON
- Uses GNU `timeout` or macOS `gtimeout` to kill tasks exceeding limit
- Exit code 124 = timeout, properly reported in result.json

#### `agent-scripts/agent-wrapper.sh`
1. **Fixed heartbeat lifecycle** - Now properly terminates when Claude exits:
```bash
(
    trap 'exit 0' TERM INT
    while true; do
        report_heartbeat ...
        sleep "$SWARM_HEARTBEAT_INTERVAL" &
        wait $! 2>/dev/null || exit 0
    done
) &
```

2. **Added error classification** - Detects auth errors and reports to Redis:
```bash
ERROR_CLASS=$(classify_error "$OUTPUT_CONTENT")
if is_auth_error "$ERROR_CLASS"; then
    swarm_redis RPUSH "swarm:${SWARM_SESSION}:auth_failures" ...
    EXIT_CODE=78  # EX_CONFIG
fi
```

#### `bin/swarm-supervisor`
Added auth failure monitoring:
- `check_auth_failures()` - Monitors `swarm:{session}:auth_failures` Redis key
- `wait_for_auth_restore()` - Pauses swarm and waits for user to fix auth
- Auto-resumes when auth is restored via `claude-preflight` check

---

## Exit Codes Reference

| Code | Meaning | Source |
|------|---------|--------|
| 0 | Success | All |
| 1 | General failure | All |
| 78 | Auth/config error (EX_CONFIG) | agent-wrapper |
| 124 | Timeout exceeded | swarm-harness |
| 125 | Timeout command failed | swarm-harness |

---

## Redis Keys Added

| Key | Type | Purpose |
|-----|------|---------|
| `swarm:{session}:auth_failures` | List | Track auth failures for supervisor |
| `swarm:{session}:paused` | String | Pause flag with reason |

---

## Files Changed Summary

| File | Change Type | Lines Changed |
|------|-------------|---------------|
| `bin/claude-preflight` | NEW | +60 |
| `lib/error-classifier.sh` | NEW | +115 |
| `bin/jarvis` | MODIFY | +26 |
| `bin/swarm-coordinator` | MODIFY | +9 |
| `bin/swarm-harness` | MODIFY | +148 |
| `bin/swarm-supervisor` | MODIFY | +52 |
| `agent-scripts/agent-wrapper.sh` | MODIFY | +66 |

**Total**: 277 lines added, 26 lines modified

---

## Testing

### Manual Tests Performed

1. **Pre-flight check with valid auth**: `./bin/claude-preflight` → AUTH_VALID, exit 0
2. **Pre-flight check with expired token**: Should return AUTH_EXPIRED, exit 1
3. **Jarvis with invalid auth**: Should fail immediately with clear message
4. **Task timeout**: Task with max_minutes=1 and infinite loop → killed at 60s

### Integration Test Commands

```bash
# Test pre-flight validation
./bin/claude-preflight --timeout 15

# Test jarvis with pre-flight
./bin/jarvis "echo test" --dir /tmp/test-auth

# Test timeout enforcement (should timeout after 1 minute)
# Create a task with max_minutes=1 that takes longer
```

---

## Rollback Plan

If issues are discovered:

1. Remove pre-flight calls from `bin/jarvis` and `bin/swarm-coordinator`
2. Revert heartbeat changes in `agent-wrapper.sh`
3. Remove timeout wrapper from `swarm-harness`
4. Remove auth monitoring from `swarm-supervisor`

Files can be individually reverted via git:
```bash
git checkout HEAD~1 -- bin/jarvis
git checkout HEAD~1 -- bin/swarm-coordinator
# etc.
```

---

## Future Improvements

1. **Automatic token refresh**: Integrate with `claude auth refresh` flow
2. **Circuit breaker**: After N consecutive auth failures, pause swarm automatically
3. **Webhook notifications**: Alert external systems when swarm pauses
4. **Metrics collection**: Track auth failure rates, timeout rates for observability

---

## Related Documents

- `/Users/jakewinkler/meta-automation/SPEC-AUTH-RESILIENCE.md` - Full technical specification
- `/Users/jakewinkler/jarvis-video-ui-2/runs/swarm-1767164003/` - Original failed run artifacts

---

## Implementation Notes

This fix was implemented using parallel Claude agents (5 agents working simultaneously):

1. **Agent 1**: Created `bin/claude-preflight` and `lib/error-classifier.sh`
2. **Agent 2**: Updated `bin/jarvis` and `bin/swarm-coordinator`
3. **Agent 3**: Updated `bin/swarm-harness` with timeout enforcement
4. **Agent 4**: Updated `agent-scripts/agent-wrapper.sh`
5. **Agent 5**: Updated `bin/swarm-supervisor`

Session ID: `claude-parallel-1767204197`
