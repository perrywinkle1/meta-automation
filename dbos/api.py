"""
FastAPI endpoints for Jarvis DBOS worker.

Provides REST API for:
- Submitting jobs
- Checking job status
- Listing jobs
- Cancelling jobs
"""
import os
import uuid
from datetime import datetime
from typing import Optional, List
from fastapi import FastAPI, HTTPException, BackgroundTasks
from pydantic import BaseModel, Field
from dbos import DBOS

from models import (
    JarvisJob, JobResult, JobStatus, JobPriority,
    BudgetConfig, CapabilitiesConfig, ValidationConfig,
    WorkflowHandle
)
from workflows import jarvis_workflow, batch_workflow
from swarm_api import router as swarm_router


# ============================================================================
# Request/Response Models
# ============================================================================

class SubmitJobRequest(BaseModel):
    """Request to submit a new job."""
    command: str = Field(description="The task/prompt to execute")
    working_dir: Optional[str] = Field(
        default=None,
        description="Working directory (defaults to ~/jarvis-workspace)"
    )
    priority: JobPriority = JobPriority.NORMAL
    max_minutes: int = Field(default=30, ge=1, le=480)
    capabilities: Optional[CapabilitiesConfig] = None
    validation: Optional[ValidationConfig] = None
    context_files: List[str] = Field(default_factory=list)
    metadata: dict = Field(default_factory=dict)


class SubmitJobResponse(BaseModel):
    """Response after submitting a job."""
    job_id: str
    workflow_id: str
    status: str
    message: str


class JobStatusResponse(BaseModel):
    """Response for job status query."""
    job_id: str
    status: JobStatus
    started_at: Optional[datetime] = None
    completed_at: Optional[datetime] = None
    duration_seconds: Optional[float] = None
    exit_code: Optional[int] = None
    log_file: Optional[str] = None
    error: Optional[str] = None


class BatchSubmitRequest(BaseModel):
    """Request to submit multiple jobs."""
    jobs: List[SubmitJobRequest]


class BatchSubmitResponse(BaseModel):
    """Response after submitting batch jobs."""
    batch_id: str
    job_count: int
    workflow_id: str
    status: str


# ============================================================================
# In-memory job tracking (will be replaced by DBOS queries in production)
# ============================================================================

_job_handles: dict[str, WorkflowHandle] = {}
_job_results: dict[str, JobResult] = {}


def _store_handle(job_id: str, workflow_id: str):
    """Store a workflow handle for tracking."""
    _job_handles[job_id] = WorkflowHandle(
        workflow_id=workflow_id,
        job_id=job_id,
        status=JobStatus.PENDING,
        started_at=datetime.utcnow()
    )


def _update_result(job_id: str, result: dict):
    """Update job result after completion."""
    _job_results[job_id] = JobResult(**result)
    if job_id in _job_handles:
        _job_handles[job_id].status = JobStatus(_job_results[job_id].status)


# ============================================================================
# FastAPI Application
# ============================================================================

app = FastAPI(
    title="Jarvis DBOS Worker",
    description="Durable execution worker for Jarvis AI agent orchestration",
    version="1.0.0"
)

# Include swarm management router
app.include_router(swarm_router)


@app.on_event("startup")
async def startup():
    """Initialize DBOS on startup."""
    DBOS.launch()


@app.on_event("shutdown")
async def shutdown():
    """Cleanup on shutdown."""
    DBOS.destroy()


@app.get("/health")
async def health_check():
    """Health check endpoint."""
    return {
        "status": "healthy",
        "service": "jarvis-dbos-worker",
        "timestamp": datetime.utcnow().isoformat()
    }


@app.post("/jobs", response_model=SubmitJobResponse)
async def submit_job(request: SubmitJobRequest, background_tasks: BackgroundTasks):
    """
    Submit a new Jarvis job for execution.

    The job runs durably - if the worker crashes, it resumes from
    the last checkpoint when restarted.
    """
    job_id = f"jarvis-{uuid.uuid4().hex[:12]}"
    working_dir = request.working_dir or os.path.expanduser("~/jarvis-workspace")

    # Create job object
    job = JarvisJob(
        id=job_id,
        command=request.command,
        working_dir=working_dir,
        priority=request.priority,
        budget=BudgetConfig(max_minutes=request.max_minutes),
        capabilities=request.capabilities or CapabilitiesConfig(),
        validation=request.validation or ValidationConfig(),
        context_files=request.context_files,
        metadata=request.metadata
    )

    # Start workflow in background
    handle = DBOS.start_workflow(jarvis_workflow, job.model_dump())
    workflow_id = handle.workflow_id

    # Track the job
    _store_handle(job_id, workflow_id)

    # Set up result collection in background
    async def collect_result():
        try:
            result = handle.get_result()
            _update_result(job_id, result)
        except Exception as e:
            _update_result(job_id, {
                "job_id": job_id,
                "status": JobStatus.FAILED,
                "error": str(e)
            })

    background_tasks.add_task(collect_result)

    return SubmitJobResponse(
        job_id=job_id,
        workflow_id=workflow_id,
        status="submitted",
        message=f"Job submitted with durable workflow {workflow_id}"
    )


@app.get("/jobs/{job_id}", response_model=JobStatusResponse)
async def get_job_status(job_id: str):
    """Get the status of a job."""
    # Check if we have a result
    if job_id in _job_results:
        result = _job_results[job_id]
        return JobStatusResponse(
            job_id=job_id,
            status=result.status,
            completed_at=result.completed_at,
            duration_seconds=result.duration_seconds,
            exit_code=result.exit_code,
            log_file=result.outputs.get("log_file"),
            error=result.error
        )

    # Check if we have a handle
    if job_id in _job_handles:
        handle = _job_handles[job_id]
        return JobStatusResponse(
            job_id=job_id,
            status=handle.status,
            started_at=handle.started_at,
            log_file=handle.log_file
        )

    raise HTTPException(status_code=404, detail=f"Job {job_id} not found")


@app.get("/jobs", response_model=List[JobStatusResponse])
async def list_jobs(
    status: Optional[JobStatus] = None,
    limit: int = 50
):
    """List all jobs, optionally filtered by status."""
    jobs = []

    # Combine handles and results
    all_job_ids = set(_job_handles.keys()) | set(_job_results.keys())

    for job_id in list(all_job_ids)[:limit]:
        if job_id in _job_results:
            result = _job_results[job_id]
            if status and result.status != status:
                continue
            jobs.append(JobStatusResponse(
                job_id=job_id,
                status=result.status,
                completed_at=result.completed_at,
                duration_seconds=result.duration_seconds,
                exit_code=result.exit_code,
                error=result.error
            ))
        elif job_id in _job_handles:
            handle = _job_handles[job_id]
            if status and handle.status != status:
                continue
            jobs.append(JobStatusResponse(
                job_id=job_id,
                status=handle.status,
                started_at=handle.started_at
            ))

    return jobs


@app.post("/batch", response_model=BatchSubmitResponse)
async def submit_batch(request: BatchSubmitRequest, background_tasks: BackgroundTasks):
    """Submit multiple jobs as a batch."""
    batch_id = f"batch-{uuid.uuid4().hex[:8]}"
    jobs = []

    for i, job_req in enumerate(request.jobs):
        job_id = f"{batch_id}-{i}"
        working_dir = job_req.working_dir or os.path.expanduser("~/jarvis-workspace")

        job = JarvisJob(
            id=job_id,
            command=job_req.command,
            working_dir=working_dir,
            priority=job_req.priority,
            budget=BudgetConfig(max_minutes=job_req.max_minutes),
            capabilities=job_req.capabilities or CapabilitiesConfig(),
            validation=job_req.validation or ValidationConfig(),
            context_files=job_req.context_files,
            metadata=job_req.metadata
        )
        jobs.append(job.model_dump())

    # Start batch workflow
    handle = DBOS.start_workflow(batch_workflow, jobs)

    return BatchSubmitResponse(
        batch_id=batch_id,
        job_count=len(jobs),
        workflow_id=handle.workflow_id,
        status="submitted"
    )


@app.delete("/jobs/{job_id}")
async def cancel_job(job_id: str):
    """Cancel a running job (best effort)."""
    if job_id not in _job_handles:
        raise HTTPException(status_code=404, detail=f"Job {job_id} not found")

    # Note: DBOS doesn't have built-in cancellation,
    # but we can mark it as cancelled and the workflow can check
    _job_handles[job_id].status = JobStatus.FAILED

    return {"job_id": job_id, "status": "cancellation_requested"}


# ============================================================================
# Main entrypoint
# ============================================================================

if __name__ == "__main__":
    import uvicorn
    uvicorn.run(app, host="0.0.0.0", port=8000)
