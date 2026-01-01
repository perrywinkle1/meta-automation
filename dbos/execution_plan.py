"""
Execution Plan Models for Durable Swarm.

This module defines the data models for task decomposition, execution planning,
and swarm job management. These models are used by the SwarmOrchestrator to
manage parallel durable agent execution.
"""
from datetime import datetime
from enum import Enum
from typing import List, Optional, Set, Dict, Any
from pydantic import BaseModel, Field
import uuid


class SwarmStatusEnum(str, Enum):
    """Swarm execution status."""
    PLANNING = "planning"
    RUNNING = "running"
    COMPLETED = "completed"
    FAILED = "failed"
    CANCELLED = "cancelled"
    PARTIAL_FAILURE = "partial_failure"  # Some tasks succeeded, some failed


class TaskStatusEnum(str, Enum):
    """Individual task execution status."""
    PENDING = "pending"
    RUNNING = "running"
    COMPLETED = "completed"
    FAILED = "failed"
    RETRYING = "retrying"
    SKIPPED = "skipped"  # Skipped due to dependency failure


class DecompositionStrategy(str, Enum):
    """Strategy for decomposing tasks into subtasks."""
    AUTO = "auto"      # Let Claude decide how to decompose
    MANUAL = "manual"  # User provides decomposition
    NONE = "none"      # Single task, no decomposition


class SubTask(BaseModel):
    """
    A subtask representing a unit of work for a single agent.

    Each subtask has exclusive ownership of certain files to prevent
    conflicts when multiple agents work in parallel.
    """
    id: str = Field(default_factory=lambda: str(uuid.uuid4())[:8])
    name: str = Field(description="Human-readable name for the subtask")
    prompt: str = Field(description="The task description/prompt for the agent")
    owner_files: List[str] = Field(
        default_factory=list,
        description="Files this agent owns exclusively"
    )
    depends_on: List[str] = Field(
        default_factory=list,
        description="Task IDs that must complete before this task can start"
    )
    priority: int = Field(
        default=0,
        description="Higher priority tasks run earlier within a wave"
    )
    estimated_minutes: int = Field(
        default=20,
        description="Estimated time to complete this task"
    )
    status: TaskStatusEnum = Field(default=TaskStatusEnum.PENDING)
    result: Optional[Dict[str, Any]] = Field(
        default=None,
        description="Result data after task completion"
    )
    error: Optional[str] = Field(
        default=None,
        description="Error message if task failed"
    )
    retry_count: int = Field(default=0)
    max_retries: int = Field(default=2)
    started_at: Optional[datetime] = None
    completed_at: Optional[datetime] = None

    def can_retry(self) -> bool:
        """Check if this task can be retried."""
        return self.retry_count < self.max_retries

    def mark_running(self) -> None:
        """Mark task as running."""
        self.status = TaskStatusEnum.RUNNING
        self.started_at = datetime.utcnow()

    def mark_completed(self, result: Dict[str, Any]) -> None:
        """Mark task as successfully completed."""
        self.status = TaskStatusEnum.COMPLETED
        self.result = result
        self.completed_at = datetime.utcnow()

    def mark_failed(self, error: str) -> None:
        """Mark task as failed."""
        self.status = TaskStatusEnum.FAILED
        self.error = error
        self.completed_at = datetime.utcnow()

    def mark_retrying(self) -> None:
        """Mark task as being retried."""
        self.status = TaskStatusEnum.RETRYING
        self.retry_count += 1
        self.error = None


class ExecutionPlan(BaseModel):
    """
    An execution plan organizing subtasks into dependency waves.

    Tasks within the same wave can run in parallel.
    Tasks in wave N+1 depend on tasks in wave N.
    """
    id: str = Field(default_factory=lambda: str(uuid.uuid4())[:8])
    waves: List[List[SubTask]] = Field(
        default_factory=list,
        description="Subtasks grouped by dependency level"
    )
    total_estimated_minutes: int = Field(default=0)
    created_at: datetime = Field(default_factory=datetime.utcnow)

    def get_wave(self, index: int) -> List[SubTask]:
        """
        Get a specific wave by index.

        Args:
            index: Wave index (0-based)

        Returns:
            List of subtasks in that wave, or empty list if index out of range
        """
        if 0 <= index < len(self.waves):
            return self.waves[index]
        return []

    def get_ready_tasks(self, completed: Set[str]) -> List[SubTask]:
        """
        Get all tasks whose dependencies are satisfied.

        Args:
            completed: Set of completed task IDs

        Returns:
            List of tasks ready to execute
        """
        ready = []
        for wave in self.waves:
            for task in wave:
                if task.status == TaskStatusEnum.PENDING:
                    # Check if all dependencies are satisfied
                    deps_satisfied = all(dep_id in completed for dep_id in task.depends_on)
                    if deps_satisfied:
                        ready.append(task)
        # Sort by priority (higher first)
        return sorted(ready, key=lambda t: t.priority, reverse=True)

    def get_task_by_id(self, task_id: str) -> Optional[SubTask]:
        """Find a task by its ID."""
        for wave in self.waves:
            for task in wave:
                if task.id == task_id:
                    return task
        return None

    def all_completed(self) -> bool:
        """Check if all tasks are completed."""
        for wave in self.waves:
            for task in wave:
                if task.status not in (TaskStatusEnum.COMPLETED, TaskStatusEnum.SKIPPED):
                    return False
        return True

    def has_failures(self) -> bool:
        """Check if any tasks failed."""
        for wave in self.waves:
            for task in wave:
                if task.status == TaskStatusEnum.FAILED:
                    return True
        return False

    def get_completed_task_ids(self) -> Set[str]:
        """Get set of completed task IDs."""
        completed = set()
        for wave in self.waves:
            for task in wave:
                if task.status == TaskStatusEnum.COMPLETED:
                    completed.add(task.id)
        return completed

    def get_failed_tasks(self) -> List[SubTask]:
        """Get all failed tasks."""
        failed = []
        for wave in self.waves:
            for task in wave:
                if task.status == TaskStatusEnum.FAILED:
                    failed.append(task)
        return failed

    @property
    def total_tasks(self) -> int:
        """Get total number of tasks."""
        return sum(len(wave) for wave in self.waves)

    @property
    def completed_count(self) -> int:
        """Get number of completed tasks."""
        count = 0
        for wave in self.waves:
            for task in wave:
                if task.status == TaskStatusEnum.COMPLETED:
                    count += 1
        return count

    @property
    def failed_count(self) -> int:
        """Get number of failed tasks."""
        count = 0
        for wave in self.waves:
            for task in wave:
                if task.status == TaskStatusEnum.FAILED:
                    count += 1
        return count


class SwarmContext(BaseModel):
    """
    Context shared between agents in a swarm.

    This allows agents to share discoveries and patterns in real-time.
    """
    swarm_id: str
    working_dir: str
    patterns_channel: Optional[str] = None  # Redis pub/sub channel
    shared_files: List[str] = Field(default_factory=list)
    environment: Dict[str, str] = Field(default_factory=dict)


class SwarmJob(BaseModel):
    """
    A swarm job request.

    Represents a complex task that will be decomposed and executed
    by multiple parallel agents.
    """
    id: str = Field(default_factory=lambda: str(uuid.uuid4())[:8])
    command: str = Field(description="The user's original request/task")
    working_dir: str = Field(description="Working directory for all agents")
    max_agents: int = Field(
        default=10,
        description="Maximum number of parallel agents"
    )
    max_minutes: int = Field(
        default=60,
        description="Total swarm timeout in minutes"
    )
    decomposition_strategy: DecompositionStrategy = Field(
        default=DecompositionStrategy.AUTO
    )
    enable_learning: bool = Field(
        default=True,
        description="Enable self-improvement learning"
    )
    share_patterns_realtime: bool = Field(
        default=True,
        description="Share patterns between agents via Redis"
    )
    context_files: List[str] = Field(
        default_factory=list,
        description="Files to provide as context to all agents"
    )
    validation_command: Optional[str] = Field(
        default=None,
        description="Command to run for final validation"
    )
    metadata: Dict[str, Any] = Field(default_factory=dict)
    created_at: datetime = Field(default_factory=datetime.utcnow)

    def to_swarm_context(self) -> SwarmContext:
        """Create a SwarmContext for this job."""
        return SwarmContext(
            swarm_id=self.id,
            working_dir=self.working_dir,
            patterns_channel=f"swarm:{self.id}:patterns" if self.share_patterns_realtime else None,
            shared_files=self.context_files,
            environment={
                "SWARM_ID": self.id,
                "SWARM_LEARNING": "1" if self.enable_learning else "0",
            }
        )


class AgentSummary(BaseModel):
    """Summary of an individual agent's status within a swarm."""
    id: str
    name: str
    task_id: str
    status: TaskStatusEnum
    current_step: str = ""
    progress_percent: int = 0
    last_checkpoint: Optional[datetime] = None
    checkpoint_count: int = 0
    patterns_contributed: int = 0
    patterns_received: int = 0
    error: Optional[str] = None


class SwarmStatus(BaseModel):
    """
    Status of a running or completed swarm.

    Provides visibility into all agents and overall progress.
    """
    id: str
    status: SwarmStatusEnum
    total_tasks: int = 0
    completed_tasks: int = 0
    failed_tasks: int = 0
    running_tasks: int = 0
    started_at: datetime = Field(default_factory=datetime.utcnow)
    completed_at: Optional[datetime] = None
    estimated_completion: Optional[datetime] = None
    patterns_discovered: int = 0
    patterns_shared: int = 0
    current_wave: int = 0
    total_waves: int = 0
    agents: List[AgentSummary] = Field(default_factory=list)
    error: Optional[str] = None

    def update_from_plan(self, plan: ExecutionPlan) -> None:
        """Update status from an execution plan."""
        self.total_tasks = plan.total_tasks
        self.completed_tasks = plan.completed_count
        self.failed_tasks = plan.failed_count
        self.total_waves = len(plan.waves)


class SwarmResult(BaseModel):
    """
    Final result of a completed swarm execution.

    Contains aggregated results from all agents and any patterns discovered.
    """
    swarm_id: str
    status: SwarmStatusEnum
    task_results: Dict[str, Dict[str, Any]] = Field(
        default_factory=dict,
        description="Results from each task, keyed by task ID"
    )
    aggregated_outputs: Dict[str, Any] = Field(
        default_factory=dict,
        description="Combined outputs from all tasks"
    )
    patterns_discovered: List[Dict[str, Any]] = Field(
        default_factory=list,
        description="Patterns discovered during execution"
    )
    validation_passed: bool = False
    validation_output: Optional[str] = None
    total_duration_seconds: float = 0
    started_at: datetime = Field(default_factory=datetime.utcnow)
    completed_at: Optional[datetime] = None
    error: Optional[str] = None

    @property
    def success(self) -> bool:
        """Check if the swarm completed successfully."""
        return self.status == SwarmStatusEnum.COMPLETED and self.validation_passed


class WaveExecutionResult(BaseModel):
    """Result of executing a single wave of tasks."""
    wave_index: int
    task_results: Dict[str, Dict[str, Any]] = Field(default_factory=dict)
    all_succeeded: bool = True
    failed_task_ids: List[str] = Field(default_factory=list)
    patterns_discovered: List[Dict[str, Any]] = Field(default_factory=list)
    duration_seconds: float = 0
