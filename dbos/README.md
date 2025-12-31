# Jarvis DBOS Worker

Durable execution worker for Jarvis using [DBOS Transact](https://docs.dbos.dev/).

## What is Durable Execution?

Unlike traditional job queues, DBOS provides **durable execution**:

- **Crash Recovery**: If the worker dies mid-task, it resumes exactly where it left off
- **Checkpointing**: Each workflow step is persisted to Postgres
- **No Lost Work**: Completed steps are never re-executed
- **Observability**: Full execution history in the database

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                     jarvis-worker                            │
│  ┌─────────────┐    ┌─────────────┐    ┌─────────────┐     │
│  │  FastAPI    │───▶│    DBOS     │───▶│   Jarvis    │     │
│  │  /jobs      │    │  Workflows  │    │   Agents    │     │
│  └─────────────┘    └─────────────┘    └─────────────┘     │
│         │                  │                                 │
│         ▼                  ▼                                 │
│    ┌─────────┐       ┌─────────┐                            │
│    │ Request │       │Postgres │  ← Workflow state          │
│    │Response │       │Checkpts │    survives crashes        │
│    └─────────┘       └─────────┘                            │
└─────────────────────────────────────────────────────────────┘
```

## Workflow Steps

Each Jarvis job executes these durable steps:

1. **Validate Environment** - Check auth, paths, preflight
2. **Analyze Complexity** - Determine task complexity
3. **Generate Prompt** - Create enhanced prompt file
4. **Execute Jarvis** - Run the main agent work
5. **Quality Gates** - Validate outputs
6. **Store Result** - Persist final result

If the worker crashes at step 4, when restarted it skips steps 1-3 and resumes at step 4.

## Quick Start

### 1. Set Up Postgres

```bash
# Using Docker (easiest)
docker run -d \
  --name jarvis-postgres \
  -e POSTGRES_DB=jarvis_dbos \
  -e POSTGRES_USER=postgres \
  -e POSTGRES_PASSWORD=postgres \
  -p 5432:5432 \
  postgres:16-alpine

# Set connection string
export DBOS_DATABASE_URL=postgresql://postgres:postgres@localhost:5432/jarvis_dbos
```

### 2. Start the Worker

```bash
# First time - sets up venv and installs deps
./bin/jarvis-worker

# Or with a custom port
./bin/jarvis-worker --port 8080
```

### 3. Submit a Job

```bash
curl -X POST http://localhost:8000/jobs \
  -H "Content-Type: application/json" \
  -d '{
    "command": "Create a hello world Python script",
    "working_dir": "/tmp/test-job",
    "max_minutes": 10
  }'
```

### 4. Check Status

```bash
curl http://localhost:8000/jobs/jarvis-abc123
```

## API Reference

### POST /jobs

Submit a new job.

```json
{
  "command": "string (required)",
  "working_dir": "string (optional, default: ~/jarvis-workspace)",
  "priority": "low|normal|high|critical",
  "max_minutes": 30,
  "capabilities": {
    "browser": false,
    "mcp": false,
    "git": true,
    "write": true
  },
  "validation": {
    "files_must_exist": ["output.txt"],
    "command": "python -m py_compile output.py",
    "test": "pytest tests/"
  },
  "context_files": ["README.md"],
  "metadata": {}
}
```

### GET /jobs

List all jobs.

```bash
curl http://localhost:8000/jobs?status=completed&limit=10
```

### GET /jobs/{job_id}

Get job status.

### POST /batch

Submit multiple jobs.

```json
{
  "jobs": [
    {"command": "Task 1", "working_dir": "/path/1"},
    {"command": "Task 2", "working_dir": "/path/2"}
  ]
}
```

### DELETE /jobs/{job_id}

Cancel a running job (best effort).

## Configuration

| Environment Variable | Description | Default |
|---------------------|-------------|---------|
| `DBOS_DATABASE_URL` | Postgres connection | `postgresql://localhost:5432/jarvis_dbos` |
| `JARVIS_API_PORT` | API server port | `8000` |
| `JARVIS_API_HOST` | API server host | `0.0.0.0` |
| `META_AUTOMATION_HOME` | Meta-automation path | `~/meta-automation` |
| `JARVIS_WORKSPACE` | Default workspace | `~/jarvis-workspace` |

## vs. Previous Architecture

| Aspect | Before (tmux/Redis) | After (DBOS) |
|--------|---------------------|--------------|
| Crash Recovery | ❌ Lost work | ✅ Resume from checkpoint |
| State Storage | Redis (volatile) | Postgres (durable) |
| Process Model | tmux sessions | Background workflows |
| Observability | Log files | Database queries |
| Scaling | Manual | Horizontal workers |

## Files

```
dbos/
├── main.py          # Entry point
├── api.py           # FastAPI endpoints
├── workflows.py     # DBOS workflow definitions
├── models.py        # Pydantic models
├── config.py        # Configuration
├── requirements.txt # Dependencies
└── README.md        # This file

bin/
└── jarvis-worker    # Shell wrapper script
```

## Development

```bash
# Install dependencies manually
cd dbos
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt

# Run with auto-reload
uvicorn api:app --reload --port 8000
```

## Troubleshooting

### "Connection refused" to Postgres

Make sure Postgres is running:
```bash
docker ps | grep jarvis-postgres
```

### "DBOS not initialized"

The worker auto-initializes on startup. Check the database connection string.

### Job stuck in "pending"

Check the worker logs and ensure the jarvis binary is accessible:
```bash
ls -la ~/meta-automation/bin/jarvis
```
