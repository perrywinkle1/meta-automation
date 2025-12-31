# Meta-Automation Swarm System

```
    🐝 🤖 🐜 🦾 🦗 🤖 🐛 🦿 🪲 🤖 🦟 🦾 🐞 🤖 🪳 🦿 🦋 🤖 🐝
```

> **A distributed agent swarm coordinator for parallel Claude Code sessions**

## 🤖 Overview

Meta-Automation transforms independent Claude agents into a **coordinated swarm** with shared state, pattern discovery, and intelligent task distribution.

```
┌─────────────────────────────────────────────────────────────┐
│                    🐝 SWARM COORDINATOR 🐝                   │
├─────────────────────────────────────────────────────────────┤
│  🦾 Agent 1    🦾 Agent 2    🦾 Agent 3    🦾 Agent N       │
│     ↓              ↓              ↓              ↓          │
│  ┌──────────────────────────────────────────────────────┐   │
│  │              🪲 REDIS SHARED STATE 🪲                │   │
│  │  tasks | claims | heartbeats | patterns | messages   │   │
│  └──────────────────────────────────────────────────────┘   │
│                           ↓                                  │
│                  🐜 SWARM SUPERVISOR 🐜                      │
│            (monitors • retries • reassigns)                  │
└─────────────────────────────────────────────────────────────┘
```

## 🦗 Features

| Feature | Description |
|---------|-------------|
| 🔒 **Distributed Locking** | Atomic task claiming with Redis HSETNX |
| 💓 **Heartbeat Monitoring** | Detect stale/hung agents automatically |
| 🔄 **Auto-Retry** | Failed tasks retry up to 3x with backoff |
| 🧠 **Pattern Sharing** | Agents broadcast discoveries to the swarm |
| 📦 **Context Distillation** | Token-efficient prompt injection |
| 📊 **Full Observability** | Stream-based event logging |

## 🐛 Quick Start

### Prerequisites

```bash
# 🪲 Install Redis
brew install redis
brew services start redis

# 🦾 Verify
redis-cli ping  # Should return PONG
```

### 🐜 Run a Swarm

```bash
# 1. Create your tasks file (see examples/swarm-tasks.json)

# 2. Launch the swarm!
~/meta-automation/bin/swarm-coordinator /path/to/tasks.json

# 🐝 Watch agents claim tasks, share patterns, and complete work
```

### 🧭 Run Jarvis Orchestrator

```bash
~/meta-automation/bin/jarvis-orchestrator <session-id> /path/to/project
```

This loop reads and updates `.swarm-iterate.json` and `.swarm-memory.json`, writes summaries to
`runs/<session>/summary.json`, and enqueues spawn payloads into Redis.

## 🦾 Architecture

### 🪲 Core Components

```
bin/
  🤖 swarm-coordinator     # Orchestrates the entire swarm session
  🐜 swarm-supervisor      # Background daemon monitoring health
  🧰 swarm-harness         # Captures run artifacts + enforces capabilities
  🧭 jarvis-orchestrator   # Persistent loop for iterate/memory/spawn
  🧠 distill-context       # Compresses examples into minimal patterns

agent-scripts/
  🦾 agent-wrapper.sh      # Wraps each Claude execution with swarm hooks
  🔒 claim-task.sh         # Distributed task locking
  📡 broadcast-pattern.sh  # Share discoveries with other agents
  💓 report-status.sh      # Heartbeat and status reporting

lib/
  🗄️ swarm-state.sh        # Redis state management
  📨 swarm-protocol.sh     # Inter-agent communication protocol
  🧬 swarm-patterns.sh     # Pattern extraction and formatting
  📦 context-loader.sh     # Manifest-based context loading
  🗜️ context-distiller.sh  # Token optimization utilities
```

## 🧭 Jarvis Mode

Jarvis mode adds a persistent orchestrator loop, capability routing, memory, and quality checks while keeping legacy tasks compatible.

- Run a Jarvis session from any repo:
  - `~/meta-automation/bin/jarvis "your task here"`

- The orchestrator writes `.swarm-iterate.json` with `stop=false` to spawn the next iteration.
- Spawn payloads accept `reason`, `priority`, `budget`, and `capabilities` at the top level or per-task.
- Capability routing disables MCP/browser/git unless explicitly allowed by the payload or task features.
- The harness captures reproducible run artifacts in `runs/<session>/<task>/`.
- Long-term memory lives in `.swarm-memory.json` and is injected into future prompts.
- Quality payloads are read from `.swarm-iterate.json` and stored for status reporting.

Recommended workflow:
1. Run the orchestrator task with `features.orchestrator=true`.
2. Have it update `.swarm-memory.json` and `.swarm-iterate.json` each iteration.
3. Allow only required tools via `capabilities` and task-level `features`.

### 🐝 Redis Data Structures

| Key Pattern | Type | Purpose |
|-------------|------|---------|
| `swarm:{SESSION}:tasks` | Hash | Task metadata (status, agent, attempts) |
| `swarm:{SESSION}:claims` | Hash | Who owns which task (distributed lock) |
| `swarm:{SESSION}:heartbeats` | Hash | Agent liveness timestamps |
| `swarm:{SESSION}:patterns` | List | Discovered patterns from all agents |
| `swarm:{SESSION}:messages` | Stream | Full event log for debugging |

## 🦟 Commands

### 🐜 Swarm Management

```bash
# 🚀 Start a swarm session
~/meta-automation/bin/swarm-coordinator tasks.json

# 📊 Check swarm status
claude-parallel --swarm-status <session-id>

# 🧠 View discovered patterns
claude-parallel --swarm-patterns <session-id>

# 📨 View message stream
claude-parallel --swarm-messages <session-id>

# 🔄 Manually reassign a stuck task
claude-parallel --swarm-reassign <session-id> <task-name>
```

### 🧠 Context Distillation

```bash
# 🗜️ Distill all examples into minimal patterns
~/meta-automation/bin/distill-context --all

# 📜 Distill project rules
~/meta-automation/bin/distill-context --rules ./CLAUDE.md
```

## 🪲 Task File Schema

```json
{
  "config": {
    "swarm": {
      "enabled": true,
      "redis_url": "redis://localhost:6379",
      "heartbeat_interval": 30,
      "stale_timeout": 120,
      "pattern_sharing": true,
      "output_dir": "",
      "features": {
        "deps_scheduler": true,
        "data_store": true,
        "dynamic_spawn": false,
        "browser_mcp": false
      }
    }
  },
  "capabilities": { "browser": false, "git": false, "mcp": false },
  "tools": { "allowlist": ["browser-use"] },
  "reproducibility": { "capture_env": ["OPENAI_API_KEY"] },
  "budget": { "max_tokens": 18000, "max_minutes": 20, "max_tasks": 2 },
  "tasks": [
    {
      "name": "🦾 agent-one",
      "prompt": "Your task instructions here...",
      "dir": "/path/to/work",
      "context_files": ["CLAUDE.md"],
      "budget": { "max_tokens": 18000, "max_minutes": 20, "max_tasks": 1 },
      "capabilities": { "browser": false, "git": false, "mcp": false },
      "tools": { "allowlist": ["browser-use"] },
      "reproducibility": { "capture_env": ["OPENAI_API_KEY"] },
      "features": { "browser_mcp": true },
      "swarm": {
        "broadcast_patterns": ["style", "naming"],
        "listen_patterns": ["style"]
      }
    }
  ]
}
```

## 🐞 Feature Flags

Enable advanced features globally or per-task:

| Flag | Description |
|------|-------------|
| 🔀 `deps_scheduler` | Enable phase dependencies with `depends_on` |
| 💾 `data_store` | Allow agents to write structured data for downstream tasks |
| 🎭 `dynamic_spawn` | Generate new tasks from previous phase output |
| 🌐 `browser_mcp` | Enable browser-use MCP for web research |
| 🧭 `git_sync` | Auto add/commit/pull/push after task completion |

### 🧭 Capability Routing

Use `capabilities` to explicitly allow or deny heavy tools on a per-spawn or per-task basis:

```json
{
  "capabilities": { "browser": true, "mcp": true, "git": false },
  "tasks": [
    {
      "name": "research",
      "features": { "browser_mcp": true }
    }
  ]
}
```

Defaults are deny-by-default for `browser`, `mcp`, and `git` unless explicitly allowed.

Optional `capabilities.fs_allowlist` restricts task directories to approved paths.

### 🧰 Reproducible Runs

Each task run writes artifacts to `runs/<session>/<task>/`:
- `input.json`: prompt + injected context + capabilities + budget + tool allowlist
- `env.json`: cwd, git state, tool versions, and captured environment variables
- `result.json`: exit status + duration + output paths
- `stdout.log`, `stderr.log`, `tool_calls.jsonl`

### 🌐 Browser MCP Configuration

By default, swarm tasks with `browser_mcp: true` launch the MCP server using:

```
uvx browser-use[cli] --mcp
```

You can override this per-task or globally:

```json
{
  "features": {
    "browser_mcp": true,
    "browser_mcp_command": "bash",
    "browser_mcp_args": [
      "-lc",
      "cd /Users/jakewinkler/clonetidewave/browser-use && uvx browser-use[cli] --mcp"
    ]
  }
}
```

Optional fields:
- `browser_mcp_config`: path to a prebuilt MCP config JSON to pass to Claude.
- `browser_mcp_env`: JSON object of env vars for the MCP server (avoid secrets in tasks files).
- `browser_mcp_strict`: when true, pass `--strict-mcp-config` to Claude.

### 🧭 Git Sync Options

Enable for continuity across swarm runs. Defaults are conservative and quiet.

```json
{
  "features": {
    "git_sync": true,
    "git_commit_message": "swarm: ideation pass",
    "git_pull_rebase": true,
    "git_remote": "origin",
    "git_branch": ""
  }
}
```

Optional fields:
- `git_add`: stage changes before commit (default true).
- `git_commit`: commit staged changes (default true).
- `git_pull`: pull updates before pushing (default true).
- `git_push`: push after commit (default true).
- `git_pull_rebase`: use `git pull --rebase` (default true).
- `git_remote`: remote name (default `origin`).
- `git_branch`: branch to pull/push (default current).

### 🦋 Per-Task Output Files

Agents can write special files to communicate with the orchestrator:

| File | Purpose |
|------|---------|
| `.swarm-data.json` | Structured JSON for downstream tasks |
| `.swarm-spawn.json` | New tasks to spawn dynamically |
| `.swarm-iterate.json` | Control loop continuation |

## 🐝 How Pattern Sharing Works

```
   🦾 Agent 1                    🦾 Agent 2                    🦾 Agent 3
       │                             │                             │
       │ discovers pattern           │                             │
       │ "use snake_case"            │                             │
       │                             │                             │
       ▼                             │                             │
  ┌─────────┐                        │                             │
  │BROADCAST│ ──────────────────────►│◄────────────────────────────│
  └─────────┘                        │                             │
       │                             ▼                             ▼
       │                    ┌─────────────────┐           ┌─────────────────┐
       │                    │ Pattern injected│           │ Pattern injected│
       │                    │ into prompt     │           │ into prompt     │
       │                    └─────────────────┘           └─────────────────┘
       │                             │                             │
       ▼                             ▼                             ▼
   Continues                  Uses snake_case             Uses snake_case
   working                    consistently!               consistently!
```

## 🦗 Execution Flow

```
1. 🚀 swarm-coordinator starts
   │
2. 🗄️ Initialize Redis state from tasks.json
   │
3. 🐜 Spawn swarm-supervisor (background)
   │
4. 🦾 Launch claude-parallel with SWARM_ENABLED=true
   │
   ├──► 🤖 Agent 1: agent-wrapper.sh
   │         ├─ 🔒 claim_task()
   │         ├─ 📦 inject_patterns()
   │         ├─ 💓 start_heartbeat()
   │         ├─ 🧠 run claude
   │         ├─ 📡 broadcast_patterns()
   │         └─ ✅ complete_task()
   │
   ├──► 🤖 Agent 2: (same flow)
   │
   └──► 🤖 Agent N: (same flow)
   │
5. 🐜 Supervisor monitors:
   │    ├─ 💀 Detect stale agents
   │    ├─ 🔄 Retry failed tasks
   │    └─ 📊 Track completion
   │
6. ✅ All tasks complete
   │
7. 📋 Generate swarm report
```

## 🪳 Environment Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `SWARM_SESSION` | Unique session identifier | Auto-generated |
| `SWARM_ENABLED` | Enable swarm mode | `false` |
| `SWARM_HEARTBEAT_INTERVAL` | Seconds between heartbeats | `30` |
| `SWARM_PATTERN_SHARING` | Enable pattern broadcasts | `true` |
| `SWARM_REDIS_URL` | Redis connection string | `redis://localhost:6379` |

## 🦟 Files Reference

| File | Purpose |
|------|---------|
| `bin/swarm-coordinator` | 🤖 Orchestrates a swarm session |
| `bin/swarm-supervisor` | 🐜 Monitors heartbeats and failures |
| `bin/swarm-harness` | 🧰 Captures run artifacts and enforces capabilities |
| `bin/jarvis-orchestrator` | 🧭 Iterates memory/quality and spawns tasks |
| `lib/swarm-state.sh` | 🗄️ Redis state helpers |
| `lib/swarm-protocol.sh` | 📨 Protocol helpers for agents |
| `lib/swarm-patterns.sh` | 🧬 Pattern formatting/extraction |
| `agent-scripts/agent-wrapper.sh` | 🦾 Wraps Claude execution with swarm hooks |
| `lib/context-loader.sh` | 📦 Minimal context loader |
| `lib/context-injector.sh` | 💉 Prompt builder with minimal context |
| `lib/context-distiller.sh` | 🗜️ Distillation helpers |
| `bin/distill-context` | 🧠 Distill examples and rules |

## 🐛 Roadmap

- [ ] 🔀 **Phase Dependencies** - Sequential phase execution with `depends_on`
- [ ] 📊 **Data Storage** - Structured output for next phase consumption
- [ ] 🎭 **Dynamic Spawning** - Generate tasks from previous phase output
- [ ] 🌐 **Browser Integration** - Enable browser-use MCP for research agents
- [ ] 🧠 **Supervisor Agent** - Meta-agent that monitors and optimizes the swarm

---

```
    🐝 🤖 🐜 🦾 🦗 🤖 🐛 🦿 🪲 🤖 🦟 🦾 🐞 🤖 🪳 🦿 🦋 🤖 🐝
```

<p align="center">
  <b>🤖 Built with Claude Code 🐝</b><br>
  <i>Where robots meet the hive mind</i>
</p>
