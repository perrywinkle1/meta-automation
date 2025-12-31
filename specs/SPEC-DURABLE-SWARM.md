# Durable Swarm Specification

## Overview

Transform Jarvis from a tmux-based parallel agent system to a **durable swarm** - parallel agents with crash recovery, shared learning, and coordinated execution. This combines the parallelism of the current swarm with DBOS durability and the Reflexion-based self-improvement layer.

## Novel Combination

This system uniquely combines:
1. **Parallel Agents** - Multiple agents working simultaneously
2. **Durable Execution** - Crash recovery via DBOS checkpointing
3. **Self-Improvement** - Reflexion-based learning from outcomes
4. **Shared Memory** - Agents share patterns in real-time during execution

No existing framework integrates all four.

---

## Architecture

```
┌─────────────────────────────────────────────────────────────────────────┐
│                           Durable Swarm                                  │
│  ┌─────────────────────────────────────────────────────────────────┐   │
│  │                    Swarm Orchestrator                            │   │
│  │  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐          │   │
│  │  │   Planner    │  │ Coordinator  │  │  Aggregator  │          │   │
│  │  │  (decompose) │  │  (schedule)  │  │  (combine)   │          │   │
│  │  └──────────────┘  └──────────────┘  └──────────────┘          │   │
│  └─────────────────────────────────────────────────────────────────┘   │
│                                │                                         │
│         ┌──────────────────────┼──────────────────────┐                │
│         ▼                      ▼                      ▼                │
│  ┌─────────────┐       ┌─────────────┐       ┌─────────────┐          │
│  │   Agent 1   │       │   Agent 2   │       │   Agent N   │          │
│  │  (DBOS wf)  │       │  (DBOS wf)  │       │  (DBOS wf)  │          │
│  │ ┌─────────┐ │       │ ┌─────────┐ │       │ ┌─────────┐ │          │
│  │ │Checkpt 1│ │       │ │Checkpt 1│ │       │ │Checkpt 1│ │          │
│  │ │Checkpt 2│ │       │ │Checkpt 2│ │       │ │Checkpt 2│ │          │
│  │ │   ...   │ │       │ │   ...   │ │       │ │   ...   │ │          │
│  │ └─────────┘ │       │ └─────────┘ │       │ └─────────┘ │          │
│  └─────────────┘       └─────────────┘       └─────────────┘          │
│         │                      │                      │                │
│         └──────────────────────┼──────────────────────┘                │
│                                ▼                                        │
│  ┌─────────────────────────────────────────────────────────────────┐   │
│  │                    Shared Memory Layer                           │   │
│  │  ┌────────────┐  ┌────────────┐  ┌────────────┐                 │   │
│  │  │  Episodes  │  │  Patterns  │  │ Procedures │   (ChromaDB)    │   │
│  │  └────────────┘  └────────────┘  └────────────┘                 │   │
│  └─────────────────────────────────────────────────────────────────┘   │
│                                                                         │
│  ┌─────────────────────────────────────────────────────────────────┐   │
│  │                    Postgres (DBOS State)                         │   │
│  │  ┌────────────┐  ┌────────────┐  ┌────────────┐                 │   │
│  │  │  Workflows │  │Checkpoints │  │   Events   │                 │   │
│  │  └────────────┘  └────────────┘  └────────────┘                 │   │
│  └─────────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────────┘
```

---

## Components

### 1. Swarm Orchestrator (New)

**File:** `dbos/swarm_orchestrator.py`

The brain of the durable swarm. Manages the full lifecycle of a swarm job.

```python
class SwarmOrchestrator:
    """
    Orchestrates parallel durable agent execution.

    Responsibilities:
    - Decompose complex tasks into subtasks
    - Schedule subtasks respecting dependencies
    - Monitor agent progress
    - Handle failures and retries
    - Aggregate results
    """

    @DBOS.workflow()
    def run_swarm(self, job: SwarmJob) -> SwarmResult:
        """Main durable workflow for swarm execution."""
        # Step 1: Analyze and decompose
        subtasks = self.step_decompose(job)

        # Step 2: Build execution plan (DAG)
        plan = self.step_build_plan(subtasks)

        # Step 3: Execute waves of parallel tasks
        results = self.step_execute_plan(plan)

        # Step 4: Aggregate and reflect
        final = self.step_aggregate(results)

        return final
```

#### Key Methods:

**step_decompose(job) -> List[SubTask]**
- Uses Claude to analyze task complexity
- Identifies parallelizable components
- Assigns file/directory ownership to avoid conflicts
- Returns list of independent subtasks

**step_build_plan(subtasks) -> ExecutionPlan**
- Analyzes dependencies between subtasks
- Groups into execution waves (wave 1 can all run parallel, wave 2 depends on wave 1, etc.)
- Estimates resource requirements

**step_execute_plan(plan) -> Dict[str, TaskResult]**
- For each wave, spawns parallel DBOS child workflows
- Monitors progress via DBOS APIs
- Handles failures: retry, reassign, or escalate
- Shares patterns between agents in real-time

**step_aggregate(results) -> SwarmResult**
- Combines outputs from all subtasks
- Runs integration validation
- Triggers swarm-level reflection

---

### 2. Agent Workflow (Enhanced)

**File:** `dbos/agent_workflow.py`

Individual agent execution as a durable workflow.

```python
@DBOS.workflow()
def agent_workflow(task: SubTask, swarm_context: SwarmContext) -> TaskResult:
    """
    Durable workflow for a single agent.

    Checkpoints after each step for crash recovery.
    """
    # Pre-task: Get context from shared memory + sibling agents
    context = step_retrieve_context(task, swarm_context)

    # Inject patterns from other agents in this swarm
    sibling_patterns = step_get_sibling_patterns(swarm_context)

    # Generate enhanced prompt
    prompt = step_generate_prompt(task, context, sibling_patterns)

    # Execute (the actual Claude work)
    result = step_execute_agent(prompt, task)

    # Post-task: Reflect and share learnings
    reflection = step_reflect(task, result)

    # Broadcast patterns to siblings (real-time sharing)
    step_broadcast_patterns(reflection.patterns, swarm_context)

    return result
```

#### Crash Recovery:

If the agent crashes at step 3 (generate_prompt):
1. DBOS detects workflow stopped
2. On restart, DBOS replays from last checkpoint
3. Steps 1-2 are skipped (already completed)
4. Execution resumes at step 3

---

### 3. Real-Time Pattern Sharing

**File:** `dbos/pattern_broker.py`

Enables agents to share discoveries during execution, not just after.

```python
class PatternBroker:
    """
    Real-time pattern sharing between swarm agents.

    Uses Redis pub/sub for immediate broadcast.
    Persists to ChromaDB for durability.
    """

    def broadcast(self, pattern: Pattern, swarm_id: str):
        """Share a pattern with all agents in this swarm."""
        # Immediate: Redis pub/sub
        redis.publish(f"swarm:{swarm_id}:patterns", pattern.json())

        # Durable: ChromaDB
        store_pattern(pattern)

    def subscribe(self, swarm_id: str) -> AsyncIterator[Pattern]:
        """Listen for patterns from sibling agents."""
        async for msg in redis.subscribe(f"swarm:{swarm_id}:patterns"):
            yield Pattern.parse(msg)
```

**Why This Matters:**
- Agent 1 discovers "use pytest-asyncio for async tests"
- Immediately broadcasts to swarm
- Agent 3 (about to write tests) receives pattern
- Agent 3 uses pytest-asyncio from the start
- No duplicate discovery, faster execution

---

### 4. Execution Plan & Dependencies

**File:** `dbos/execution_plan.py`

```python
@dataclass
class SubTask:
    id: str
    name: str
    prompt: str
    owner_files: List[str]      # Files this agent owns
    depends_on: List[str]       # Task IDs that must complete first
    priority: int               # Higher = earlier in wave
    estimated_minutes: int

@dataclass
class ExecutionPlan:
    waves: List[List[SubTask]]  # Grouped by dependency level

    def get_ready_tasks(self, completed: Set[str]) -> List[SubTask]:
        """Return tasks whose dependencies are all satisfied."""
        ...
```

**Dependency Types:**
1. **Hard dependency**: Task B needs Task A's output file
2. **Soft dependency**: Task B benefits from Task A's patterns but can start without
3. **No dependency**: Fully parallel

---

### 5. Swarm API Endpoints

**File:** `dbos/swarm_api.py`

```python
@app.post("/swarm")
async def create_swarm(job: SwarmJobRequest) -> SwarmJobResponse:
    """Submit a complex job for swarm execution."""

@app.get("/swarm/{swarm_id}")
async def get_swarm_status(swarm_id: str) -> SwarmStatus:
    """Get status of all agents in a swarm."""

@app.get("/swarm/{swarm_id}/agents")
async def get_agent_statuses(swarm_id: str) -> List[AgentStatus]:
    """Get detailed status of each agent."""

@app.post("/swarm/{swarm_id}/cancel")
async def cancel_swarm(swarm_id: str) -> CancelResult:
    """Cancel all running agents in a swarm."""

@app.get("/swarm/{swarm_id}/patterns")
async def get_swarm_patterns(swarm_id: str) -> List[Pattern]:
    """Get all patterns discovered by this swarm."""
```

---

### 6. CLI Integration

**File:** `bin/jarvis` (modified)

```bash
# Unified CLI with mode selection
jarvis "build a web app"                    # Default: durable swarm
jarvis --legacy "build a web app"           # Fallback: tmux swarm
jarvis --single "fix this bug"              # Single agent, no decomposition

# Swarm management
jarvis status                               # Show running swarms
jarvis status <swarm_id>                    # Detailed swarm status
jarvis cancel <swarm_id>                    # Cancel a swarm
jarvis logs <swarm_id>                      # Stream swarm logs
jarvis logs <swarm_id> --agent <agent_id>   # Single agent logs
```

---

## Data Models

### SwarmJob

```python
class SwarmJob(BaseModel):
    id: str
    command: str                    # User's original request
    working_dir: str
    max_agents: int = 10            # Cap on parallelism
    max_minutes: int = 60           # Total swarm timeout
    decomposition_strategy: str = "auto"  # auto|manual|none

    # Learning settings
    enable_learning: bool = True
    share_patterns_realtime: bool = True

    # Validation
    validation: Optional[ValidationConfig]
```

### SwarmStatus

```python
class SwarmStatus(BaseModel):
    id: str
    status: Literal["planning", "running", "completed", "failed", "cancelled"]
    agents: List[AgentSummary]

    # Progress
    total_tasks: int
    completed_tasks: int
    failed_tasks: int

    # Timing
    started_at: datetime
    estimated_completion: Optional[datetime]

    # Learning
    patterns_discovered: int
    patterns_shared: int
```

### AgentSummary

```python
class AgentSummary(BaseModel):
    id: str
    name: str
    status: Literal["pending", "running", "completed", "failed", "retrying"]
    current_step: str
    progress_percent: int

    # Checkpointing
    last_checkpoint: datetime
    checkpoint_count: int

    # Learning
    patterns_contributed: int
    patterns_received: int
```

---

## Execution Flow

### Happy Path

```
User: jarvis "build a REST API with auth and tests"

1. [Orchestrator] Decompose into subtasks:
   - auth-service: "Implement JWT authentication"
   - api-routes: "Create REST endpoints"
   - database: "Set up Prisma schema"
   - tests: "Write pytest test suite"

2. [Orchestrator] Build plan:
   Wave 1: [database]           # No dependencies
   Wave 2: [auth-service, api-routes]  # Depend on database
   Wave 3: [tests]              # Depends on all above

3. [Orchestrator] Execute Wave 1:
   - Spawn agent_workflow(database)
   - Wait for completion
   - Checkpoint: Wave 1 done

4. [Orchestrator] Execute Wave 2 (parallel):
   - Spawn agent_workflow(auth-service)
   - Spawn agent_workflow(api-routes)
   - Both share patterns via broker
   - Wait for both
   - Checkpoint: Wave 2 done

5. [Orchestrator] Execute Wave 3:
   - Spawn agent_workflow(tests)
   - Tests can use patterns from auth + api
   - Wait for completion

6. [Orchestrator] Aggregate:
   - Combine all results
   - Run integration tests
   - Generate swarm reflection
   - Store learnings

7. Return: SwarmResult with all outputs
```

### Crash Recovery

```
Scenario: System crashes during Wave 2

State before crash:
- Wave 1: COMPLETED (checkpointed)
- auth-service: Step 3/5 (checkpointed)
- api-routes: Step 4/5 (checkpointed)

On restart:
1. DBOS detects incomplete swarm_workflow
2. Replays from last checkpoint (Wave 1 done)
3. Resumes auth-service from Step 3
4. Resumes api-routes from Step 4
5. Continues normally
```

---

## Feature Flags

Add to `lib/swarm-features.sh`:

```bash
# Durable Swarm
SWARM_FEATURE_DURABLE="${SWARM_FEATURE_DURABLE:-1}"           # Use DBOS execution
SWARM_FEATURE_REALTIME_SHARING="${SWARM_FEATURE_REALTIME_SHARING:-1}"  # Redis pattern broker
SWARM_MAX_PARALLEL_AGENTS="${SWARM_MAX_PARALLEL_AGENTS:-10}"  # Cap on agents
SWARM_CHECKPOINT_INTERVAL="${SWARM_CHECKPOINT_INTERVAL:-30}"  # Seconds between checkpoints
```

---

## Dependencies

### Required Services

```yaml
# docker-compose.yml additions
services:
  postgres:
    image: postgres:16-alpine
    # Already required for DBOS

  redis:
    image: redis:7-alpine
    ports:
      - "6379:6379"
    # NEW: For real-time pattern sharing

  chromadb:
    image: chromadb/chroma
    ports:
      - "8000:8000"
    # Already required for memory
```

### Python Dependencies

```
# requirements.txt additions
redis>=5.0.0
asyncio-redis>=0.16.0
```

---

## Implementation Tasks

### Phase 1: Core Orchestrator
1. Create `dbos/swarm_orchestrator.py` with main workflow
2. Create `dbos/execution_plan.py` with data models
3. Create `dbos/agent_workflow.py` (refactor from workflows.py)
4. Unit tests for decomposition and planning

### Phase 2: Pattern Broker
1. Create `dbos/pattern_broker.py` with Redis pub/sub
2. Integrate with agent_workflow
3. Create subscription handler in agents
4. Integration tests for real-time sharing

### Phase 3: API & CLI
1. Create `dbos/swarm_api.py` with new endpoints
2. Modify `bin/jarvis` for unified CLI
3. Add swarm management commands
4. API documentation

### Phase 4: Integration
1. Connect swarm to self-improvement layer
2. Ensure quality gates run per-agent and per-swarm
3. Add swarm-level reflection
4. End-to-end tests

### Phase 5: Hardening
1. Add circuit breakers for failing agents
2. Implement agent timeout handling
3. Add metrics and observability
4. Load testing

---

## Success Criteria

1. **Durability**: Swarm survives crash and resumes correctly
2. **Parallelism**: N agents run simultaneously (measured)
3. **Real-time sharing**: Pattern from Agent 1 reaches Agent 3 in <1s
4. **Learning**: Swarm 2 completes faster than Swarm 1 (same task type)
5. **API Complete**: All endpoints functional
6. **CLI Unified**: Single `jarvis` command with mode flags

---

## Risks & Mitigations

| Risk | Mitigation |
|------|------------|
| Redis SPOF | Fall back to polling ChromaDB |
| Agent conflicts on files | Strict file ownership in decomposition |
| Infinite retry loops | Max retry count + circuit breaker |
| Memory explosion | Cap patterns per swarm, prune old |
| Slow decomposition | Cache decomposition for similar tasks |

---

## Future Enhancements

1. **Adaptive parallelism**: Adjust agent count based on system load
2. **Agent specialization**: Some agents become "experts" at certain tasks
3. **Hierarchical swarms**: Swarms that spawn sub-swarms
4. **Human-in-the-loop**: Pause for approval on uncertain decisions
5. **Cost tracking**: Monitor Claude API spend per swarm
