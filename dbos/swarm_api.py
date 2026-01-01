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

from .models import JobStatus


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

    This connects to the SwarmOrchestrator (created by another agent).
    Falls back to mock execution if orchestrator not available.
    """
    try:
        # Update status to running
        _swarms[swarm_id]["status"] = "running"
        _swarms[swarm_id]["started_at"] = datetime.utcnow()

        # Try to import and use the orchestrator
        try:
            from .swarm_orchestrator import SwarmOrchestrator
            orchestrator = SwarmOrchestrator()
            result = await asyncio.to_thread(orchestrator.run_swarm, job)

            _swarms[swarm_id]["status"] = "completed"
            _swarms[swarm_id]["result"] = result
            _swarms[swarm_id]["completed_at"] = datetime.utcnow()

        except ImportError:
            # Orchestrator not yet implemented - use mock
            await _run_mock_swarm(swarm_id, job)

    except Exception as e:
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
