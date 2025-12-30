# Meta-Automation Swarm Layer

This adds swarm coordination to the existing `claude-parallel` runner.

## Quick Start

1. Ensure Redis is running and `redis-cli` is installed.
2. Create a tasks file (see `examples/swarm-tasks.json`).
3. Run:

```bash
~/bin/claude-parallel --swarm /path/to/tasks.json
```

## Swarm Commands

```bash
claude-parallel --swarm-status <session>
claude-parallel --swarm-patterns <session>
claude-parallel --swarm-messages <session>
claude-parallel --swarm-reassign <session> <task>
```

## Context Layer (Token-Efficient)

The context layer distills project examples into short patterns and injects only
the minimal context each task needs.

```bash
~/meta-automation/bin/distill-context --all
~/meta-automation/bin/distill-context --rules ~/meta-automation/context/source/CLAUDE-full.md
```

## Files

- `bin/swarm-coordinator`: orchestrates a swarm session
- `bin/swarm-supervisor`: monitors heartbeats and failures
- `lib/swarm-state.sh`: Redis state helpers
- `lib/swarm-protocol.sh`: protocol helpers for agents
- `lib/swarm-patterns.sh`: pattern formatting/extraction
- `agent-scripts/agent-wrapper.sh`: wraps Claude execution with swarm hooks
- `lib/context-loader.sh`: minimal context loader
- `lib/context-injector.sh`: prompt builder with minimal context
- `lib/context-distiller.sh`: distillation helpers
- `bin/distill-context`: distill examples and rules
