"""
Pydantic models for Jarvis DBOS workflows.
"""
from enum import Enum
from typing import Optional, List, Dict, Any
from pydantic import BaseModel, Field
from datetime import datetime


class JobStatus(str, Enum):
    """Job execution status."""
    PENDING = "pending"
    PLANNING = "planning"
    EXECUTING = "executing"
    VALIDATING = "validating"
    COMPLETED = "completed"
    FAILED = "failed"
    TIMEOUT = "timeout"


class JobPriority(str, Enum):
    """Job priority levels."""
    LOW = "low"
    NORMAL = "normal"
    HIGH = "high"
    CRITICAL = "critical"


class ValidationConfig(BaseModel):
    """Quality gate validation configuration."""
    files_must_exist: List[str] = Field(default_factory=list)
    command: Optional[str] = None
    lint: Optional[str] = None
    test: Optional[str] = None
    min_quality_score: Optional[float] = None


class BudgetConfig(BaseModel):
    """Task budget constraints."""
    max_minutes: int = 30
    max_dollars: Optional[float] = None
    require_approval_above: Optional[float] = None


class CapabilitiesConfig(BaseModel):
    """Agent capability configuration."""
    browser: bool = False
    mcp: bool = False
    git: bool = True
    write: bool = True


class JarvisJob(BaseModel):
    """A Jarvis job request."""
    id: str = Field(description="Unique job identifier")
    command: str = Field(description="The task/prompt to execute")
    working_dir: str = Field(description="Working directory for execution")
    priority: JobPriority = JobPriority.NORMAL
    budget: BudgetConfig = Field(default_factory=BudgetConfig)
    capabilities: CapabilitiesConfig = Field(default_factory=CapabilitiesConfig)
    validation: ValidationConfig = Field(default_factory=ValidationConfig)
    context_files: List[str] = Field(default_factory=list)
    metadata: Dict[str, Any] = Field(default_factory=dict)
    created_at: datetime = Field(default_factory=datetime.utcnow)


class JobCheckpoint(BaseModel):
    """Checkpoint data saved at each workflow step."""
    step: str
    status: JobStatus
    timestamp: datetime = Field(default_factory=datetime.utcnow)
    data: Dict[str, Any] = Field(default_factory=dict)
    error: Optional[str] = None


class JobResult(BaseModel):
    """Result of a completed job."""
    job_id: str
    status: JobStatus
    exit_code: int = 0
    duration_seconds: float = 0
    checkpoints: List[JobCheckpoint] = Field(default_factory=list)
    outputs: Dict[str, Any] = Field(default_factory=dict)
    validation_result: Optional[Dict[str, Any]] = None
    error: Optional[str] = None
    completed_at: Optional[datetime] = None


class WorkflowHandle(BaseModel):
    """Handle for tracking a running workflow."""
    workflow_id: str
    job_id: str
    status: JobStatus
    started_at: datetime = Field(default_factory=datetime.utcnow)
    log_file: Optional[str] = None
