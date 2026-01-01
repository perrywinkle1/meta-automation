"""
REST API endpoints for Swarm management.

Provides endpoints for:
- Creating and managing swarm jobs
- Monitoring agent status
- Cancelling swarms
- Retrieving discovered patterns
"""
import asyncio
import os
import uuid
from datetime import datetime
from typing import List, Optional, Dict, Any, Literal

from fastapi import APIRouter, Depends, HTTPException, BackgroundTasks, Request
from fastapi.security import APIKeyHeader
from pydantic import BaseModel, Field
from slowapi import Limiter
from slowapi.util import get_remote_address

from models import JobStatus
import subprocess
import json as json_module


# ============================================================================
# Memory Layer Integration
# ============================================================================

async def retrieve_memory_context(command: str, task_type: str = "general") -> dict:
    """
    Retrieve relevant memories before task execution.
    Calls memory-retriever.sh to query ChromaDB collections.
    """
    meta_home = os.environ.get("META_AUTOMATION_HOME", os.path.expanduser("~/meta-automation"))
    retriever_script = os.path.join(meta_home, "lib", "memory-retriever.sh")

    # Check feature flags
    if os.environ.get("SWARM_FEATURE_SELF_IMPROVEMENT", "1") != "1":
        return {"retrieved_context": "", "skipped": True, "reason": "self-improvement disabled"}

    if os.environ.get("SWARM_FEATURE_MEMORY_RETRIEVAL", "1") != "1":
        return {"retrieved_context": "", "skipped": True, "reason": "memory retrieval disabled"}

    if not os.path.isfile(retriever_script):
        return {"retrieved_context": "", "skipped": True, "reason": "memory-retriever.sh not found"}

    try:
        # Run async subprocess
        process = await asyncio.create_subprocess_exec(
            "bash", "-c",
            f"source {retriever_script} && retrieve_context '{command}' '{task_type}'",
            cwd=meta_home,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE
        )

        stdout, stderr = await asyncio.wait_for(process.communicate(), timeout=30)

        if process.returncode == 0:
            return {
                "retrieved_context": stdout.decode().strip(),
                "skipped": False
            }
        else:
            return {
                "retrieved_context": "",
                "skipped": True,
                "reason": f"retrieval failed: {stderr.decode()}"
            }
    except asyncio.TimeoutError:
        return {"retrieved_context": "", "skipped": True, "reason": "retrieval timeout"}
    except Exception as e:
        return {"retrieved_context": "", "skipped": True, "reason": str(e)}


async def reflect_on_outcome(
    working_dir: str,
    task_name: str,
    task_prompt: str,
    status: str,
    agent_id: str
) -> dict:
    """
    Post-task reflection - stores learnings to ChromaDB.
    Calls reflector.sh to analyze and store episode/patterns.
    """
    meta_home = os.environ.get("META_AUTOMATION_HOME", os.path.expanduser("~/meta-automation"))
    reflector_script = os.path.join(meta_home, "lib", "reflector.sh")

    # Check feature flags
    if os.environ.get("SWARM_FEATURE_SELF_IMPROVEMENT", "1") != "1":
        return {"reflected": False, "skipped": True, "reason": "self-improvement disabled"}

    if os.environ.get("SWARM_FEATURE_REFLECTION", "1") != "1":
        return {"reflected": False, "skipped": True, "reason": "reflection disabled"}

    if not os.path.isfile(reflector_script):
        return {"reflected": False, "skipped": True, "reason": "reflector.sh not found"}

    try:
        # Build task data JSON
        task_data = {
            "id": agent_id,
            "name": task_name,
            "prompt": task_prompt,
            "working_dir": working_dir
        }
        task_json_escaped = json_module.dumps(task_data).replace("'", "'\"'\"'")

        process = await asyncio.create_subprocess_exec(
            "bash", "-c",
            f"source {reflector_script} && reflect_on_task '{working_dir}' '{task_json_escaped}' '{status}'",
            cwd=meta_home,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE
        )

        stdout, stderr = await asyncio.wait_for(process.communicate(), timeout=60)

        return {
            "reflected": process.returncode == 0,
            "output": stdout.decode().strip(),
            "error": stderr.decode() if process.returncode != 0 else None
        }
    except asyncio.TimeoutError:
        return {"reflected": False, "skipped": True, "reason": "reflection timeout"}
    except Exception as e:
        return {"reflected": False, "skipped": True, "reason": str(e)}


# ============================================================================
# Rate Limiting Setup
# ============================================================================

limiter = Limiter(key_func=get_remote_address)


# ============================================================================
# Authentication
# ============================================================================

api_key_header = APIKeyHeader(name="X-API-Key", auto_error=False)


async def verify_api_key(api_key: str = Depends(api_key_header)) -> Optional[str]:
    """
    Verify the API key if JARVIS_API_KEY is set.

    If JARVIS_API_KEY is not set, authentication is disabled (development mode).
    """
    expected = os.environ.get("JARVIS_API_KEY")
    if expected and api_key != expected:
        raise HTTPException(status_code=401, detail="Invalid API key")
    return api_key


# ============================================================================
# Swarm Data Models
# ============================================================================

class SwarmJobRequest(BaseModel):
    """Request to submit a complex job for swarm execution."""
    command: str = Field(description="The task/prompt to execute")
    working_dir: str = Field(
        default="~/jarvis-workspace",
        description="Working directory for execution"
    )
    max_agents: int = Field(
        default=10,
        ge=1,
        le=50,
        description="Maximum parallel agents"
    )
    max_minutes: int = Field(
        default=60,
        ge=1,
        le=480,
        description="Total swarm timeout in minutes"
    )
    decomposition_strategy: str = Field(
        default="auto",
        description="Task decomposition strategy: auto, manual, or none"
    )
    enable_learning: bool = Field(
        default=True,
        description="Enable learning and reflection"
    )
    share_patterns_realtime: bool = Field(
        default=True,
        description="Share patterns between agents in real-time"
    )
    metadata: Dict[str, Any] = Field(default_factory=dict)


class SwarmJobResponse(BaseModel):
    """Response after submitting a swarm job."""
    swarm_id: str
    status: str
    message: str


class AgentStatusResponse(BaseModel):
    """Detailed status of a single agent in the swarm."""
    id: str
    name: str
    status: Literal["pending", "running", "completed", "failed", "retrying"]
    current_step: str
    progress_percent: int = Field(ge=0, le=100)
    patterns_contributed: int = 0
    patterns_received: int = 0
    last_checkpoint: Optional[datetime] = None
    checkpoint_count: int = 0
    error: Optional[str] = None


class AgentSummary(BaseModel):
    """Summary of agent status for swarm overview."""
    id: str
    name: str
    status: Literal["pending", "running", "completed", "failed", "retrying"]
    current_step: str
    progress_percent: int


class SwarmStatusResponse(BaseModel):
    """Full status of a swarm."""
    id: str
    status: Literal["planning", "running", "completed", "failed", "cancelled"]
    agents: List[AgentSummary] = Field(default_factory=list)
    total_tasks: int = 0
    completed_tasks: int = 0
    failed_tasks: int = 0
    started_at: Optional[datetime] = None
    estimated_completion: Optional[datetime] = None
    patterns_discovered: int = 0
    patterns_shared: int = 0
    error: Optional[str] = None


class PatternResponse(BaseModel):
    """A pattern discovered by the swarm."""
    id: str
    content: str
    pattern_type: str
    source_agent: str
    confidence: float = Field(ge=0.0, le=1.0)
    created_at: datetime
    usage_count: int = 0


class CancelResponse(BaseModel):
    """Response after cancelling a swarm."""
    swarm_id: str
    status: str
    agents_cancelled: int
    message: str


# ============================================================================
# Internal Swarm Job Model (for orchestrator)
# ============================================================================

class SwarmJob(BaseModel):
    """Internal representation of a swarm job."""
    id: str
    command: str
    working_dir: str
    max_agents: int = 10
    max_minutes: int = 60
    decomposition_strategy: str = "auto"
    enable_learning: bool = True
    share_patterns_realtime: bool = True
    metadata: Dict[str, Any] = Field(default_factory=dict)
    created_at: datetime = Field(default_factory=datetime.utcnow)


# ============================================================================
# In-memory swarm tracking
# ============================================================================

# TODO: Replace with DBOS tables or Redis for production persistence
# Current limitation: Server restart loses all swarm state
# See HIGH-04 in AUDIT-REPORT.md for details
_swarms: Dict[str, Dict[str, Any]] = {}
_swarm_patterns: Dict[str, List[PatternResponse]] = {}
_swarm_agents: Dict[str, List[AgentStatusResponse]] = {}


def _get_swarm(swarm_id: str) -> Dict[str, Any]:
    """Get swarm data or raise 404."""
    if swarm_id not in _swarms:
        raise HTTPException(
            status_code=404,
            detail=f"Swarm '{swarm_id}' not found"
        )
    return _swarms[swarm_id]


def _build_swarm_status(swarm_id: str) -> SwarmStatusResponse:
    """Build SwarmStatusResponse from internal state."""
    swarm_data = _get_swarm(swarm_id)
    job: SwarmJob = swarm_data["job"]

    agents = _swarm_agents.get(swarm_id, [])
    patterns = _swarm_patterns.get(swarm_id, [])

    # Build agent summaries
    agent_summaries = [
        AgentSummary(
            id=a.id,
            name=a.name,
            status=a.status,
            current_step=a.current_step,
            progress_percent=a.progress_percent
        )
        for a in agents
    ]

    # Calculate task counts
    completed = sum(1 for a in agents if a.status == "completed")
    failed = sum(1 for a in agents if a.status == "failed")

    return SwarmStatusResponse(
        id=swarm_id,
        status=swarm_data.get("status", "planning"),
        agents=agent_summaries,
        total_tasks=len(agents),
        completed_tasks=completed,
        failed_tasks=failed,
        started_at=swarm_data.get("started_at"),
        estimated_completion=swarm_data.get("estimated_completion"),
        patterns_discovered=len(patterns),
        patterns_shared=sum(p.usage_count for p in patterns),
        error=swarm_data.get("error")
    )


# ============================================================================
# Background Task: Run Swarm
# ============================================================================

async def run_swarm_background(swarm_id: str, job: SwarmJob):
    """
    Background task to run swarm execution.

    1. Uses Claude to decompose the task into parallel subtasks
    2. Spawns multiple Claude agents in parallel
    3. Tracks each agent's progress independently
    4. Aggregates results when complete
    """
    import json as json_module

    try:
        # Update status to planning
        _swarms[swarm_id]["status"] = "planning"
        _swarms[swarm_id]["started_at"] = datetime.utcnow()
        _swarm_patterns[swarm_id] = []

        # Step 0: Retrieve learned context from memory (if enabled)
        memory_context = ""
        if job.enable_learning:
            memory_result = await retrieve_memory_context(job.command, "swarm")
            if not memory_result.get("skipped"):
                memory_context = memory_result.get("retrieved_context", "")
                if memory_context:
                    _swarms[swarm_id]["memory_retrieved"] = True

        # Step 1: Decompose task into subtasks using Claude
        subtasks = await _decompose_task(swarm_id, job, memory_context)

        if not subtasks:
            # Fall back to single agent if decomposition fails
            subtasks = [{
                "id": "main",
                "name": "Main Task",
                "prompt": job.command,
                "owner_files": []
            }]

        # Limit to max_agents
        subtasks = subtasks[:job.max_agents]

        # Step 2: Create agent trackers for each subtask
        agents = []
        for i, task in enumerate(subtasks):
            agent = AgentStatusResponse(
                id=f"{swarm_id}-agent-{i}",
                name=task.get("name", f"Agent {i+1}"),
                status="pending",
                current_step="Waiting to start",
                progress_percent=0
            )
            agents.append(agent)
        _swarm_agents[swarm_id] = agents

        # Update status to running
        _swarms[swarm_id]["status"] = "running"

        # Step 3: Run all agents in parallel
        async def run_agent(agent_idx: int, task: dict):
            agent = _swarm_agents[swarm_id][agent_idx]
            agent.status = "running"
            agent.current_step = "Starting"
            agent.progress_percent = 5

            # Build agent-specific prompt
            prompt = _build_agent_prompt(job, task, agent_idx, len(subtasks))

            log_file = f"/tmp/swarm-{swarm_id}-agent-{agent_idx}.log"

            try:
                process = await asyncio.create_subprocess_exec(
                    "claude",
                    "--dangerously-skip-permissions",
                    prompt,
                    cwd=job.working_dir,
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.STDOUT
                )

                # Stream and track progress
                line_count = 0
                with open(log_file, "w") as log:
                    while True:
                        line = await process.stdout.readline()
                        if not line:
                            break
                        decoded = line.decode()
                        log.write(decoded)
                        log.flush()
                        line_count += 1

                        # Update progress
                        if line_count % 20 == 0:
                            agent.progress_percent = min(90, agent.progress_percent + 5)

                        # Update step based on output
                        if "Read" in decoded:
                            agent.current_step = "Reading files"
                        elif "Edit" in decoded or "Write" in decoded:
                            agent.current_step = "Making changes"
                        elif "Bash" in decoded:
                            agent.current_step = "Running commands"

                await process.wait()

                agent.progress_percent = 100
                if process.returncode == 0:
                    agent.status = "completed"
                    agent.current_step = "Done"

                    # Reflect on successful completion (async, don't block)
                    if job.enable_learning:
                        asyncio.create_task(reflect_on_outcome(
                            job.working_dir,
                            task.get("name", f"Agent {agent_idx}"),
                            task.get("prompt", ""),
                            "completed",
                            agent.id
                        ))

                    return {"status": "completed", "log": log_file}
                else:
                    agent.status = "failed"
                    agent.error = f"Exit code: {process.returncode}"

                    # Reflect on failure (async, don't block)
                    if job.enable_learning:
                        asyncio.create_task(reflect_on_outcome(
                            job.working_dir,
                            task.get("name", f"Agent {agent_idx}"),
                            task.get("prompt", ""),
                            "failed",
                            agent.id
                        ))

                    return {"status": "failed", "error": agent.error}

            except Exception as e:
                agent.status = "failed"
                agent.error = str(e)

                # Reflect on exception (async, don't block)
                if job.enable_learning:
                    asyncio.create_task(reflect_on_outcome(
                        job.working_dir,
                        task.get("name", f"Agent {agent_idx}"),
                        task.get("prompt", ""),
                        "error",
                        agent.id
                    ))

                return {"status": "failed", "error": str(e)}

        # Run all agents concurrently
        tasks_to_run = [run_agent(i, task) for i, task in enumerate(subtasks)]
        results = await asyncio.gather(*tasks_to_run, return_exceptions=True)

        # Step 4: Check for recoverable failures and retry
        failed_agents = []
        for i, result in enumerate(results):
            if isinstance(result, dict) and result.get("status") == "failed":
                error = result.get("error", "")
                log_file = result.get("log", f"/tmp/swarm-{swarm_id}-agent-{i}.log")
                failure_reason = await _analyze_failure(log_file, error)

                if failure_reason.get("recoverable"):
                    failed_agents.append({
                        "index": i,
                        "task": subtasks[i],
                        "reason": failure_reason
                    })

        # Retry recoverable failures with adapted prompts
        if failed_agents:
            _swarms[swarm_id]["retrying"] = len(failed_agents)

            async def retry_agent(failed_info: dict):
                idx = failed_info["index"]
                task = failed_info["task"]
                reason = failed_info["reason"]
                agent = _swarm_agents[swarm_id][idx]

                # Reset agent status
                agent.status = "retrying"
                agent.current_step = f"Retrying: {reason.get('adaptation', 'reduced scope')}"
                agent.progress_percent = 0
                agent.error = None

                # Adapt the task based on failure reason
                adapted_task = await _adapt_task_for_retry(task, reason)

                # Run with adapted prompt
                return await run_agent(idx, adapted_task)

            retry_tasks = [retry_agent(f) for f in failed_agents]
            retry_results = await asyncio.gather(*retry_tasks, return_exceptions=True)

            # Update results with retry outcomes
            for i, failed_info in enumerate(failed_agents):
                results[failed_info["index"]] = retry_results[i]

        # Step 5: Aggregate final results
        completed = sum(1 for r in results if isinstance(r, dict) and r.get("status") == "completed")
        failed = sum(1 for r in results if isinstance(r, dict) and r.get("status") == "failed")

        if failed == 0:
            _swarms[swarm_id]["status"] = "completed"
        elif completed > 0:
            _swarms[swarm_id]["status"] = "completed"
        else:
            _swarms[swarm_id]["status"] = "failed"

        # Step 6: Self-assessment and iteration (if enabled)
        iteration = _swarms[swarm_id].get("iteration", 1)
        max_iterations = job.metadata.get("max_iterations", 5) if job.metadata else 5

        if job.enable_learning and iteration < max_iterations:
            # Check for iteration signals in task
            should_iterate = any(kw in job.command.lower() for kw in [
                "until satisfied", "until perfect", "keep improving",
                "iterate", "don't stop", "best possible"
            ])

            if should_iterate and completed > 0:
                # Self-assess the results
                assessment = await _self_assess_results(swarm_id, job, subtasks)

                if not assessment.get("satisfied", True):
                    # Plan next iteration
                    _swarms[swarm_id]["status"] = "iterating"
                    _swarms[swarm_id]["iteration"] = iteration + 1
                    _swarms[swarm_id]["assessment"] = assessment

                    # Get improvements for next iteration
                    improvements = assessment.get("improvements", [])

                    if improvements:
                        # Create new subtasks for improvements
                        new_subtasks = []
                        for i, imp in enumerate(improvements[:job.max_agents]):
                            new_subtasks.append({
                                "id": f"iter{iteration + 1}-{i}",
                                "name": imp.get("name", f"Improvement {i + 1}"),
                                "prompt": imp.get("prompt", ""),
                                "owner_files": imp.get("files", [])
                            })

                        # Create new agents for iteration
                        new_agents = []
                        for i, task in enumerate(new_subtasks):
                            agent = AgentStatusResponse(
                                id=f"{swarm_id}-iter{iteration + 1}-agent-{i}",
                                name=task.get("name", f"Agent {i + 1}"),
                                status="pending",
                                current_step="Waiting (iteration {})".format(iteration + 1),
                                progress_percent=0
                            )
                            new_agents.append(agent)

                        _swarm_agents[swarm_id].extend(new_agents)
                        _swarms[swarm_id]["status"] = "running"

                        # Run iteration agents
                        iter_tasks = [run_agent(len(subtasks) + i, task) for i, task in enumerate(new_subtasks)]
                        iter_results = await asyncio.gather(*iter_tasks, return_exceptions=True)

                        # Update counts
                        iter_completed = sum(1 for r in iter_results if isinstance(r, dict) and r.get("status") == "completed")
                        completed += iter_completed

                        # Recurse for next iteration check
                        _swarms[swarm_id]["status"] = "completed" if iter_completed > 0 else "failed"

        _swarms[swarm_id]["completed_at"] = datetime.utcnow()
        _swarms[swarm_id]["total_iterations"] = _swarms[swarm_id].get("iteration", 1)

    except Exception as e:
        _swarms[swarm_id]["status"] = "failed"
        _swarms[swarm_id]["error"] = str(e)


async def _decompose_task(swarm_id: str, job: SwarmJob, memory_context: str = "") -> List[dict]:
    """Use Claude to decompose task into parallel subtasks."""

    # Build memory section if we have learned context
    memory_section = ""
    if memory_context:
        memory_section = f"""
## Learned Context (from previous experiences)
{memory_context}

Use this context to inform better decomposition and avoid past mistakes.
"""

    decompose_prompt = f"""You are a task decomposition expert. Break this task into parallel subtasks.

## Task
{job.command}

## Working Directory
{job.working_dir}
{memory_section}
## Requirements
- Create {job.max_agents} independent subtasks that can run in parallel
- Each subtask should own specific files (no overlap)
- Each subtask should be completable in 10-30 minutes

## Output Format
Return ONLY a JSON array, no other text:
[
  {{"id": "css", "name": "CSS Redesign", "prompt": "Redesign all CSS files...", "owner_files": ["css/**"]}},
  {{"id": "js", "name": "JavaScript Updates", "prompt": "Update JavaScript...", "owner_files": ["js/**"]}}
]
"""

    try:
        process = await asyncio.create_subprocess_exec(
            "claude",
            "--print",
            decompose_prompt,
            cwd=job.working_dir,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE
        )

        stdout, stderr = await asyncio.wait_for(
            process.communicate(),
            timeout=120
        )

        output = stdout.decode().strip()

        # Extract JSON from output
        if "```json" in output:
            start = output.index("```json") + 7
            end = output.index("```", start)
            output = output[start:end].strip()
        elif "```" in output:
            start = output.index("```") + 3
            end = output.index("```", start)
            output = output[start:end].strip()

        # Find JSON array in output
        if "[" in output:
            start = output.index("[")
            end = output.rindex("]") + 1
            output = output[start:end]

        subtasks = json_module.loads(output)
        return subtasks

    except Exception as e:
        print(f"Decomposition failed: {e}")
        return []


async def _self_assess_results(swarm_id: str, job: SwarmJob, subtasks: List[dict]) -> dict:
    """
    Self-assess the swarm results and determine if another iteration is needed.
    Uses Claude to analyze completions and identify remaining improvements.
    """
    # Gather completion summaries
    completion_files = []
    working_dir = job.working_dir

    try:
        import glob
        patterns = [
            os.path.join(working_dir, ".subtask-*-done"),
            os.path.join(working_dir, ".jarvis-satisfied"),
            os.path.join(working_dir, ".jarvis-continue")
        ]

        for pattern in patterns:
            completion_files.extend(glob.glob(pattern))

        # Check for explicit satisfaction
        if os.path.exists(os.path.join(working_dir, ".jarvis-satisfied")):
            with open(os.path.join(working_dir, ".jarvis-satisfied"), "r") as f:
                return {"satisfied": True, "reason": f.read()[:500]}

        # Check for explicit continue request
        continue_notes = ""
        if os.path.exists(os.path.join(working_dir, ".jarvis-continue")):
            with open(os.path.join(working_dir, ".jarvis-continue"), "r") as f:
                continue_notes = f.read()

        # Gather completion summaries
        summaries = []
        for cf in completion_files:
            if ".jarvis" not in cf:  # Skip jarvis signal files
                try:
                    with open(cf, "r") as f:
                        summaries.append(f"### {os.path.basename(cf)}\n{f.read()[:1000]}")
                except:
                    pass

        if not summaries and not continue_notes:
            return {"satisfied": True, "reason": "No completion files found - assuming satisfied"}

        # Ask Claude to assess and suggest improvements
        assess_prompt = f"""You are assessing the results of a parallel swarm execution.

## Original Task
{job.command}

## Completed Work
{chr(10).join(summaries[:5])}

## Continue Notes (if any)
{continue_notes or "None"}

## Question
Based on the above, determine:
1. Is the work satisfactory for the original task?
2. What critical improvements remain?

Return JSON only:
{{
  "satisfied": true/false,
  "confidence": 0.0-1.0,
  "reason": "why satisfied or not",
  "improvements": [
    {{"name": "improvement name", "prompt": "detailed task", "files": ["file patterns"]}}
  ]
}}
"""

        process = await asyncio.create_subprocess_exec(
            "claude", "--print", assess_prompt,
            cwd=working_dir,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE
        )

        stdout, _ = await asyncio.wait_for(process.communicate(), timeout=60)
        output = stdout.decode().strip()

        # Extract JSON
        if "{" in output:
            start = output.index("{")
            end = output.rindex("}") + 1
            return json_module.loads(output[start:end])

    except Exception as e:
        print(f"Self-assessment failed: {e}")

    return {"satisfied": True, "reason": "Assessment failed - defaulting to satisfied"}


async def _analyze_failure(log_file: str, error: str) -> dict:
    """
    Analyze why an agent failed and determine if it's recoverable.

    Returns:
        {
            "recoverable": bool,
            "reason": str,
            "adaptation": str  # How to adapt the retry
        }
    """
    # Read log file to find specific error patterns
    log_content = ""
    try:
        with open(log_file, "r") as f:
            log_content = f.read()
    except:
        pass

    full_text = f"{error} {log_content}".lower()

    # Token limit exceeded - very common, recoverable by reducing scope
    if "token" in full_text and ("limit" in full_text or "exceeded" in full_text or "maximum" in full_text):
        return {
            "recoverable": True,
            "reason": "token_limit",
            "adaptation": "reduce_scope",
            "message": "Output exceeded token limit - will retry with reduced scope"
        }

    # Timeout - recoverable by simplifying task
    if "timeout" in full_text or "timed out" in full_text:
        return {
            "recoverable": True,
            "reason": "timeout",
            "adaptation": "simplify",
            "message": "Task timed out - will retry with simplified scope"
        }

    # Rate limit - recoverable by waiting
    if "rate limit" in full_text or "429" in full_text or "too many requests" in full_text:
        return {
            "recoverable": True,
            "reason": "rate_limit",
            "adaptation": "wait_and_retry",
            "message": "Rate limited - will wait and retry"
        }

    # Context length exceeded - recoverable by breaking into phases
    if "context" in full_text and ("length" in full_text or "exceeded" in full_text):
        return {
            "recoverable": True,
            "reason": "context_limit",
            "adaptation": "break_into_phases",
            "message": "Context too large - will break into phases"
        }

    # File not found or permission errors - might be recoverable
    if "permission denied" in full_text or "eacces" in full_text:
        return {
            "recoverable": False,
            "reason": "permission_error",
            "message": "Permission denied - cannot recover automatically"
        }

    # Unknown error - not recoverable automatically
    return {
        "recoverable": False,
        "reason": "unknown",
        "message": f"Unknown error: {error[:200]}"
    }


async def _adapt_task_for_retry(task: dict, failure_reason: dict) -> dict:
    """
    Adapt a task for retry based on the failure reason.
    Returns a modified task with adjusted scope/approach.
    """
    adapted = task.copy()
    adaptation = failure_reason.get("adaptation", "")

    if adaptation == "reduce_scope":
        # Add instructions to be more concise and focused
        adapted["prompt"] = f"""IMPORTANT: Your previous attempt exceeded output limits. This retry requires:
- Be MORE CONCISE - make fewer changes but make them count
- Focus on the MOST CRITICAL improvements only
- Do NOT rewrite entire files - make targeted edits
- Limit yourself to 3-5 key changes maximum

ORIGINAL TASK (do a reduced version):
{task.get('prompt', '')}

Remember: Quality over quantity. Make impactful changes within token limits."""

    elif adaptation == "simplify":
        adapted["prompt"] = f"""SIMPLIFIED TASK (previous attempt timed out):
Focus on the single most important improvement only.

Original task was: {task.get('name', 'Task')}
Full description: {task.get('prompt', '')}

Pick ONE thing from the above and do it well. Create the completion marker when done."""

    elif adaptation == "break_into_phases":
        adapted["prompt"] = f"""PHASE 1 OF 2 (context was too large):
Do only the FIRST HALF of this task. Focus on analysis and planning.

Task: {task.get('prompt', '')}

In this phase:
1. Read and understand the relevant files
2. Make changes to the first 1-2 files only
3. Document what remains for phase 2

Create completion marker with notes about what's left."""

    elif adaptation == "wait_and_retry":
        # Just retry with same prompt after a delay
        await asyncio.sleep(30)  # Wait 30 seconds for rate limit to clear

    return adapted


def _build_agent_prompt(job: SwarmJob, task: dict, agent_idx: int, total_agents: int) -> str:
    """Build the prompt for a specific agent."""
    owner_files = task.get("owner_files", [])
    owner_str = "\n".join(f"- {f}" for f in owner_files) if owner_files else "- No specific file ownership"

    return f"""## Swarm Agent {agent_idx + 1} of {total_agents}

You are one of {total_agents} parallel agents working on a larger task.

### Your Assignment: {task.get('name', 'Task')}

{task.get('prompt', job.command)}

### File Ownership
You own these files exclusively - focus on these:
{owner_str}

### Working Directory
{job.working_dir}

### Guidelines
1. Focus ONLY on your assigned files/area
2. Do NOT modify files owned by other agents
3. Work autonomously - other agents are running in parallel
4. Be thorough but efficient

### Quality Standards
- Test your changes if applicable
- Ensure no syntax errors
- Leave the codebase better than you found it

Execute your task now.
"""


async def _run_single_agent(swarm_id: str, job: SwarmJob):
    """Run a single Claude agent for the task."""
    import subprocess

    agent = AgentStatusResponse(
        id=f"{swarm_id}-agent-0",
        name="Main Agent",
        status="running",
        current_step="Executing task",
        progress_percent=10
    )
    _swarm_agents[swarm_id] = [agent]
    _swarm_patterns[swarm_id] = []

    try:
        # Run claude directly
        process = await asyncio.create_subprocess_exec(
            "claude",
            "--dangerously-skip-permissions",
            job.command,
            cwd=job.working_dir,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE
        )

        stdout, stderr = await process.communicate()

        agent.progress_percent = 100
        if process.returncode == 0:
            agent.status = "completed"
            agent.current_step = "Done"
            _swarms[swarm_id]["status"] = "completed"
        else:
            agent.status = "failed"
            agent.error = stderr.decode()[:500] if stderr else "Unknown error"
            _swarms[swarm_id]["status"] = "failed"
            _swarms[swarm_id]["error"] = agent.error

        _swarms[swarm_id]["completed_at"] = datetime.utcnow()

    except Exception as e:
        agent.status = "failed"
        agent.error = str(e)
        _swarms[swarm_id]["status"] = "failed"
        _swarms[swarm_id]["error"] = str(e)


async def _run_mock_swarm(swarm_id: str, job: SwarmJob):
    """Mock swarm execution for testing before orchestrator is ready."""
    # Simulate decomposition
    await asyncio.sleep(0.1)

    # Create mock agents
    agent_count = min(3, job.max_agents)
    agents = []
    for i in range(agent_count):
        agent = AgentStatusResponse(
            id=f"{swarm_id}-agent-{i}",
            name=f"Agent {i + 1}",
            status="pending",
            current_step="Initializing",
            progress_percent=0
        )
        agents.append(agent)

    _swarm_agents[swarm_id] = agents
    _swarm_patterns[swarm_id] = []

    # Simulate agent execution
    for i, agent in enumerate(agents):
        agent.status = "running"
        agent.current_step = "Executing task"
        await asyncio.sleep(0.05)

        agent.progress_percent = 50
        agent.current_step = "Processing"
        await asyncio.sleep(0.05)

        agent.progress_percent = 100
        agent.status = "completed"
        agent.current_step = "Done"

    _swarms[swarm_id]["status"] = "completed"
    _swarms[swarm_id]["completed_at"] = datetime.utcnow()


# ============================================================================
# API Router
# ============================================================================

router = APIRouter(prefix="/swarm", tags=["swarm"])


@router.post("", response_model=SwarmJobResponse, status_code=201)
@limiter.limit("10/minute")
async def create_swarm(
    request: Request,
    body: SwarmJobRequest,
    background_tasks: BackgroundTasks,
    api_key: str = Depends(verify_api_key)
):
    """
    Submit a complex job for swarm execution.

    The swarm will:
    1. Decompose the task into subtasks
    2. Build an execution plan (DAG)
    3. Execute subtasks in parallel waves
    4. Aggregate results and reflect on learnings

    Rate limited to 10 requests per minute.
    Requires X-API-Key header if JARVIS_API_KEY is set.
    """
    swarm_id = f"swarm-{uuid.uuid4().hex[:8]}"

    job = SwarmJob(
        id=swarm_id,
        command=body.command,
        working_dir=body.working_dir,
        max_agents=body.max_agents,
        max_minutes=body.max_minutes,
        decomposition_strategy=body.decomposition_strategy,
        enable_learning=body.enable_learning,
        share_patterns_realtime=body.share_patterns_realtime,
        metadata=body.metadata
    )

    _swarms[swarm_id] = {
        "job": job,
        "status": "planning",
        "created_at": datetime.utcnow()
    }

    # Initialize empty collections
    _swarm_agents[swarm_id] = []
    _swarm_patterns[swarm_id] = []

    # Start swarm in background
    background_tasks.add_task(run_swarm_background, swarm_id, job)

    return SwarmJobResponse(
        swarm_id=swarm_id,
        status="planning",
        message="Swarm job submitted, decomposing task..."
    )


@router.get("", response_model=List[SwarmStatusResponse])
async def list_swarms(
    status: Optional[str] = None,
    limit: int = 50
):
    """
    List all swarms with optional status filter.
    """
    swarms = []

    for swarm_id in list(_swarms.keys())[:limit]:
        swarm_data = _swarms[swarm_id]

        # Filter by status if provided
        if status and swarm_data.get("status") != status:
            continue

        swarms.append(_build_swarm_status(swarm_id))

    return swarms


@router.get("/{swarm_id}", response_model=SwarmStatusResponse)
async def get_swarm_status(swarm_id: str):
    """
    Get detailed status of a swarm including all agents.
    """
    return _build_swarm_status(swarm_id)


@router.get("/{swarm_id}/agents", response_model=List[AgentStatusResponse])
async def get_agent_statuses(swarm_id: str):
    """
    Get detailed status of each agent in the swarm.
    """
    _get_swarm(swarm_id)  # Validate swarm exists
    return _swarm_agents.get(swarm_id, [])


@router.get("/{swarm_id}/agents/{agent_id}", response_model=AgentStatusResponse)
async def get_agent_status(swarm_id: str, agent_id: str):
    """
    Get detailed status of a specific agent.
    """
    _get_swarm(swarm_id)  # Validate swarm exists

    agents = _swarm_agents.get(swarm_id, [])
    for agent in agents:
        if agent.id == agent_id:
            return agent

    raise HTTPException(
        status_code=404,
        detail=f"Agent '{agent_id}' not found in swarm '{swarm_id}'"
    )


@router.post("/{swarm_id}/cancel", response_model=CancelResponse)
@limiter.limit("20/minute")
async def cancel_swarm(
    request: Request,
    swarm_id: str,
    api_key: str = Depends(verify_api_key)
):
    """
    Cancel all running agents in a swarm.

    This is a best-effort cancellation - agents may complete their
    current step before stopping.

    Rate limited to 20 requests per minute.
    Requires X-API-Key header if JARVIS_API_KEY is set.
    """
    swarm_data = _get_swarm(swarm_id)

    current_status = swarm_data.get("status")
    if current_status in ("completed", "failed", "cancelled"):
        raise HTTPException(
            status_code=400,
            detail=f"Swarm is already '{current_status}' and cannot be cancelled"
        )

    # Count and cancel running agents
    agents = _swarm_agents.get(swarm_id, [])
    cancelled_count = 0

    for agent in agents:
        if agent.status in ("pending", "running", "retrying"):
            agent.status = "failed"
            agent.error = "Cancelled by user"
            cancelled_count += 1

    # Update swarm status
    _swarms[swarm_id]["status"] = "cancelled"
    _swarms[swarm_id]["cancelled_at"] = datetime.utcnow()

    # Try to cancel via orchestrator if available
    try:
        from .swarm_orchestrator import SwarmOrchestrator
        orchestrator = SwarmOrchestrator()
        orchestrator.cancel_swarm(swarm_id)
    except (ImportError, AttributeError):
        pass  # Orchestrator not available or doesn't have cancel method

    return CancelResponse(
        swarm_id=swarm_id,
        status="cancelled",
        agents_cancelled=cancelled_count,
        message=f"Swarm cancelled, {cancelled_count} agents stopped"
    )


@router.get("/{swarm_id}/patterns", response_model=List[PatternResponse])
async def get_swarm_patterns(
    swarm_id: str,
    pattern_type: Optional[str] = None,
    min_confidence: float = 0.0
):
    """
    Get all patterns discovered by this swarm.

    Patterns are learnings discovered during execution that can be
    shared with other agents or future swarms.
    """
    _get_swarm(swarm_id)  # Validate swarm exists

    patterns = _swarm_patterns.get(swarm_id, [])

    # Filter by type if provided
    if pattern_type:
        patterns = [p for p in patterns if p.pattern_type == pattern_type]

    # Filter by confidence
    patterns = [p for p in patterns if p.confidence >= min_confidence]

    return patterns


@router.get("/{swarm_id}/logs")
async def get_swarm_logs(
    swarm_id: str,
    agent_id: Optional[str] = None,
    tail: int = 100
):
    """
    Get logs from the swarm or a specific agent.
    """
    _get_swarm(swarm_id)  # Validate swarm exists

    # TODO: Implement log retrieval from run directories
    # For now, return placeholder
    return {
        "swarm_id": swarm_id,
        "agent_id": agent_id,
        "logs": [],
        "message": "Log streaming not yet implemented"
    }


# ============================================================================
# WebSocket endpoint for real-time updates (optional enhancement)
# ============================================================================

# TODO: Add WebSocket endpoint for real-time swarm status updates
# @router.websocket("/{swarm_id}/ws")
# async def swarm_websocket(websocket: WebSocket, swarm_id: str):
#     ...
