# Jarvis Architecture Spec

Goal: evolve the swarm into a Jarvis-like system with a persistent chief orchestrator, event-driven spawning, selective capability routing, and continuous evaluation loops while keeping token and latency costs bounded.

## Principles
- One persistent orchestrator owns the product vision and loop control.
- Short-lived specialist agents spawn only when needed.
- Event-driven execution over fixed DAGs.
- Capability routing: only give heavy tools (browser, git, MCP) to agents that need them.
- Budgeted autonomy: explicit token/time limits and stop conditions.
- Traceable output: every phase emits structured artifacts and a status file.
- Reproducibility: inputs, context, tools, and outputs captured per run.

## System Components

### 1) Orchestrator Loop (Persistent)
- Role: single controller that watches state, decides next actions, and spawns tasks.
- Inputs: task results, quality checklist, repo changes, user goals.
- Outputs: spawn requests and stop/continue decisions.
- Runtime: long-running task that keeps writing `/.swarm-iterate.json` and re-spawns itself.
- Entrypoints:
  - `bin/jarvis` (user-facing)
  - `bin/jarvis-orchestrator` (prompt generator for the orchestrator agent)

### 2) Event Bus + Spawn Queue
- Use existing Redis queue (`swarm:${session}:spawn`).
- Extend spawn payload with `reason`, `priority`, and `budget` fields for routing.
- New rule: spawn on event triggers (new artifact, failing checks, manual request).

### 3) Capability Router
- A task-level feature resolver that maps needs to capabilities.
- Example routing:
  - Research tasks → browser MCP only.
  - Build tasks → filesystem + tests.
  - Git tasks → git sync only (optional).
- Router decides if an agent should run with MCP config, strict MCP, or none.
- Default is deny: no browser/git/MCP unless explicitly allowed.

### 4) Memory & Context Layer
- Short-term: per-task `output.json` for structured results.
- Long-term: `.swarm-memory.json` for decisions, conventions, constraints.
- The orchestrator updates memory and ensures it is fed to future tasks.

### 5) Continuous Evaluation
- An evaluator agent scores: feature completeness, UX flow, UI polish, accessibility basics, responsiveness, and copy quality.
- Provides a quality checklist and a delta list of changes.

### 6) Token/Latency Budgeting
- Each spawn includes a `budget` object:
  - `max_tokens`, `max_minutes`, `max_tasks`.
- Orchestrator reduces spawning when ROI drops.

### 7) Jarvis Console (Optional)
- A concise status view (markdown) with: current phase, active agents, last 3 outputs, blockers.

### 8) Swarm Harness (Required)
- Centralizes execution, safety, and reproducibility capture.
- Writes run artifacts to `runs/<session>/<task>/`.
- Enforces capability and tool allowlists before execution.
- Supports replay using stored input/env data.

## Data Contracts

### /Users/jakewinkler/tmp/<project>/.swarm-iterate.json
```
{
  "stop": false,
  "iteration": 3,
  "reason": "UI polish below target",
  "quality": {
    "feature_complete": false,
    "ux_flow": "needs onboarding",
    "ui_polish": "rough",
    "accessibility": "needs contrast",
    "responsiveness": "ok",
    "copy": "needs clarity"
  },
  "remaining_issues": ["..."],
  "spawn": {
    "name": "iterate-mvp",
    "prompt": "...",
    "dir": "/Users/jakewinkler/tmp/...",
    "budget": {"max_tokens": 18000, "max_minutes": 20, "max_tasks": 2},
    "capabilities": {"browser": false, "git": false, "mcp": false}
  }
}
```

### /Users/jakewinkler/tmp/<project>/.swarm-memory.json
```
{
  "product": {"name": "", "north_star": ""},
  "decisions": [{"date": "", "decision": "", "rationale": ""}],
  "ui_conventions": {"fonts": "", "colors": []},
  "constraints": ["..."],
  "known_issues": ["..."]
}
```

### runs/<session>/<task>/input.json
```
{
  "task": "task-name",
  "prompt": "...",
  "injected_context": "...",
  "capabilities": {"browser": false, "git": false, "mcp": false},
  "tools_allowlist": ["browser-use"],
  "budget": {"max_tokens": 18000, "max_minutes": 20, "max_tasks": 2}
}
```

### runs/<session>/<task>/env.json
```
{
  "cwd": "/path",
  "git_head": "abc123",
  "git_status": "",
  "tool_versions": {"claude": "...", "uv": "...", "python": "..."},
  "env_allowlist": {"OPENAI_API_KEY": "..."}
}
```

### runs/<session>/<task>/result.json
```
{
  "status": "complete",
  "exit_code": 0,
  "duration_sec": 12,
  "outputs": {"stdout": "stdout.log", "stderr": "stderr.log"},
  "errors": []
}
```

### runs/<session>/<task>/tool_calls.jsonl
```
{"name":"claude","args":"...","start":"...","end":"...","status":"ok"}
```

### runs/<session>/summary.json
```
{
  "session": "swarm-123",
  "iteration": 3,
  "tasks": [{"task": "task-name", "status": "complete", "duration_sec": 12}],
  "quality": {"completeness": 0.8},
  "remaining_issues": []
}
```

## Required Repo Changes

1) `agent-scripts/agent-wrapper.sh`
- Call the swarm harness and pass resolved capabilities, budgets, and allowlists.

2) `bin/swarm-supervisor`
- Keep existing idle-cycle check.
- Add optional “event” watcher: if new `.swarm-iterate.json` or `.swarm-memory.json` changes, refresh status.

3) `bin/swarm-spawn-runner`
- Allow spawn payloads with `reason`, `priority`, `budget`, `capabilities` fields.

4) `lib/swarm-state.sh`
- Add helper functions to store/retrieve `memory` and `quality` payloads.

5) `templates/swarm-tasks-schema.json`
- Add `tools.allowlist`, `capabilities.fs_allowlist`, and `reproducibility.capture_env` to schema.

6) `README.md`
- Document Jarvis mode and describe recommended workflows and flags.

## Acceptance Criteria
- Orchestrator loop can respawn itself via `.swarm-iterate.json` with `stop=false`.
- Capability routing prevents browser MCP from loading on non-research tasks.
- Memory file is created and updated by orchestrator.
- Quality checklist is generated every iteration with a clear remaining-issues list.
- Tasks can run with budgets without breaking existing non-budgeted runs.

## Execution Plan (Parallel)
- Task A: Router + capability enforcement (agent-wrapper + schema).
- Task B: Orchestrator enhancements (spawn payload + iterate contract).
- Task C: Memory storage helpers and docs.
- Task D: README Jarvis section.
