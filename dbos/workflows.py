"""
DBOS Durable Workflows for Jarvis.

This module defines durable workflows that survive crashes and resume
from checkpoints. Each step is persisted to Postgres, so if the worker
dies mid-execution, it picks up exactly where it left off.
"""
import os
import json
import subprocess
import tempfile
from datetime import datetime
from typing import Optional, Dict, Any, List
from dbos import DBOS

from models import (
    JarvisJob, JobResult, JobCheckpoint, JobStatus,
    ValidationConfig, BudgetConfig
)


# ============================================================================
# DBOS Steps - These are checkpointed and never re-run after completion
# ============================================================================

@DBOS.step()
def step_validate_environment(job: JarvisJob) -> Dict[str, Any]:
    """Validate the execution environment before starting."""
    meta_home = os.environ.get("META_AUTOMATION_HOME",
                                os.path.expanduser("~/meta-automation"))
    jarvis_bin = os.path.join(meta_home, "bin", "jarvis")

    # Check jarvis exists
    if not os.path.isfile(jarvis_bin):
        raise RuntimeError(f"Jarvis binary not found at {jarvis_bin}")

    # Check working directory
    if not os.path.isdir(job.working_dir):
        os.makedirs(job.working_dir, exist_ok=True)

    # Run preflight auth check
    preflight_bin = os.path.join(meta_home, "bin", "claude-preflight")
    if os.path.isfile(preflight_bin):
        result = subprocess.run(
            [preflight_bin, "--timeout", "15"],
            capture_output=True, text=True
        )
        if result.returncode != 0:
            raise RuntimeError(f"Auth check failed: {result.stdout} {result.stderr}")

    return {
        "meta_home": meta_home,
        "jarvis_bin": jarvis_bin,
        "working_dir": job.working_dir,
        "validated_at": datetime.utcnow().isoformat()
    }


@DBOS.step()
def step_analyze_complexity(job: JarvisJob) -> Dict[str, Any]:
    """Analyze task complexity for planning."""
    prompt = job.command
    word_count = len(prompt.split())

    # Simple heuristics (mirrors lib/planner.sh logic)
    complexity = "simple"
    if word_count > 500:
        complexity = "complex"
    elif word_count > 200:
        complexity = "medium"

    estimated_minutes = {"simple": 5, "medium": 15, "complex": 30}.get(complexity, 10)

    return {
        "complexity": complexity,
        "word_count": word_count,
        "estimated_minutes": estimated_minutes,
        "should_decompose": complexity == "complex"
    }


@DBOS.step()
def step_retrieve_context(job: JarvisJob) -> Dict[str, Any]:
    """Pre-task retrieval step - gets relevant memories."""
    meta_home = os.environ.get("META_AUTOMATION_HOME", os.path.expanduser("~/meta-automation"))
    retriever_script = os.path.join(meta_home, "lib", "memory-retriever.sh")

    # Check if self-improvement features are enabled
    if os.environ.get("SWARM_FEATURE_SELF_IMPROVEMENT", "1") != "1":
        return {"retrieved_context": "", "skipped": True, "reason": "self-improvement disabled"}

    if os.environ.get("SWARM_FEATURE_MEMORY_RETRIEVAL", "1") != "1":
        return {"retrieved_context": "", "skipped": True, "reason": "memory retrieval disabled"}

    if not os.path.isfile(retriever_script):
        return {"retrieved_context": "", "skipped": True, "reason": "memory-retriever.sh not found"}

    try:
        task_type = job.metadata.get("task_type", "general") if job.metadata else "general"
        result = subprocess.run(
            ["bash", "-c", f"source {retriever_script} && retrieve_context '{job.command}' '{task_type}'"],
            capture_output=True,
            text=True,
            cwd=meta_home,
            timeout=30
        )
        return {
            "retrieved_context": result.stdout.strip() if result.returncode == 0 else "",
            "retrieval_error": result.stderr if result.returncode != 0 else None
        }
    except subprocess.TimeoutExpired:
        return {"retrieved_context": "", "skipped": True, "reason": "retrieval timeout"}
    except Exception as e:
        return {"retrieved_context": "", "skipped": True, "reason": str(e)}


@DBOS.step()
def step_generate_prompt(job: JarvisJob, env_info: Dict[str, Any]) -> str:
    """Generate the enhanced prompt file for the agent."""
    prompt_content = f"""# Jarvis Task

## Command
{job.command}

## Working Directory
{job.working_dir}

## Budget
- Max minutes: {job.budget.max_minutes}

## Capabilities
- Browser: {job.capabilities.browser}
- MCP: {job.capabilities.mcp}
- Git: {job.capabilities.git}
- Write: {job.capabilities.write}

## Context Files
{chr(10).join(f'- {f}' for f in job.context_files) if job.context_files else 'None'}

---
Execute this task thoroughly. Report progress and any issues encountered.
"""
    # Write to temp file
    prompt_file = os.path.join(job.working_dir, f".jarvis-prompt-{job.id}.md")
    with open(prompt_file, "w") as f:
        f.write(prompt_content)

    return prompt_file


@DBOS.step()
def step_execute_jarvis(
    job: JarvisJob,
    env_info: Dict[str, Any],
    prompt_file: str
) -> Dict[str, Any]:
    """Execute the jarvis command. This is the main work step."""
    jarvis_bin = env_info["jarvis_bin"]
    log_file = os.path.join(job.working_dir, f".jarvis-{job.id}.log")

    # Build jarvis command
    cmd = [
        jarvis_bin,
        job.command,
        "--dir", job.working_dir,
        "--non-interactive"
    ]

    # Set timeout based on budget
    timeout_seconds = job.budget.max_minutes * 60

    start_time = datetime.utcnow()

    try:
        with open(log_file, "w") as log:
            result = subprocess.run(
                cmd,
                cwd=job.working_dir,
                stdout=log,
                stderr=subprocess.STDOUT,
                timeout=timeout_seconds,
                env={
                    **os.environ,
                    "JARVIS_JOB_ID": job.id,
                    "SWARM_FEATURE_QUALITY_GATES": "1",
                    "SWARM_AUTONOMY_MODE": "permissive"
                }
            )
            exit_code = result.returncode
            status = "completed" if exit_code == 0 else "failed"
    except subprocess.TimeoutExpired:
        exit_code = 124
        status = "timeout"
    except Exception as e:
        exit_code = 1
        status = "failed"
        with open(log_file, "a") as log:
            log.write(f"\n\nException: {str(e)}\n")

    end_time = datetime.utcnow()
    duration = (end_time - start_time).total_seconds()

    return {
        "exit_code": exit_code,
        "status": status,
        "log_file": log_file,
        "duration_seconds": duration,
        "started_at": start_time.isoformat(),
        "ended_at": end_time.isoformat()
    }


@DBOS.step()
def step_run_quality_gates(
    job: JarvisJob,
    execution_result: Dict[str, Any]
) -> Dict[str, Any]:
    """Run quality gate validation on the outputs."""
    if execution_result["status"] != "completed":
        return {
            "skipped": True,
            "reason": f"Execution status was {execution_result['status']}"
        }

    validation = job.validation
    results = []
    all_passed = True

    # Check files_must_exist
    for file_path in validation.files_must_exist:
        full_path = os.path.join(job.working_dir, file_path)
        exists = os.path.isfile(full_path)
        results.append({
            "check": "file_exists",
            "file": file_path,
            "passed": exists
        })
        if not exists:
            all_passed = False

    # Run validation command
    if validation.command:
        try:
            result = subprocess.run(
                validation.command,
                shell=True,
                cwd=job.working_dir,
                capture_output=True,
                text=True,
                timeout=60
            )
            passed = result.returncode == 0
            results.append({
                "check": "command",
                "command": validation.command,
                "passed": passed,
                "output": result.stdout[:500] if result.stdout else None
            })
            if not passed:
                all_passed = False
        except Exception as e:
            results.append({
                "check": "command",
                "command": validation.command,
                "passed": False,
                "error": str(e)
            })
            all_passed = False

    # Run tests
    if validation.test:
        try:
            result = subprocess.run(
                validation.test,
                shell=True,
                cwd=job.working_dir,
                capture_output=True,
                text=True,
                timeout=300
            )
            passed = result.returncode == 0
            results.append({
                "check": "test",
                "command": validation.test,
                "passed": passed
            })
            if not passed:
                all_passed = False
        except Exception as e:
            results.append({
                "check": "test",
                "command": validation.test,
                "passed": False,
                "error": str(e)
            })
            all_passed = False

    return {
        "passed": all_passed,
        "checks": results,
        "validated_at": datetime.utcnow().isoformat()
    }


@DBOS.step()
def step_reflect_on_outcome(job: JarvisJob, execution_result: Dict[str, Any]) -> Dict[str, Any]:
    """Post-task reflection step - stores learnings."""
    meta_home = os.environ.get("META_AUTOMATION_HOME", os.path.expanduser("~/meta-automation"))
    reflector_script = os.path.join(meta_home, "lib", "reflector.sh")

    # Check if self-improvement features are enabled
    if os.environ.get("SWARM_FEATURE_SELF_IMPROVEMENT", "1") != "1":
        return {"reflection_output": "", "skipped": True, "reason": "self-improvement disabled"}

    if os.environ.get("SWARM_FEATURE_REFLECTION", "1") != "1":
        return {"reflection_output": "", "skipped": True, "reason": "reflection disabled"}

    if not os.path.isfile(reflector_script):
        return {"reflection_output": "", "skipped": True, "reason": "reflector.sh not found"}

    try:
        # Serialize job data, escaping single quotes for bash
        task_json_escaped = json.dumps(job.model_dump()).replace("'", "'\"'\"'")
        status = execution_result.get("status", "unknown")

        result = subprocess.run(
            ["bash", "-c", f"source {reflector_script} && reflect_on_task '{job.working_dir}' '{task_json_escaped}' '{status}'"],
            capture_output=True,
            text=True,
            cwd=meta_home,
            timeout=60
        )
        return {
            "reflection_output": result.stdout.strip(),
            "reflection_error": result.stderr if result.returncode != 0 else None
        }
    except subprocess.TimeoutExpired:
        return {"reflection_output": "", "skipped": True, "reason": "reflection timeout"}
    except Exception as e:
        return {"reflection_output": "", "skipped": True, "reason": str(e)}


@DBOS.step()
def step_store_result(
    job: JarvisJob,
    execution_result: Dict[str, Any],
    validation_result: Dict[str, Any]
) -> JobResult:
    """Store the final result."""
    # Determine final status
    if execution_result["status"] == "timeout":
        status = JobStatus.TIMEOUT
    elif execution_result["status"] == "failed":
        status = JobStatus.FAILED
    elif not validation_result.get("passed", True):
        status = JobStatus.FAILED
    else:
        status = JobStatus.COMPLETED

    result = JobResult(
        job_id=job.id,
        status=status,
        exit_code=execution_result["exit_code"],
        duration_seconds=execution_result["duration_seconds"],
        outputs={
            "log_file": execution_result["log_file"]
        },
        validation_result=validation_result,
        completed_at=datetime.utcnow()
    )

    # Write result to file
    result_file = os.path.join(job.working_dir, f".jarvis-result-{job.id}.json")
    with open(result_file, "w") as f:
        f.write(result.model_dump_json(indent=2))

    return result


# ============================================================================
# DBOS Workflows - Orchestrate steps with durable checkpoints
# ============================================================================

@DBOS.workflow()
def jarvis_workflow(job_dict: Dict[str, Any]) -> Dict[str, Any]:
    """
    Main Jarvis workflow with durable execution.

    Each step is checkpointed to Postgres. If the worker crashes,
    it resumes from the last completed step.

    Workflow steps:
    1. Validate environment (auth, paths)
    2. Analyze complexity (for planning)
    3. Retrieve context (self-improvement - pre-task)
    4. Generate prompt
    5. Execute jarvis
    6. Run quality gates
    7. Reflect on outcome (self-improvement - post-task)
    8. Store result
    """
    job = JarvisJob(**job_dict)

    # Step 1: Validate environment
    env_info = step_validate_environment(job)

    # Step 2: Analyze complexity
    complexity_info = step_analyze_complexity(job)

    # Step 3: Retrieve context from memory (self-improvement)
    context_info = step_retrieve_context(job)

    # Step 4: Generate prompt
    prompt_file = step_generate_prompt(job, env_info)

    # Step 5: Execute jarvis (the main work)
    execution_result = step_execute_jarvis(job, env_info, prompt_file)

    # Step 6: Run quality gates
    validation_result = step_run_quality_gates(job, execution_result)

    # Step 7: Reflect on outcome (self-improvement)
    reflection_info = step_reflect_on_outcome(job, execution_result)

    # Step 8: Store result
    result = step_store_result(job, execution_result, validation_result)

    return result.model_dump()


@DBOS.workflow()
def batch_workflow(jobs: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """
    Execute multiple jobs in sequence with durable checkpoints.

    Each job completion is checkpointed, so if the worker crashes,
    completed jobs won't be re-run.
    """
    results = []
    for job_dict in jobs:
        result = jarvis_workflow(job_dict)
        results.append(result)
    return results
