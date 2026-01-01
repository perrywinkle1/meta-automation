"""
Agent Workflow - Durable workflow for a single swarm agent.

This module defines the durable DBOS workflow for individual agents in
the swarm. Each agent executes as an independent workflow with checkpointing
for crash recovery.

Key Features:
- 6 checkpointed steps for crash recovery
- Integration with memory-retriever.sh for context
- Integration with reflector.sh for learning
- Real-time pattern sharing with sibling agents via Redis
- File ownership enforcement to prevent conflicts

The workflow is spawned by the SwarmOrchestrator and can recover from
any crash by resuming from the last completed step.
"""
import os
import json
import logging
import shlex
import subprocess
import time
import tempfile
from dataclasses import dataclass, field, asdict
from datetime import datetime
from typing import Dict, Any, List, Optional, Literal
from dbos import DBOS

logger = logging.getLogger(__name__)

try:
    import redis
    REDIS_AVAILABLE = True
except ImportError:
    REDIS_AVAILABLE = False


# ============================================================================
# Data Models
# ============================================================================

@dataclass
class SubTask:
    """A subtask assigned to a single agent."""
    id: str
    name: str
    prompt: str
    working_dir: str
    owner_files: List[str] = field(default_factory=list)
    depends_on: List[str] = field(default_factory=list)
    priority: int = 0
    estimated_minutes: int = 15
    metadata: Dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> Dict[str, Any]:
        return asdict(self)

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> "SubTask":
        return cls(**data)


@dataclass
class SwarmContext:
    """Context for agent coordination within a swarm."""
    swarm_id: str
    wave_index: int
    sibling_task_ids: List[str] = field(default_factory=list)
    shared_patterns: List[Dict[str, Any]] = field(default_factory=list)
    redis_url: str = "redis://localhost:6379"
    pattern_channel: Optional[str] = None

    def __post_init__(self):
        if self.pattern_channel is None:
            self.pattern_channel = f"swarm:{self.swarm_id}:patterns"

    def to_dict(self) -> Dict[str, Any]:
        return asdict(self)

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> "SwarmContext":
        return cls(**data)


@dataclass
class TaskResult:
    """Result of an agent task execution."""
    task_id: str
    status: Literal["completed", "failed", "timeout"]
    output: str
    patterns_discovered: List[Dict[str, Any]] = field(default_factory=list)
    duration_seconds: float = 0.0
    checkpoint_count: int = 6
    exit_code: int = 0
    error: Optional[str] = None
    log_file: Optional[str] = None

    def to_dict(self) -> Dict[str, Any]:
        return asdict(self)


# ============================================================================
# Configuration
# ============================================================================

# Timeout for the main agent execution step (in seconds)
# Default: 30 minutes, configurable via environment
AGENT_EXECUTE_TIMEOUT = int(os.environ.get("AGENT_EXECUTE_TIMEOUT", "1800"))

# Timeout for memory retrieval (in seconds)
RETRIEVAL_TIMEOUT = int(os.environ.get("RETRIEVAL_TIMEOUT", "30"))

# Timeout for reflection (in seconds)
REFLECTION_TIMEOUT = int(os.environ.get("REFLECTION_TIMEOUT", "60"))

# Pattern subscription timeout (in seconds)
PATTERN_SUBSCRIBE_TIMEOUT = float(os.environ.get("PATTERN_SUBSCRIBE_TIMEOUT", "5.0"))

# Meta automation home directory
META_HOME = os.environ.get("META_AUTOMATION_HOME", os.path.expanduser("~/meta-automation"))


# ============================================================================
# Redis Pattern Broker Client
# ============================================================================

class PatternBrokerClient:
    """
    Client for interacting with the pattern broker via Redis.

    Handles pattern broadcasting and subscription for real-time
    sharing between sibling agents in a swarm.
    """

    def __init__(self, redis_url: str = "redis://localhost:6379"):
        self.redis_url = redis_url
        self._client: Optional["redis.Redis"] = None
        self._pubsub: Optional["redis.client.PubSub"] = None

    @property
    def client(self) -> Optional["redis.Redis"]:
        """Lazy initialization of Redis client."""
        if not REDIS_AVAILABLE:
            return None
        if self._client is None:
            try:
                self._client = redis.from_url(self.redis_url, decode_responses=True)
                # Test connection
                self._client.ping()
            except Exception:
                self._client = None
        return self._client

    def broadcast(self, pattern: Dict[str, Any], channel: str) -> bool:
        """Broadcast a pattern to all subscribers on the channel."""
        if self.client is None:
            return False
        try:
            self.client.publish(channel, json.dumps(pattern))
            return True
        except Exception:
            return False

    def get_recent_patterns(self, swarm_id: str, limit: int = 10) -> List[Dict[str, Any]]:
        """
        Get recently shared patterns for a swarm.

        Uses a Redis list to store patterns durably in addition to pub/sub.
        """
        if self.client is None:
            return []
        try:
            key = f"swarm:{swarm_id}:pattern_history"
            raw_patterns = self.client.lrange(key, 0, limit - 1)
            return [json.loads(p) for p in raw_patterns if p]
        except Exception:
            return []

    def store_pattern(self, pattern: Dict[str, Any], swarm_id: str, ttl: int = 3600) -> bool:
        """Store a pattern in the swarm's pattern history."""
        if self.client is None:
            return False
        try:
            key = f"swarm:{swarm_id}:pattern_history"
            self.client.lpush(key, json.dumps(pattern))
            self.client.ltrim(key, 0, 99)  # Keep last 100 patterns
            self.client.expire(key, ttl)
            return True
        except Exception:
            return False

    def close(self):
        """Close Redis connections."""
        if self._pubsub is not None:
            try:
                self._pubsub.close()
            except Exception:
                pass
        if self._client is not None:
            try:
                self._client.close()
            except Exception:
                pass


# ============================================================================
# DBOS Steps - Checkpointed operations
# ============================================================================

@DBOS.step()
def step_retrieve_context(task: Dict[str, Any], swarm_context: Dict[str, Any]) -> Dict[str, Any]:
    """
    Retrieve relevant context from memory for the task.

    Calls memory-retriever.sh to query ChromaDB for:
    - Similar past episodes (successful task executions)
    - Relevant patterns (learned techniques)
    - Task-specific procedures

    Returns context formatted for prompt injection.
    """
    subtask = SubTask.from_dict(task)
    retriever_script = os.path.join(META_HOME, "lib", "memory-retriever.sh")

    # Check feature flags
    if os.environ.get("SWARM_FEATURE_SELF_IMPROVEMENT", "1") != "1":
        return {
            "retrieved_context": "",
            "skipped": True,
            "reason": "self-improvement disabled"
        }

    if os.environ.get("SWARM_FEATURE_MEMORY_RETRIEVAL", "1") != "1":
        return {
            "retrieved_context": "",
            "skipped": True,
            "reason": "memory retrieval disabled"
        }

    if not os.path.isfile(retriever_script):
        return {
            "retrieved_context": "",
            "skipped": True,
            "reason": "memory-retriever.sh not found"
        }

    try:
        # Extract task type from metadata
        task_type = subtask.metadata.get("task_type", "general")

        # Use environment variables to safely pass user input (avoids shell injection)
        env = os.environ.copy()
        env['JARVIS_PROMPT'] = subtask.prompt
        env['JARVIS_TASK_TYPE'] = task_type

        result = subprocess.run(
            ["bash", "-c", f'source {shlex.quote(retriever_script)} && retrieve_context "$JARVIS_PROMPT" "$JARVIS_TASK_TYPE"'],
            capture_output=True,
            text=True,
            cwd=META_HOME,
            timeout=RETRIEVAL_TIMEOUT,
            env=env
        )

        return {
            "retrieved_context": result.stdout.strip() if result.returncode == 0 else "",
            "retrieval_error": result.stderr if result.returncode != 0 else None,
            "skipped": False
        }
    except subprocess.TimeoutExpired:
        return {
            "retrieved_context": "",
            "skipped": True,
            "reason": "retrieval timeout"
        }
    except Exception:
        logger.exception("Failed to retrieve context with traceback:")
        return {
            "retrieved_context": "",
            "skipped": True,
            "reason": "retrieval failed (see logs)"
        }


@DBOS.step()
def step_get_sibling_patterns(swarm_context: Dict[str, Any]) -> List[Dict[str, Any]]:
    """
    Get patterns shared by sibling agents in real-time.

    Queries Redis for recently shared patterns from agents in the same swarm.
    This enables agents to learn from each other during execution.

    Returns list of pattern objects with content, confidence, and source.
    """
    ctx = SwarmContext.from_dict(swarm_context)

    # Check if pattern broadcast feature is enabled
    if os.environ.get("SWARM_FEATURE_PATTERN_BROADCAST", "1") != "1":
        return []

    # Use shared patterns from context if provided (e.g., from orchestrator)
    if ctx.shared_patterns:
        return ctx.shared_patterns

    # Otherwise, query Redis for recent patterns
    broker = PatternBrokerClient(ctx.redis_url)
    try:
        patterns = broker.get_recent_patterns(ctx.swarm_id, limit=10)
        return patterns
    except Exception:
        return []
    finally:
        broker.close()


@DBOS.step()
def step_generate_prompt(
    task: Dict[str, Any],
    context: Dict[str, Any],
    sibling_patterns: List[Dict[str, Any]]
) -> str:
    """
    Generate the enhanced prompt for the agent.

    Combines:
    - Original task prompt
    - Retrieved context from memory
    - Sibling patterns from other agents
    - File ownership boundaries to prevent conflicts

    The prompt is written to a temporary file for claude consumption.
    """
    subtask = SubTask.from_dict(task)

    # Build context section
    context_section = ""
    retrieved = context.get("retrieved_context", "")
    if retrieved:
        context_section = f"""
## Prior Knowledge
The following context was retrieved from previous successful tasks:

{retrieved}
"""

    # Build sibling patterns section
    patterns_section = ""
    if sibling_patterns:
        pattern_items = []
        for p in sibling_patterns[:5]:  # Limit to 5 most relevant
            content = p.get("content", p.get("pattern", ""))
            source = p.get("source_agent", "sibling")
            confidence = p.get("confidence", 0.5)
            if content:
                pattern_items.append(f"- [{source}] {content} (confidence: {confidence:.0%})")

        if pattern_items:
            patterns_section = f"""
## Patterns from Sibling Agents
Other agents in this swarm have discovered:

{chr(10).join(pattern_items)}

Consider using these insights where applicable.
"""

    # Build file ownership section
    ownership_section = ""
    if subtask.owner_files:
        ownership_section = f"""
## File Ownership Boundaries
You are responsible for the following files/directories. Only modify these:
{chr(10).join(f'- {f}' for f in subtask.owner_files)}

Do NOT modify files outside your ownership boundaries to avoid conflicts with sibling agents.
"""

    # Assemble the full prompt
    prompt_content = f"""# Agent Task: {subtask.name}

## Task ID
{subtask.id}

## Working Directory
{subtask.working_dir}

## Your Assignment
{subtask.prompt}

## Estimated Duration
~{subtask.estimated_minutes} minutes
{context_section}
{patterns_section}
{ownership_section}
---
Execute this task thoroughly. Focus on completing your specific assignment without
interfering with files owned by other agents. Report any patterns or insights
that might help future tasks.
"""

    # Write prompt to a temporary file for claude consumption
    # Use tempfile for proper cleanup handling
    os.makedirs(subtask.working_dir, exist_ok=True)

    with tempfile.NamedTemporaryFile(
        mode='w',
        suffix='.md',
        prefix=f'.agent-prompt-{subtask.id}-',
        dir=subtask.working_dir,
        delete=False
    ) as f:
        f.write(prompt_content)
        prompt_file = f.name

    return prompt_file


@DBOS.step()
def step_execute_agent(prompt_file: str, task: Dict[str, Any]) -> Dict[str, Any]:
    """
    Execute the actual Claude agent.

    This is the main work step where the agent runs. It:
    - Spawns claude with the generated prompt
    - Captures output to a log file
    - Enforces timeout based on estimated duration
    - Returns execution results

    Idempotency:
    - Checks for existing result file before execution
    - If found, returns cached result (supports DBOS replay)

    Interruption handling:
    - If interrupted mid-step, this entire step re-runs on recovery
    - The prompt file persists, so context is not lost
    - Log file is appended to track retries
    """
    subtask = SubTask.from_dict(task)

    # Idempotency check: if result file exists, return cached result
    result_file = os.path.join(subtask.working_dir, f".agent-result-{subtask.id}.json")
    if os.path.exists(result_file):
        try:
            with open(result_file) as f:
                cached_result = json.load(f)
            logger.info(f"Returning cached result for task {subtask.id}")
            return cached_result
        except (json.JSONDecodeError, IOError):
            # Cache is corrupted, re-execute
            logger.warning(f"Corrupted cache for task {subtask.id}, re-executing")

    # Determine timeout: use estimated_minutes * 60 with buffer, or default
    timeout_seconds = min(
        subtask.estimated_minutes * 60 * 1.5,  # 50% buffer
        AGENT_EXECUTE_TIMEOUT
    )

    log_file = os.path.join(subtask.working_dir, f".agent-{subtask.id}.log")
    output_file = os.path.join(subtask.working_dir, f".agent-{subtask.id}.output")

    start_time = time.time()

    try:
        # Read the prompt file
        with open(prompt_file, "r") as f:
            prompt_content = f.read()

        # Build claude command
        # Use claude CLI with print mode to capture output
        cmd = [
            "claude",
            "--print",
            prompt_content
        ]

        # Execute with timeout
        with open(log_file, "a") as log:
            log.write(f"\n\n{'='*60}\n")
            log.write(f"Agent execution started at {datetime.utcnow().isoformat()}\n")
            log.write(f"Task: {subtask.name} ({subtask.id})\n")
            log.write(f"Timeout: {timeout_seconds}s\n")
            log.write(f"{'='*60}\n\n")

            result = subprocess.run(
                cmd,
                cwd=subtask.working_dir,
                capture_output=True,
                text=True,
                timeout=timeout_seconds,
                env={
                    **os.environ,
                    "JARVIS_TASK_ID": subtask.id,
                    "SWARM_AGENT_MODE": "1",
                    "SWARM_FEATURE_QUALITY_GATES": "1",
                }
            )

            # Write output to log
            log.write("STDOUT:\n")
            log.write(result.stdout or "(no stdout)")
            log.write("\n\nSTDERR:\n")
            log.write(result.stderr or "(no stderr)")
            log.write(f"\n\nExit code: {result.returncode}\n")

        # Save output for reflection
        with open(output_file, "w") as f:
            f.write(result.stdout or "")

        end_time = time.time()

        execution_result = {
            "success": result.returncode == 0,
            "exit_code": result.returncode,
            "output": result.stdout[:10000] if result.stdout else "",  # Truncate for storage
            "error": result.stderr[:2000] if result.stderr else None,
            "log_file": log_file,
            "duration_seconds": end_time - start_time,
            "status": "completed" if result.returncode == 0 else "failed"
        }

        # Cache result for idempotency
        with open(result_file, 'w') as f:
            json.dump(execution_result, f)

        return execution_result

    except subprocess.TimeoutExpired:
        end_time = time.time()
        with open(log_file, "a") as log:
            log.write(f"\n\nTIMEOUT: Agent execution timed out after {timeout_seconds}s\n")

        execution_result = {
            "success": False,
            "exit_code": 124,  # Standard timeout exit code
            "output": "",
            "error": f"Execution timed out after {timeout_seconds}s",
            "log_file": log_file,
            "duration_seconds": end_time - start_time,
            "status": "timeout"
        }

        # Cache result for idempotency
        with open(result_file, 'w') as f:
            json.dump(execution_result, f)

        return execution_result

    except Exception as e:
        end_time = time.time()
        with open(log_file, "a") as log:
            log.write(f"\n\nERROR: {str(e)}\n")

        execution_result = {
            "success": False,
            "exit_code": 1,
            "output": "",
            "error": str(e),
            "log_file": log_file,
            "duration_seconds": end_time - start_time,
            "status": "failed"
        }

        # Cache result for idempotency
        with open(result_file, 'w') as f:
            json.dump(execution_result, f)

        return execution_result


@DBOS.step()
def step_reflect(task: Dict[str, Any], result: Dict[str, Any]) -> Dict[str, Any]:
    """
    Reflect on task outcome and extract patterns.

    Calls reflector.sh to analyze the execution and:
    - Generate a reflection on what worked/failed
    - Extract reusable patterns
    - Store learnings in ChromaDB

    Returns patterns that can be shared with siblings.
    """
    subtask = SubTask.from_dict(task)
    reflector_script = os.path.join(META_HOME, "lib", "reflector.sh")

    # Check feature flags
    if os.environ.get("SWARM_FEATURE_SELF_IMPROVEMENT", "1") != "1":
        return {
            "patterns": [],
            "reflection": "",
            "skipped": True,
            "reason": "self-improvement disabled"
        }

    if os.environ.get("SWARM_FEATURE_REFLECTION", "1") != "1":
        return {
            "patterns": [],
            "reflection": "",
            "skipped": True,
            "reason": "reflection disabled"
        }

    if not os.path.isfile(reflector_script):
        return {
            "patterns": [],
            "reflection": "",
            "skipped": True,
            "reason": "reflector.sh not found"
        }

    try:
        # Build task JSON for reflector
        task_data = {
            "task_id": subtask.id,
            "task_name": subtask.name,
            "prompt": subtask.prompt,
            "task_type": subtask.metadata.get("task_type", "general"),
            "exit_code": result.get("exit_code", 0),
            "duration_seconds": result.get("duration_seconds", 0),
            "session": subtask.metadata.get("session_id", "unknown")
        }

        outcome = result.get("status", "unknown")

        # Use environment variables to safely pass user input (avoids shell injection)
        env = os.environ.copy()
        env['JARVIS_WORKING_DIR'] = subtask.working_dir
        env['JARVIS_TASK_JSON'] = json.dumps(task_data)
        env['JARVIS_OUTCOME'] = outcome

        proc_result = subprocess.run(
            ["bash", "-c", f'source {shlex.quote(reflector_script)} && reflect_on_task "$JARVIS_WORKING_DIR" "$JARVIS_TASK_JSON" "$JARVIS_OUTCOME"'],
            capture_output=True,
            text=True,
            cwd=META_HOME,
            timeout=REFLECTION_TIMEOUT,
            env=env
        )

        reflection_output = proc_result.stdout.strip()

        # Try to parse patterns from reflection output
        patterns = []
        try:
            # The reflector may output JSON with patterns
            if reflection_output.startswith("{"):
                reflection_data = json.loads(reflection_output)
                if "patterns" in reflection_data:
                    patterns = reflection_data["patterns"]
                elif "pattern" in reflection_data:
                    patterns = [{
                        "content": reflection_data["pattern"],
                        "confidence": reflection_data.get("importance", 0.5),
                        "source_agent": subtask.id,
                        "task_type": subtask.metadata.get("task_type", "general"),
                        "created_at": int(time.time())
                    }]
        except json.JSONDecodeError:
            # If not JSON, try to extract patterns from text
            pass

        return {
            "patterns": patterns,
            "reflection": reflection_output,
            "skipped": False,
            "reflection_error": proc_result.stderr if proc_result.returncode != 0 else None
        }

    except subprocess.TimeoutExpired:
        return {
            "patterns": [],
            "reflection": "",
            "skipped": True,
            "reason": "reflection timeout"
        }
    except Exception:
        logger.exception("Failed to reflect with traceback:")
        return {
            "patterns": [],
            "reflection": "",
            "skipped": True,
            "reason": "reflection failed (see logs)"
        }


@DBOS.step()
def step_broadcast_patterns(
    patterns: List[Dict[str, Any]],
    swarm_context: Dict[str, Any]
) -> Dict[str, Any]:
    """
    Share discovered patterns with sibling agents.

    Broadcasts patterns via Redis pub/sub for immediate sharing,
    and stores them durably for late-joining agents.
    """
    ctx = SwarmContext.from_dict(swarm_context)

    # Check if pattern broadcast is enabled
    if os.environ.get("SWARM_FEATURE_PATTERN_BROADCAST", "1") != "1":
        return {
            "broadcast_count": 0,
            "skipped": True,
            "reason": "pattern broadcast disabled"
        }

    if not patterns:
        return {
            "broadcast_count": 0,
            "skipped": False,
            "reason": "no patterns to broadcast"
        }

    broker = PatternBrokerClient(ctx.redis_url)
    broadcast_count = 0

    try:
        for pattern in patterns:
            # Add swarm context to pattern
            enriched_pattern = {
                **pattern,
                "swarm_id": ctx.swarm_id,
                "wave_index": ctx.wave_index,
                "broadcast_at": int(time.time())
            }

            # Broadcast via pub/sub
            if broker.broadcast(enriched_pattern, ctx.pattern_channel):
                broadcast_count += 1

            # Store durably for late joiners
            broker.store_pattern(enriched_pattern, ctx.swarm_id)

        return {
            "broadcast_count": broadcast_count,
            "skipped": False,
            "channel": ctx.pattern_channel
        }

    except Exception as e:
        return {
            "broadcast_count": broadcast_count,
            "skipped": True,
            "reason": str(e)
        }
    finally:
        broker.close()


# ============================================================================
# Main Workflow
# ============================================================================

@DBOS.workflow()
def agent_workflow(task: Dict[str, Any], swarm_context: Dict[str, Any]) -> Dict[str, Any]:
    """
    Durable workflow for a single agent.

    Checkpoints after each step for crash recovery. If the agent crashes
    mid-execution, DBOS will resume from the last completed step.

    Workflow Steps:
    1. Retrieve context from memory (episodes, patterns, procedures)
    2. Get patterns from sibling agents (real-time via Redis)
    3. Generate enhanced prompt with all context
    4. Execute the actual agent work (main Claude execution)
    5. Reflect on outcome and extract patterns
    6. Broadcast patterns to siblings for real-time sharing

    Args:
        task: SubTask dictionary with task details
        swarm_context: SwarmContext dictionary with swarm coordination info

    Returns:
        TaskResult dictionary with execution results and metrics
    """
    subtask = SubTask.from_dict(task)
    start_time = time.time()
    checkpoint_count = 0

    # Step 1: Pre-task context retrieval
    context = step_retrieve_context(task, swarm_context)
    checkpoint_count += 1

    # Step 2: Get patterns from sibling agents
    sibling_patterns = step_get_sibling_patterns(swarm_context)
    checkpoint_count += 1

    # Step 3: Generate enhanced prompt
    prompt_file = step_generate_prompt(task, context, sibling_patterns)
    checkpoint_count += 1

    # Step 4: Execute the actual agent work
    # Use try/finally to ensure prompt file cleanup
    try:
        result = step_execute_agent(prompt_file, task)
        checkpoint_count += 1
    finally:
        # Clean up temporary prompt file
        try:
            if prompt_file and os.path.exists(prompt_file):
                os.unlink(prompt_file)
        except OSError:
            logger.warning(f"Failed to clean up prompt file: {prompt_file}")

    # Step 5: Reflect on outcome
    reflection = step_reflect(task, result)
    checkpoint_count += 1

    # Step 6: Broadcast patterns to siblings
    broadcast_result = step_broadcast_patterns(
        reflection.get("patterns", []),
        swarm_context
    )
    checkpoint_count += 1

    # Determine final status
    status: Literal["completed", "failed", "timeout"] = "completed"
    if result.get("status") == "timeout":
        status = "timeout"
    elif not result.get("success", False):
        status = "failed"

    # Build final result
    task_result = TaskResult(
        task_id=subtask.id,
        status=status,
        output=result.get("output", ""),
        patterns_discovered=reflection.get("patterns", []),
        duration_seconds=time.time() - start_time,
        checkpoint_count=checkpoint_count,
        exit_code=result.get("exit_code", 0),
        error=result.get("error"),
        log_file=result.get("log_file")
    )

    return task_result.to_dict()


# ============================================================================
# Convenience Functions
# ============================================================================

def create_subtask(
    task_id: str,
    name: str,
    prompt: str,
    working_dir: str,
    owner_files: Optional[List[str]] = None,
    depends_on: Optional[List[str]] = None,
    priority: int = 0,
    estimated_minutes: int = 15,
    metadata: Optional[Dict[str, Any]] = None
) -> Dict[str, Any]:
    """Create a SubTask dictionary for use with agent_workflow."""
    return SubTask(
        id=task_id,
        name=name,
        prompt=prompt,
        working_dir=working_dir,
        owner_files=owner_files or [],
        depends_on=depends_on or [],
        priority=priority,
        estimated_minutes=estimated_minutes,
        metadata=metadata or {}
    ).to_dict()


def create_swarm_context(
    swarm_id: str,
    wave_index: int = 0,
    sibling_task_ids: Optional[List[str]] = None,
    shared_patterns: Optional[List[Dict[str, Any]]] = None,
    redis_url: str = "redis://localhost:6379"
) -> Dict[str, Any]:
    """Create a SwarmContext dictionary for use with agent_workflow."""
    return SwarmContext(
        swarm_id=swarm_id,
        wave_index=wave_index,
        sibling_task_ids=sibling_task_ids or [],
        shared_patterns=shared_patterns or [],
        redis_url=redis_url
    ).to_dict()
