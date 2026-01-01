"""
Swarm Orchestrator for Durable Swarm.

This module implements the core orchestrator that manages parallel durable
agent execution. It handles task decomposition, dependency planning,
parallel execution, and result aggregation.

The orchestrator uses DBOS for durable execution - if the system crashes,
it resumes from the last checkpoint without re-executing completed work.
"""
import os
import json
import shlex
import subprocess
import asyncio
from datetime import datetime
from typing import List, Dict, Any, Optional, Set, Tuple
from concurrent.futures import ThreadPoolExecutor, as_completed
import uuid

from dbos import DBOS

from execution_plan import (
    SubTask, ExecutionPlan, SwarmJob, SwarmStatus, SwarmResult,
    SwarmContext, WaveExecutionResult, TaskStatusEnum, SwarmStatusEnum,
    DecompositionStrategy, AgentSummary
)


# Maximum number of concurrent agents in a wave
MAX_CONCURRENT_AGENTS = int(os.environ.get("SWARM_MAX_PARALLEL_AGENTS", "10"))

# Timeout for decomposition step (seconds)
DECOMPOSITION_TIMEOUT = 120

# Retry settings
MAX_TASK_RETRIES = 2


class SwarmOrchestrator:
    """
    Orchestrates parallel durable agent execution.

    Responsibilities:
    - Decompose complex tasks into subtasks
    - Schedule subtasks respecting dependencies
    - Monitor agent progress
    - Handle failures and retries
    - Aggregate results
    - Share patterns between agents in real-time
    """

    def __init__(self):
        self.meta_home = os.environ.get(
            "META_AUTOMATION_HOME",
            os.path.expanduser("~/meta-automation")
        )
        self.jarvis_bin = os.path.join(self.meta_home, "bin", "jarvis")

    def _safe_path(self, base_dir: str, subpath: str) -> str:
        """
        Ensure path is within base directory to prevent path traversal attacks.

        Args:
            base_dir: The base directory that paths must be within
            subpath: The subpath to validate

        Returns:
            The validated full path

        Raises:
            ValueError: If path traversal is detected
        """
        # Reject paths containing '..' before even resolving
        if '..' in subpath:
            raise ValueError(f"Path traversal detected: {subpath}")

        full_path = os.path.realpath(os.path.join(base_dir, subpath))
        base_real = os.path.realpath(base_dir)

        # Ensure the resolved path is within the base directory
        if not full_path.startswith(base_real + os.sep) and full_path != base_real:
            raise ValueError(f"Path traversal detected: {subpath}")

        return full_path

    @DBOS.workflow()
    def run_swarm(self, job_dict: Dict[str, Any]) -> Dict[str, Any]:
        """
        Main durable workflow for swarm execution.

        This workflow is checkpointed at each step, allowing recovery
        from crashes without re-executing completed work.

        Args:
            job_dict: Serialized SwarmJob dictionary

        Returns:
            Serialized SwarmResult dictionary
        """
        job = SwarmJob(**job_dict)
        started_at = datetime.utcnow()

        try:
            # Step 1: Decompose task into subtasks
            subtasks = self.step_decompose(job)

            # Handle case where decomposition returns a single task
            if not subtasks:
                subtasks = [SubTask(
                    id="main",
                    name="Main Task",
                    prompt=job.command,
                    owner_files=[],
                    depends_on=[],
                    estimated_minutes=job.max_minutes
                )]

            # Step 2: Build execution plan (organize into waves)
            plan = self.step_build_plan(subtasks, job.max_agents)

            # Step 3: Execute waves of parallel tasks
            results = self.step_execute_plan(job, plan)

            # Step 4: Aggregate results and run final validation
            final = self.step_aggregate(job, plan, results, started_at)

            return final.model_dump()

        except Exception as e:
            # Return a failed result if an unhandled error occurs
            return SwarmResult(
                swarm_id=job.id,
                status=SwarmStatusEnum.FAILED,
                error=str(e),
                started_at=started_at,
                completed_at=datetime.utcnow()
            ).model_dump()

    @DBOS.step()
    def step_decompose(self, job: SwarmJob) -> List[SubTask]:
        """
        Use Claude to decompose task into subtasks.

        This step analyzes the user's request and breaks it down into
        independent units of work that can be executed in parallel.

        Args:
            job: The swarm job to decompose

        Returns:
            List of subtasks with dependencies identified
        """
        if job.decomposition_strategy == DecompositionStrategy.NONE:
            # Single task, no decomposition
            return [SubTask(
                id="main",
                name="Main Task",
                prompt=job.command,
                owner_files=[],
                depends_on=[],
                estimated_minutes=job.max_minutes
            )]

        if job.decomposition_strategy == DecompositionStrategy.MANUAL:
            # Manual decomposition should be in metadata
            manual_tasks = job.metadata.get("subtasks", [])
            return [SubTask(**t) for t in manual_tasks]

        # AUTO decomposition: Use Claude to analyze and decompose
        decomposition_prompt = self._build_decomposition_prompt(job)

        try:
            result = self._call_claude_for_decomposition(decomposition_prompt, job)
            subtasks = self._parse_decomposition_result(result)

            # Validate and fix any issues with the decomposition
            subtasks = self._validate_subtasks(subtasks, job)

            return subtasks

        except Exception as e:
            # Fall back to single task on decomposition failure
            return [SubTask(
                id="main",
                name="Main Task",
                prompt=job.command,
                owner_files=[],
                depends_on=[],
                estimated_minutes=job.max_minutes,
                metadata={"decomposition_error": str(e)}
            )]

    def _build_decomposition_prompt(self, job: SwarmJob) -> str:
        """Build the prompt for Claude to decompose the task."""
        return f"""You are a task decomposition expert. Analyze this task and break it down into
subtasks that can be executed by parallel agents.

## Task
{job.command}

## Working Directory
{job.working_dir}

## Context Files
{chr(10).join(f'- {f}' for f in job.context_files) if job.context_files else 'None provided'}

## Constraints
- Maximum {job.max_agents} parallel agents
- Each subtask should take roughly 10-30 minutes
- Each subtask should own specific files to avoid conflicts
- Identify dependencies between subtasks

## Output Format
Return a JSON array of subtasks. Each subtask should have:
- id: Short unique identifier (e.g., "auth", "api", "tests")
- name: Human-readable name
- prompt: Detailed instructions for the agent
- owner_files: List of file patterns this agent owns exclusively (e.g., ["src/auth/**", "tests/auth/**"])
- depends_on: List of task IDs that must complete first (empty list if no dependencies)
- priority: Integer 0-10, higher runs first within same wave
- estimated_minutes: Estimated time (10-30)

Example:
```json
[
  {{
    "id": "db",
    "name": "Database Schema",
    "prompt": "Create the database schema with Prisma...",
    "owner_files": ["prisma/**", "src/db/**"],
    "depends_on": [],
    "priority": 10,
    "estimated_minutes": 15
  }},
  {{
    "id": "auth",
    "name": "Authentication",
    "prompt": "Implement JWT authentication...",
    "owner_files": ["src/auth/**", "tests/auth/**"],
    "depends_on": ["db"],
    "priority": 8,
    "estimated_minutes": 20
  }}
]
```

Respond with ONLY the JSON array, no additional text.
"""

    def _call_claude_for_decomposition(
        self, prompt: str, job: SwarmJob
    ) -> str:
        """Call Claude to get task decomposition."""
        # Use the jarvis-orchestrator or claude CLI
        orchestrator_bin = os.path.join(self.meta_home, "bin", "jarvis-orchestrator")

        if os.path.isfile(orchestrator_bin):
            # Use jarvis-orchestrator if available
            cmd = [
                orchestrator_bin,
                "--decompose",
                "--prompt", prompt,
                "--dir", job.working_dir
            ]
        else:
            # Fall back to claude CLI directly
            cmd = [
                "claude",
                "--print",
                prompt
            ]

        result = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=DECOMPOSITION_TIMEOUT,
            cwd=job.working_dir
        )

        if result.returncode != 0:
            raise RuntimeError(f"Decomposition failed: {result.stderr}")

        return result.stdout

    def _parse_decomposition_result(self, result: str) -> List[SubTask]:
        """Parse Claude's decomposition output into SubTask objects."""
        # Extract JSON from the result (handle markdown code blocks)
        json_str = result.strip()

        # Handle markdown code blocks
        if "```json" in json_str:
            start = json_str.index("```json") + 7
            end = json_str.index("```", start)
            json_str = json_str[start:end].strip()
        elif "```" in json_str:
            start = json_str.index("```") + 3
            end = json_str.index("```", start)
            json_str = json_str[start:end].strip()

        tasks_data = json.loads(json_str)

        subtasks = []
        for task_data in tasks_data:
            subtask = SubTask(
                id=task_data.get("id", str(uuid.uuid4())[:8]),
                name=task_data.get("name", "Unnamed Task"),
                prompt=task_data.get("prompt", ""),
                owner_files=task_data.get("owner_files", []),
                depends_on=task_data.get("depends_on", []),
                priority=task_data.get("priority", 0),
                estimated_minutes=task_data.get("estimated_minutes", 20)
            )
            subtasks.append(subtask)

        return subtasks

    def _validate_subtasks(
        self, subtasks: List[SubTask], job: SwarmJob
    ) -> List[SubTask]:
        """Validate and fix subtasks."""
        task_ids = {t.id for t in subtasks}

        for task in subtasks:
            # Remove invalid dependencies
            task.depends_on = [
                dep for dep in task.depends_on
                if dep in task_ids and dep != task.id
            ]

            # Ensure estimated time is reasonable
            task.estimated_minutes = max(5, min(60, task.estimated_minutes))

        return subtasks

    @DBOS.step()
    def step_build_plan(
        self, subtasks: List[SubTask], max_agents: int
    ) -> ExecutionPlan:
        """
        Organize subtasks into dependency waves.

        Uses topological sorting to group tasks by dependency level.
        Tasks in the same wave can run in parallel.

        Args:
            subtasks: List of subtasks to organize
            max_agents: Maximum concurrent agents

        Returns:
            ExecutionPlan with waves of parallel tasks
        """
        if not subtasks:
            return ExecutionPlan(waves=[], total_estimated_minutes=0)

        # Build dependency graph
        task_map = {t.id: t for t in subtasks}
        in_degree = {t.id: 0 for t in subtasks}
        dependents: Dict[str, List[str]] = {t.id: [] for t in subtasks}

        for task in subtasks:
            for dep_id in task.depends_on:
                if dep_id in task_map:
                    in_degree[task.id] += 1
                    dependents[dep_id].append(task.id)

        # Topological sort using Kahn's algorithm
        waves: List[List[SubTask]] = []
        remaining = set(task_map.keys())

        while remaining:
            # Find all tasks with no pending dependencies
            ready = [
                task_id for task_id in remaining
                if in_degree[task_id] == 0
            ]

            if not ready:
                # Cycle detected - break arbitrarily
                ready = [list(remaining)[0]]

            # Sort by priority (higher first) within the wave
            ready.sort(key=lambda tid: task_map[tid].priority, reverse=True)

            # Create wave (respect max_agents limit)
            wave = []
            for task_id in ready:
                if len(wave) < max_agents:
                    wave.append(task_map[task_id])
                    remaining.remove(task_id)

                    # Update in-degrees for dependent tasks
                    for dependent_id in dependents[task_id]:
                        in_degree[dependent_id] -= 1

            waves.append(wave)

        # Calculate total estimated time (sequential waves)
        total_minutes = 0
        for wave in waves:
            # Each wave takes as long as its longest task
            if wave:
                total_minutes += max(t.estimated_minutes for t in wave)

        return ExecutionPlan(
            waves=waves,
            total_estimated_minutes=total_minutes
        )

    @DBOS.step()
    def step_execute_plan(
        self, job: SwarmJob, plan: ExecutionPlan
    ) -> Dict[str, Dict[str, Any]]:
        """
        Execute each wave, spawning parallel agents.

        Tasks within a wave are executed concurrently.
        Waves are executed sequentially (wave N+1 waits for wave N).

        Args:
            job: The swarm job
            plan: The execution plan with waves

        Returns:
            Dictionary mapping task IDs to their results
        """
        all_results: Dict[str, Dict[str, Any]] = {}
        swarm_context = job.to_swarm_context()

        for wave_idx, wave in enumerate(plan.waves):
            wave_result = self._execute_wave(
                job, wave, wave_idx, swarm_context, plan.get_completed_task_ids()
            )

            # Store results
            all_results.update(wave_result.task_results)

            # Check for critical failures
            if wave_result.failed_task_ids:
                # Decide whether to continue or abort
                # For now, we continue and let dependent tasks be skipped
                self._mark_dependents_as_skipped(
                    plan, set(wave_result.failed_task_ids)
                )

        return all_results

    def _execute_wave(
        self,
        job: SwarmJob,
        wave: List[SubTask],
        wave_idx: int,
        context: SwarmContext,
        completed_ids: Set[str]
    ) -> WaveExecutionResult:
        """
        Execute all tasks in a wave in parallel.

        Uses ThreadPoolExecutor for concurrent execution within DBOS.

        Args:
            job: The swarm job
            wave: List of tasks to execute in parallel
            wave_idx: Index of this wave
            context: Shared swarm context
            completed_ids: Set of already completed task IDs

        Returns:
            WaveExecutionResult with all task results
        """
        start_time = datetime.utcnow()
        result = WaveExecutionResult(wave_index=wave_idx)

        if not wave:
            return result

        # Filter out tasks that should be skipped
        tasks_to_run = [
            t for t in wave
            if t.status not in (TaskStatusEnum.SKIPPED, TaskStatusEnum.COMPLETED)
        ]

        if not tasks_to_run:
            return result

        # Execute tasks in parallel using ThreadPoolExecutor
        max_workers = min(len(tasks_to_run), MAX_CONCURRENT_AGENTS, job.max_agents)

        with ThreadPoolExecutor(max_workers=max_workers) as executor:
            future_to_task = {
                executor.submit(
                    self._execute_single_task,
                    job, task, context
                ): task
                for task in tasks_to_run
            }

            for future in as_completed(future_to_task):
                task = future_to_task[future]
                try:
                    task_result = future.result()
                    result.task_results[task.id] = task_result

                    if task_result.get("status") == "completed":
                        task.mark_completed(task_result)
                    else:
                        # Check if we should retry
                        if task.can_retry():
                            task.mark_retrying()
                            retry_result = self._execute_single_task(job, task, context)
                            result.task_results[task.id] = retry_result
                            if retry_result.get("status") == "completed":
                                task.mark_completed(retry_result)
                            else:
                                task.mark_failed(retry_result.get("error", "Unknown error"))
                                result.failed_task_ids.append(task.id)
                                result.all_succeeded = False
                        else:
                            task.mark_failed(task_result.get("error", "Unknown error"))
                            result.failed_task_ids.append(task.id)
                            result.all_succeeded = False

                except Exception as e:
                    task.mark_failed(str(e))
                    result.task_results[task.id] = {
                        "status": "failed",
                        "error": str(e)
                    }
                    result.failed_task_ids.append(task.id)
                    result.all_succeeded = False

        result.duration_seconds = (datetime.utcnow() - start_time).total_seconds()
        return result

    def _execute_single_task(
        self,
        job: SwarmJob,
        task: SubTask,
        context: SwarmContext
    ) -> Dict[str, Any]:
        """
        Execute a single task using jarvis.

        Args:
            job: The parent swarm job
            task: The subtask to execute
            context: Swarm context for pattern sharing

        Returns:
            Task result dictionary
        """
        task.mark_running()

        # Build enhanced prompt with swarm context
        enhanced_prompt = self._build_task_prompt(job, task, context)

        # Track temp files for cleanup
        temp_files: List[str] = []

        # Create a temporary prompt file
        prompt_file = os.path.join(
            job.working_dir,
            f".swarm-task-{task.id}.md"
        )
        temp_files.append(prompt_file)

        log_file = os.path.join(
            job.working_dir,
            f".swarm-task-{task.id}.log"
        )

        try:
            with open(prompt_file, "w") as f:
                f.write(enhanced_prompt)

            # Build jarvis command
            cmd = [
                self.jarvis_bin,
                enhanced_prompt[:1000],  # First 1000 chars as command summary
                "--dir", job.working_dir,
                "--non-interactive"
            ]

            # Set timeout based on estimated time, capped to job max
            timeout_seconds = min(task.estimated_minutes * 60 * 1.5, job.max_minutes * 60)

            start_time = datetime.utcnow()

            with open(log_file, "w") as log:
                result = subprocess.run(
                    cmd,
                    cwd=job.working_dir,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    timeout=timeout_seconds,
                    env={
                        **os.environ,
                        "SWARM_ID": context.swarm_id,
                        "SWARM_TASK_ID": task.id,
                        "SWARM_TASK_NAME": task.name,
                        "SWARM_OWNER_FILES": ",".join(task.owner_files),
                        "SWARM_FEATURE_QUALITY_GATES": "1",
                        "SWARM_AUTONOMY_MODE": "permissive",
                        "SWARM_LEARNING": context.environment.get("SWARM_LEARNING", "1"),
                    }
                )

            duration = (datetime.utcnow() - start_time).total_seconds()

            if result.returncode == 0:
                return {
                    "status": "completed",
                    "exit_code": 0,
                    "log_file": log_file,
                    "duration_seconds": duration
                }
            else:
                return {
                    "status": "failed",
                    "exit_code": result.returncode,
                    "log_file": log_file,
                    "duration_seconds": duration,
                    "error": f"Exit code {result.returncode}"
                }

        except subprocess.TimeoutExpired:
            return {
                "status": "timeout",
                "exit_code": 124,
                "log_file": log_file,
                "error": f"Task timed out after {timeout_seconds} seconds"
            }
        except Exception as e:
            return {
                "status": "failed",
                "exit_code": 1,
                "error": str(e)
            }
        finally:
            # Clean up temp files
            for f in temp_files:
                try:
                    os.unlink(f)
                except OSError:
                    pass

    def _build_task_prompt(
        self,
        job: SwarmJob,
        task: SubTask,
        context: SwarmContext
    ) -> str:
        """Build the enhanced prompt for a task."""
        return f"""# Swarm Task: {task.name}

## Task ID
{task.id}

## Your Assignment
{task.prompt}

## File Ownership
You own these files exclusively - no other agent will modify them:
{chr(10).join(f'- {f}' for f in task.owner_files) if task.owner_files else '- No exclusive file ownership'}

## Working Directory
{job.working_dir}

## Swarm Context
- Swarm ID: {context.swarm_id}
- You are Agent {task.id} in a parallel swarm
- Other agents are working on related tasks simultaneously
- Focus on YOUR assigned files only

## Context Files
{chr(10).join(f'- {f}' for f in context.shared_files) if context.shared_files else 'None'}

## Guidelines
1. Only modify files you own
2. If you need to use code from other files, read but don't modify
3. Leave clear interfaces for other agents
4. Document any assumptions about other components
5. Run tests for your component if applicable

Execute this task thoroughly. Report progress and any issues encountered.
"""

    def _mark_dependents_as_skipped(
        self,
        plan: ExecutionPlan,
        failed_ids: Set[str]
    ) -> None:
        """Mark tasks that depend on failed tasks as skipped."""
        # Build set of all transitively failed dependencies
        to_skip = set(failed_ids)

        changed = True
        while changed:
            changed = False
            for wave in plan.waves:
                for task in wave:
                    if task.status == TaskStatusEnum.PENDING:
                        # Check if any dependency is failed/skipped
                        if any(dep in to_skip for dep in task.depends_on):
                            task.status = TaskStatusEnum.SKIPPED
                            task.error = "Dependency failed"
                            to_skip.add(task.id)
                            changed = True

    @DBOS.step()
    def step_aggregate(
        self,
        job: SwarmJob,
        plan: ExecutionPlan,
        results: Dict[str, Dict[str, Any]],
        started_at: datetime
    ) -> SwarmResult:
        """
        Aggregate results from all tasks and run final validation.

        Args:
            job: The swarm job
            plan: The execution plan
            results: Results from all tasks
            started_at: When the swarm started

        Returns:
            Final SwarmResult
        """
        completed_at = datetime.utcnow()
        duration = (completed_at - started_at).total_seconds()

        # Determine overall status
        if plan.all_completed() and not plan.has_failures():
            status = SwarmStatusEnum.COMPLETED
        elif plan.has_failures() and plan.completed_count > 0:
            status = SwarmStatusEnum.PARTIAL_FAILURE
        elif plan.has_failures():
            status = SwarmStatusEnum.FAILED
        else:
            status = SwarmStatusEnum.COMPLETED

        # Run final validation if specified
        validation_passed = True
        validation_output = None

        if job.validation_command and status != SwarmStatusEnum.FAILED:
            try:
                val_result = subprocess.run(
                    shlex.split(job.validation_command),
                    shell=False,
                    cwd=job.working_dir,
                    capture_output=True,
                    text=True,
                    timeout=300
                )
                validation_passed = val_result.returncode == 0
                validation_output = val_result.stdout[:2000] if val_result.stdout else None
            except Exception as e:
                validation_passed = False
                validation_output = str(e)

        # Build aggregated outputs
        aggregated = {
            "completed_tasks": plan.completed_count,
            "failed_tasks": plan.failed_count,
            "total_tasks": plan.total_tasks,
            "log_files": [
                r.get("log_file") for r in results.values()
                if r.get("log_file")
            ]
        }

        # Collect any patterns discovered
        patterns = self._collect_patterns(job, results)

        return SwarmResult(
            swarm_id=job.id,
            status=status,
            task_results=results,
            aggregated_outputs=aggregated,
            patterns_discovered=patterns,
            validation_passed=validation_passed,
            validation_output=validation_output,
            total_duration_seconds=duration,
            started_at=started_at,
            completed_at=completed_at
        )

    def _collect_patterns(
        self,
        job: SwarmJob,
        results: Dict[str, Dict[str, Any]]
    ) -> List[Dict[str, Any]]:
        """Collect patterns discovered during execution."""
        patterns = []

        if not job.enable_learning:
            return patterns

        # Look for pattern files in working directory
        try:
            pattern_dir = self._safe_path(job.working_dir, ".swarm-patterns")
        except ValueError:
            # Path traversal detected, skip pattern collection
            return patterns

        if os.path.isdir(pattern_dir):
            for filename in os.listdir(pattern_dir):
                if filename.endswith(".json"):
                    try:
                        # Validate each file path as well
                        file_path = self._safe_path(pattern_dir, filename)
                        with open(file_path) as f:
                            pattern = json.load(f)
                            patterns.append(pattern)
                    except (ValueError, Exception):
                        # Skip files with path traversal or parse errors
                        pass

        return patterns


# ============================================================================
# Convenience functions for direct workflow invocation
# ============================================================================

@DBOS.workflow()
def run_swarm_workflow(job_dict: Dict[str, Any]) -> Dict[str, Any]:
    """
    Wrapper workflow function for running a swarm.

    This is the main entry point for starting a swarm execution.

    Args:
        job_dict: Serialized SwarmJob dictionary

    Returns:
        Serialized SwarmResult dictionary
    """
    orchestrator = SwarmOrchestrator()
    return orchestrator.run_swarm(job_dict)


def create_swarm_job(
    command: str,
    working_dir: str,
    max_agents: int = 10,
    max_minutes: int = 60,
    decomposition_strategy: str = "auto",
    enable_learning: bool = True,
    context_files: Optional[List[str]] = None,
    validation_command: Optional[str] = None
) -> SwarmJob:
    """
    Create a SwarmJob with sensible defaults.

    Args:
        command: The user's task/request
        working_dir: Working directory for all agents
        max_agents: Maximum parallel agents
        max_minutes: Total swarm timeout
        decomposition_strategy: How to decompose ("auto", "manual", "none")
        enable_learning: Enable self-improvement
        context_files: Files to provide as context
        validation_command: Command for final validation

    Returns:
        Configured SwarmJob
    """
    return SwarmJob(
        command=command,
        working_dir=working_dir,
        max_agents=max_agents,
        max_minutes=max_minutes,
        decomposition_strategy=DecompositionStrategy(decomposition_strategy),
        enable_learning=enable_learning,
        share_patterns_realtime=True,
        context_files=context_files or [],
        validation_command=validation_command
    )
