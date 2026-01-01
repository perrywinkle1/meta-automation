# Durable Swarm Architecture Review

**Date:** 2025-12-31
**Reviewer:** Agent 7 (Architecture Reviewer)
**Scope:** SPEC-DURABLE-SWARM.md + Implementation in `dbos/`, `lib/`, `bin/`

---

## 1. Executive Summary

The Durable Swarm specification proposes an ambitious integration of four capabilities: parallel agents, durable execution (DBOS), self-improvement (Reflexion), and shared memory (ChromaDB + Redis). While the vision is compelling, **the current implementation gap is substantial**: the existing code provides only single-agent DBOS workflows, not the swarm orchestration described in the spec. The architecture attempts to unite too many paradigms (Python DBOS, bash shell scripts, Redis coordination, ChromaDB MCP, subprocess spawning) creating a system that is **difficult to reason about, test, and operate**. Before proceeding with implementation, the architecture should be simplified and the integration boundaries clarified.

**Verdict:** The spec describes a well-designed system. The current implementation is a partial prototype. Bridging the gap requires significant rearchitecting, not just feature addition.

---

## 2. Architecture Diagram (Actual Implementation)

```
                         ┌──────────────────────────────────────┐
                         │          User Request                │
                         └──────────────────┬───────────────────┘
                                            │
                    ┌───────────────────────┼───────────────────────┐
                    │                       │                       │
                    ▼                       ▼                       ▼
           ┌────────────────┐     ┌─────────────────┐     ┌────────────────┐
           │  bin/jarvis    │     │  dbos/api.py    │     │ bin/swarm-     │
           │ (CLI entry)    │     │ (REST endpoint) │     │ harness        │
           └───────┬────────┘     └────────┬────────┘     └───────┬────────┘
                   │                       │                      │
                   │                       ▼                      │
                   │              ┌────────────────┐              │
                   │              │ workflows.py   │              │
                   │              │ (DBOS single   │              │
                   │              │  job workflow) │              │
                   │              └────────┬───────┘              │
                   │                       │                      │
                   │    ┌──────────────────┼──────────────────┐   │
                   │    │                  │                  │   │
                   ▼    ▼                  ▼                  ▼   ▼
        ┌──────────────────┐     ┌────────────────┐     ┌──────────────────┐
        │ lib/reflector.sh │     │ lib/memory-    │     │ lib/quality-     │
        │ (post-task       │     │ retriever.sh   │     │ gate.sh          │
        │  reflection)     │     │ (pre-task      │     │ (validation)     │
        │                  │     │  context)      │     │                  │
        └────────┬─────────┘     └───────┬────────┘     └────────┬─────────┘
                 │                       │                       │
                 └───────────────────────┼───────────────────────┘
                                         │
                         ┌───────────────┴───────────────┐
                         ▼                               ▼
               ┌──────────────────┐             ┌────────────────┐
               │ MCP ChromaDB     │             │ Redis          │
               │ (via mcp-helpers │             │ (swarm state   │
               │  shell calls)    │             │  coordination) │
               └──────────────────┘             └────────────────┘
                         │
                         ▼
               ┌──────────────────┐
               │ Postgres         │
               │ (DBOS workflow   │
               │  checkpoints)    │
               └──────────────────┘
```

**Key observation:** The swarm orchestrator, execution planner, pattern broker, and agent workflows from the spec **do not exist**. What exists is a single-job DBOS workflow that calls shell scripts.

---

## 3. Strengths

### 3.1 Well-Defined Feature Flag System
The `lib/swarm-features.sh` provides a comprehensive, well-documented feature flag system with sensible defaults. This enables incremental adoption and easy debugging.

### 3.2 Reflexion-Based Self-Improvement Design
The three-tier memory model (episodes, patterns, procedures) mirrors the Reflexion paper architecture. The separation of concerns is clean:
- Episodes: Raw execution records
- Patterns: Generalized learnings
- Procedures: Evolved task-specific prompts

### 3.3 Quality Gate Framework
The `quality-gate.sh` is well-designed with multiple validation types (file existence, command execution, lint, tests, quality scores). The non-blocking lint design is pragmatic.

### 3.4 DBOS Workflow Structure
The single-job workflow in `workflows.py` demonstrates correct DBOS patterns:
- Each step is a `@DBOS.step()` for checkpointing
- Steps are pure functions with serializable inputs/outputs
- Recovery is implicit via DBOS's replay mechanism

### 3.5 Graceful Degradation Philosophy
The code consistently checks feature flags and fails gracefully when dependencies are unavailable (e.g., ChromaDB not running, MCP helpers missing).

---

## 4. Weaknesses

### 4.1 Critical: Spec-Implementation Gap
| Spec Component | Implementation Status |
|----------------|----------------------|
| SwarmOrchestrator | **Not implemented** |
| ExecutionPlan/DAG | **Not implemented** |
| PatternBroker (Redis pub/sub) | **Not implemented** |
| AgentWorkflow (per-agent) | **Not implemented** - only single job |
| Swarm API endpoints | **Not implemented** - only single job API |
| Task decomposition | **Not implemented** |
| Real-time pattern sharing | **Not implemented** |
| Parallel agent execution via DBOS | **Not implemented** |

**Risk:** If reviewers approve the spec thinking implementation is underway, resources may be allocated to features built on a non-existent foundation.

### 4.2 Language/Paradigm Fragmentation
The system uses:
- **Python** for DBOS workflows and FastAPI
- **Bash** for self-improvement layer, quality gates, memory operations
- **subprocess calls** to `claude` CLI from both Python and bash
- **MCP tools** called via `curl` in bash helpers

Each boundary is a potential failure point, logging inconsistency, and debugging nightmare. A single language (Python) would unify error handling, logging, and testing.

### 4.3 Shell Script Complexity
`memory-retriever.sh` (563 lines), `reflector.sh` (597 lines), `memory-core.sh` (563 lines) implement complex logic in bash:
- JSON manipulation via `jq` subprocess calls
- Error handling via exit codes and string matching
- No unit testing framework

These should be Python modules with proper testing.

### 4.4 Dual Persistence Without Coordination
```
Write Path:
  Pattern discovered → Redis pub/sub (immediate) → ChromaDB (durable)

Problem:
  If ChromaDB write fails after Redis publish, consumers believe
  pattern exists but it's lost on restart.
```

No transaction coordination between Redis and ChromaDB. The spec's "fallback to polling ChromaDB" doesn't address the write-side inconsistency.

### 4.5 Missing File Ownership Enforcement
The spec mentions "strict file ownership in decomposition" but:
- No code implements ownership tracking
- No locking mechanism exists
- Two agents could edit the same file simultaneously

---

## 5. Risks

### 5.1 Scalability Bottlenecks

| Component | Bottleneck Point | Failure Mode |
|-----------|------------------|--------------|
| Postgres (DBOS) | 10 agents × 8 steps × N swarms = heavy write load | Checkpoint latency → agent slowdown |
| ChromaDB | Every agent retrieves context pre-task | High similarity search load → timeout |
| Redis pub/sub | 1000s of pattern messages | Memory exhaustion if consumers lag |
| claude CLI | Each reflection calls Claude | API rate limits, cost explosion |

**100 concurrent swarms scenario:**
- 1000 agents (10 per swarm)
- 8000 DBOS checkpoints in flight
- 1000 ChromaDB queries simultaneously
- 1000 claude API calls for reflection

This will fail without significant infrastructure investment.

### 5.2 Single Points of Failure

| SPOF | Impact if Down | Mitigation in Spec |
|------|----------------|-------------------|
| Redis | Real-time sharing stops | "Fall back to polling" (not implemented) |
| ChromaDB | Memory/learning stops | None |
| Postgres | All workflows halt | Standard PG replication |
| claude CLI auth | All agents fail | Auth failure detection (implemented) |

### 5.3 Complexity Risk
A senior engineer joining this project would need to understand:
- DBOS durable execution model
- Reflexion memory architecture
- ChromaDB vector semantics
- Redis coordination patterns
- tmux-based parallel process management
- bash/Python integration patterns
- MCP tool calling
- Claude CLI usage

This is **too much cognitive load** for maintainability.

### 5.4 Testing Risk
- No integration tests for the DBOS → bash → MCP → ChromaDB path
- Shell scripts have no test coverage
- Failure scenarios (Redis down, ChromaDB slow) untested

---

## 6. Recommendations (Prioritized)

### P0: Establish Foundation Before Features

1. **Implement SwarmOrchestrator before anything else**
   - Without the orchestrator, there is no swarm
   - The current single-job workflow is a false foundation

2. **Consolidate to Python**
   - Rewrite `reflector.sh`, `memory-retriever.sh`, `memory-core.sh` as Python modules
   - Use `chromadb` Python client directly, not MCP
   - Unified logging, error handling, and testing

3. **Add integration tests**
   - Test DBOS workflow recovery
   - Test ChromaDB unavailable scenarios
   - Test Redis failure fallback

### P1: Simplify Architecture

4. **Remove Redis for MVP**
   - Real-time pattern sharing is a premature optimization
   - Polling ChromaDB every 30 seconds is sufficient for v1
   - Eliminates a SPOF and consistency headache

5. **Use DBOS for coordination, not Redis**
   - DBOS has built-in event handling and workflow communication
   - Leverage it instead of adding Redis complexity

6. **Consider Postgres for patterns**
   - ChromaDB for semantic search, Postgres for pattern metadata
   - Single database for operational simplicity

### P2: Add Operational Resilience

7. **Implement file ownership with locks**
   - Use filesystem locks or Postgres advisory locks
   - Prevent concurrent writes to same files

8. **Add circuit breakers**
   - Wrap ChromaDB calls in circuit breakers
   - Degrade gracefully when memory system is unavailable

9. **Implement pattern store cleanup**
   - Time-based eviction for old patterns
   - Confidence-based pruning for low-value patterns

### P3: Performance Optimization

10. **Batch ChromaDB operations**
    - Query once per swarm wave, not per agent
    - Share context retrieval results across agents in same wave

11. **Make reflection async/optional**
    - Don't block task completion on Claude reflection
    - Queue reflection for background processing

---

## 7. Alternative Approaches

### Alternative A: DBOS-Native Swarm
Instead of Redis + tmux + shell scripts:

```python
@DBOS.workflow()
def swarm_orchestrator(job: SwarmJob):
    subtasks = decompose(job)

    # DBOS handles parallelism natively
    results = DBOS.parallel([
        agent_workflow(subtask) for subtask in subtasks
    ])

    # Communication via DBOS messaging
    DBOS.send_message("patterns", pattern)

    return aggregate(results)
```

**Pros:** Single paradigm, unified state, built-in recovery
**Cons:** Less flexible than Redis pub/sub

### Alternative B: Celery + PostgreSQL
Replace custom orchestration with battle-tested tooling:

```python
# Celery for parallel task execution
@celery.task
def agent_task(subtask):
    ...

# PostgreSQL for patterns (with pgvector)
# No ChromaDB, no Redis
```

**Pros:** Production-proven, excellent monitoring, scalable
**Cons:** Learning curve, different paradigm than DBOS

### Alternative C: Temporal.io
Enterprise-grade durable execution:

```python
@workflow.defn
class SwarmWorkflow:
    @workflow.run
    async def run(self, job):
        # Built-in parallelism, retries, timeouts
        # Visual debugging, observability
        ...
```

**Pros:** Battle-tested, excellent observability, handles all edge cases
**Cons:** Operational overhead, learning curve

---

## 8. Decision Log

| Decision | Rationale | Trade-off |
|----------|-----------|-----------|
| DBOS for durability | First-class Python support, simpler than Temporal | Less mature ecosystem |
| ChromaDB for vectors | Easy setup, MCP integration | Not production-grade |
| Redis for real-time | Fast pub/sub, low latency | Additional SPOF |
| Bash for self-improvement | Quick iteration, leverage existing scripts | Hard to test, fragile |
| Three-tier memory | Mirrors Reflexion architecture | Complexity overhead |
| File-based validation | Works without external services | State split from workflows |

### Recommended Decision Changes

| Current Decision | Recommended Change | Reason |
|------------------|-------------------|--------|
| Redis pub/sub | Remove for v1 | Premature optimization |
| Bash scripts | Rewrite in Python | Testability, error handling |
| MCP ChromaDB | Direct Python client | Remove indirection layer |
| Parallel via tmux | Parallel via DBOS | Unified paradigm |

---

## 9. Conclusion

The Durable Swarm specification describes a thoughtful, well-architected system. However, **the current codebase does not implement this specification**. What exists is a single-agent DBOS workflow wrapped in shell scripts, with a tmux-based parallel execution system that is not integrated with DBOS.

Before investing in features like real-time pattern sharing or adaptive parallelism, the team should:

1. **Acknowledge the gap** between spec and implementation
2. **Build the core orchestrator** in Python, not bash
3. **Simplify to one paradigm** (preferably pure Python/DBOS)
4. **Add tests** before adding features

The vision is sound. The implementation path needs a reset.

---

## Appendix: File Inventory

| File | LOC | Purpose | Recommendation |
|------|-----|---------|----------------|
| `dbos/workflows.py` | 444 | Single-job DBOS workflow | Extend to swarm |
| `dbos/api.py` | 309 | FastAPI endpoints | Add swarm endpoints |
| `dbos/models.py` | 96 | Pydantic models | Add swarm models |
| `lib/reflector.sh` | 597 | Post-task reflection | Rewrite in Python |
| `lib/memory-retriever.sh` | 563 | Pre-task context | Rewrite in Python |
| `lib/memory-core.sh` | 563 | ChromaDB operations | Rewrite in Python |
| `lib/quality-gate.sh` | 324 | Validation framework | Keep or port to Python |
| `lib/swarm-features.sh` | 210 | Feature flags | Keep |
| `bin/swarm-harness` | 657 | Task execution wrapper | Integrate with DBOS |
| `bin/swarm-supervisor` | 185 | Swarm coordination | Replace with DBOS orchestrator |

**Total shell script lines in self-improvement layer:** ~2,000
**Recommended: Consolidate to ~500 lines of Python**
