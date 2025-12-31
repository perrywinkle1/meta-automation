# Self-Improvement Layer Specification

## Research Foundation

This spec is based on current research (2024-2025):

- **Reflexion** (NeurIPS 2023): Verbal reinforcement learning where agents store textual reflections in episodic memory instead of updating weights
- **Gödel Agent** (Oct 2024): Self-referential framework for recursive self-improvement through code modification
- **LangMem/LangGraph** (2025): Three memory types - episodic, semantic, procedural - with consolidation patterns
- **Yohei Nakajima's 6 Mechanisms**: Start with reflection, add verification, then complexity
- **LATS**: Monte-Carlo tree search for exploring solution spaces

### Key Insight

> "Simply retrieving memories based on embedding distance is not the best solution. A better solution includes assigning an importance score to each memory and taking into account when a memory was last accessed." — ChromaDB Cookbook

---

## Architecture: Dual-Loop Reflection

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                         JARVIS SELF-IMPROVEMENT LOOP                         │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                              │
│    ┌──────────────┐         ┌──────────────┐         ┌──────────────┐       │
│    │   EPISODIC   │ ──────▶ │ CONSOLIDATOR │ ──────▶ │   SEMANTIC   │       │
│    │    MEMORY    │         │   (periodic) │         │    MEMORY    │       │
│    └──────────────┘         └──────────────┘         └──────────────┘       │
│          ▲                                                  │               │
│          │                                                  │               │
│          │  Store outcome                    Query patterns │               │
│          │                                                  ▼               │
│    ┌──────────────┐                              ┌──────────────┐           │
│    │   REFLECTOR  │◀────────────────────────────│   RETRIEVER  │           │
│    │ (post-task)  │                              └──────────────┘           │
│    └──────────────┘                                      │                  │
│          ▲                                               │                  │
│          │  Task completed                    Inject context                │
│          │                                               ▼                  │
│    ┌─────────────────────────────────────────────────────────────┐          │
│    │                      TASK EXECUTOR                          │          │
│    │              (jarvis-workflow in DBOS)                      │          │
│    └─────────────────────────────────────────────────────────────┘          │
│                                                                              │
└─────────────────────────────────────────────────────────────────────────────┘
```

---

## Memory Types (ChromaDB Collections)

### 1. Episodic Memory (`jarvis-episodes`)

Stores complete task execution records - the full context of what happened.

```json
{
  "id": "episode-{session}-{task}-{timestamp}",
  "document": "Task: Create React component\nApproach: Used functional components with hooks\nOutcome: SUCCESS\nDuration: 4m 32s\nKey decisions: Used useState for local state, avoided useEffect",
  "metadata": {
    "type": "episode",
    "task_type": "code_generation",
    "outcome": "success",  // success, partial, failure
    "exit_code": 0,
    "duration_seconds": 272,
    "session": "swarm-abc123",
    "task_name": "frontend-component",
    "importance": 0.7,     // LLM-assigned 0-1
    "last_accessed": 1735600000,
    "access_count": 3
  }
}
```

### 2. Semantic Memory (`jarvis-patterns`)

Stores extracted patterns and lessons - generalized knowledge from episodes.

```json
{
  "id": "pattern-{hash}",
  "document": "When creating React forms, prefer controlled components with useState over uncontrolled refs. This enables validation and easier testing.",
  "metadata": {
    "type": "pattern",
    "category": "react",
    "confidence": 0.85,    // Increases with confirmations
    "source_episodes": ["episode-123", "episode-456"],
    "created_at": 1735500000,
    "last_confirmed": 1735600000,
    "confirmation_count": 5
  }
}
```

### 3. Procedural Memory (`jarvis-procedures`)

Stores evolved system prompts and procedures - how to do things.

```json
{
  "id": "procedure-{task_type}",
  "document": "## Code Review Procedure\n\n1. Check for TypeScript errors first\n2. Look for security issues (injection, XSS)\n3. Verify test coverage\n4. Check for code duplication",
  "metadata": {
    "type": "procedure",
    "task_type": "code_review",
    "version": 3,
    "effectiveness_score": 0.89,
    "last_updated": 1735600000
  }
}
```

---

## Component Specifications

### 1. Reflector Engine (`lib/reflector.sh`)

Runs after each task completion. Generates verbal feedback without modifying weights.

```bash
#!/bin/bash
# Reflector Engine - Post-task reflection based on Reflexion architecture

reflect_on_task() {
    local task_dir="$1"
    local task_json="$2"
    local outcome="$3"  # success, partial, failure

    # Gather context
    local prompt=$(jq -r '.prompt' <<< "$task_json")
    local exit_code=$(jq -r '.exit_code // 0' <<< "$task_json")
    local duration=$(jq -r '.duration_seconds // 0' <<< "$task_json")
    local log_tail=$(tail -100 "$task_dir/agent.log" 2>/dev/null || echo "No logs")

    # Generate reflection using Claude
    local reflection_prompt="You are a reflection agent analyzing a completed task.

## Task Prompt
$prompt

## Outcome
- Status: $outcome
- Exit Code: $exit_code
- Duration: ${duration}s

## Execution Log (last 100 lines)
$log_tail

## Your Task
Generate a structured reflection with:
1. **What Worked**: Specific techniques that led to success
2. **What Failed**: Approaches that didn't work and why
3. **Key Decisions**: Important choices made during execution
4. **Pattern Extracted**: A generalizable lesson (1-2 sentences)
5. **Importance Score**: 0.0-1.0 (how valuable is this for future tasks?)

Output as JSON:
{
  \"what_worked\": [...],
  \"what_failed\": [...],
  \"key_decisions\": [...],
  \"pattern\": \"...\",
  \"importance\": 0.X
}"

    # Call Claude via MCP or direct API
    local reflection=$(call_claude "$reflection_prompt")

    # Store in episodic memory
    store_episode "$task_json" "$reflection" "$outcome"

    # Extract and store pattern if importance > 0.6
    local importance=$(echo "$reflection" | jq -r '.importance // 0')
    if (( $(echo "$importance > 0.6" | bc -l) )); then
        store_pattern "$reflection"
    fi
}

# Call Claude for reflection (using DBOS worker or direct)
call_claude() {
    local prompt="$1"

    # Try MCP Anthropic tool first
    if command -v mcp_anthropic_create_message &>/dev/null; then
        mcp_anthropic_create_message "$prompt" | jq -r '.content[0].text'
    else
        # Fall back to claude CLI
        echo "$prompt" | claude --print 2>/dev/null
    fi
}
```

### 2. Memory Retriever (`lib/memory-retriever.sh`)

Queries ChromaDB for relevant context before task execution.

```bash
#!/bin/bash
# Memory Retriever - Semantic + Recency + Importance scoring

retrieve_context() {
    local task_prompt="$1"
    local task_type="$2"
    local limit="${3:-5}"

    # Query episodic memory for similar tasks
    local episodes=$(mcp_chroma_query \
        --collection "jarvis-episodes" \
        --query_texts "$task_prompt" \
        --n_results 10 \
        --where '{"outcome": "success"}')

    # Query semantic patterns
    local patterns=$(mcp_chroma_query \
        --collection "jarvis-patterns" \
        --query_texts "$task_prompt" \
        --n_results 10 \
        --where "{\"category\": \"$task_type\"}")

    # Query procedures for this task type
    local procedures=$(mcp_chroma_query \
        --collection "jarvis-procedures" \
        --query_texts "$task_type" \
        --n_results 1)

    # Rank by combined score: relevance + recency + importance
    local ranked_episodes=$(rank_memories "$episodes")
    local ranked_patterns=$(rank_memories "$patterns")

    # Format for prompt injection
    format_context "$ranked_episodes" "$ranked_patterns" "$procedures" "$limit"
}

# Rank memories by: distance (from ChromaDB) + recency + importance
rank_memories() {
    local memories="$1"
    local now=$(date +%s)

    echo "$memories" | jq --arg now "$now" '
        .documents[0] as $docs |
        .metadatas[0] as $metas |
        .distances[0] as $dists |
        [range(0; ($docs | length))] |
        map({
            document: $docs[.],
            metadata: $metas[.],
            distance: $dists[.],
            # Recency: decay over 7 days
            recency: (1 - ((($now | tonumber) - ($metas[.].last_accessed // 0)) / 604800) | if . < 0 then 0 elif . > 1 then 1 else . end),
            # Importance: from metadata
            importance: ($metas[.].importance // 0.5),
            # Combined score
            score: ((1 - $dists[.]) * 0.5 + (1 - ((($now | tonumber) - ($metas[.].last_accessed // 0)) / 604800) | if . < 0 then 0 elif . > 1 then 1 else . end) * 0.25 + ($metas[.].importance // 0.5) * 0.25)
        }) |
        sort_by(-.score)
    '
}

# Format context for prompt injection
format_context() {
    local episodes="$1"
    local patterns="$2"
    local procedures="$3"
    local limit="$4"

    echo "## Relevant Past Experiences"
    echo ""
    echo "$episodes" | jq -r ".[0:$limit] | .[] | \"- \" + .document" 2>/dev/null
    echo ""
    echo "## Learned Patterns"
    echo ""
    echo "$patterns" | jq -r ".[0:$limit] | .[] | \"- \" + .document" 2>/dev/null
    echo ""
    echo "## Recommended Procedure"
    echo ""
    echo "$procedures" | jq -r '.documents[0][0] // "No specific procedure found"' 2>/dev/null
}
```

### 3. Memory Consolidator (`lib/consolidator.sh`)

Periodically summarizes episodic memory into semantic patterns (runs end-of-session or daily).

```bash
#!/bin/bash
# Memory Consolidator - Episodic → Semantic extraction
# Based on LangMem consolidation patterns

consolidate_memories() {
    local session="${1:-all}"
    local threshold="${2:-10}"  # Min episodes before consolidation

    # Get episodes since last consolidation
    local episodes=$(mcp_chroma_get \
        --collection "jarvis-episodes" \
        --limit 100 \
        --where '{"consolidated": {"$ne": true}}')

    local count=$(echo "$episodes" | jq '.documents[0] | length')

    if (( count < threshold )); then
        log_info "Only $count episodes, skipping consolidation (threshold: $threshold)"
        return 0
    fi

    # Group episodes by task type
    local task_types=$(echo "$episodes" | jq -r '.metadatas[0] | map(.task_type) | unique | .[]')

    for task_type in $task_types; do
        consolidate_task_type "$task_type" "$episodes"
    done

    # Mark episodes as consolidated
    local episode_ids=$(echo "$episodes" | jq -r '.ids[0] | .[]')
    for id in $episode_ids; do
        mcp_chroma_update_documents \
            --collection "jarvis-episodes" \
            --ids "[\"$id\"]" \
            --metadatas '[{"consolidated": true}]'
    done

    log_info "Consolidated $count episodes into semantic patterns"
}

consolidate_task_type() {
    local task_type="$1"
    local episodes="$2"

    # Filter episodes for this task type
    local type_episodes=$(echo "$episodes" | jq --arg type "$task_type" '
        .documents[0] as $docs |
        .metadatas[0] as $metas |
        [range(0; ($docs | length))] |
        map(select($metas[.].task_type == $type)) |
        map($docs[.])
    ')

    local count=$(echo "$type_episodes" | jq 'length')
    if (( count < 3 )); then
        return 0  # Need at least 3 episodes to extract patterns
    fi

    # Use Claude to extract patterns
    local consolidation_prompt="You are analyzing $count task executions of type '$task_type'.

## Episodes
$(echo "$type_episodes" | jq -r '.[]')

## Your Task
Extract generalizable patterns that appeared across multiple episodes:
1. What approaches consistently worked?
2. What anti-patterns should be avoided?
3. What's the most effective procedure?

Output as JSON array:
[
  {
    \"pattern\": \"Always X when doing Y because Z\",
    \"confidence\": 0.X,  // Higher if seen in more episodes
    \"category\": \"$task_type\"
  }
]"

    local patterns=$(call_claude "$consolidation_prompt")

    # Store each pattern in semantic memory
    echo "$patterns" | jq -c '.[]' | while read -r pattern; do
        local content=$(echo "$pattern" | jq -r '.pattern')
        local confidence=$(echo "$pattern" | jq -r '.confidence')
        local category=$(echo "$pattern" | jq -r '.category')

        # Check if similar pattern exists (to avoid duplicates)
        local existing=$(mcp_chroma_query \
            --collection "jarvis-patterns" \
            --query_texts "$content" \
            --n_results 1)

        local distance=$(echo "$existing" | jq -r '.distances[0][0] // 1')

        if (( $(echo "$distance > 0.15" | bc -l) )); then
            # New pattern - add it
            local id="pattern-$(echo "$content" | md5sum | cut -c1-12)"
            mcp_chroma_add_documents \
                --collection "jarvis-patterns" \
                --ids "[\"$id\"]" \
                --documents "[\"$content\"]" \
                --metadatas "[{
                    \"type\": \"pattern\",
                    \"category\": \"$category\",
                    \"confidence\": $confidence,
                    \"created_at\": $(date +%s),
                    \"confirmation_count\": 1
                }]"
        else
            # Similar pattern exists - increase confidence
            local existing_id=$(echo "$existing" | jq -r '.ids[0][0]')
            local existing_conf=$(echo "$existing" | jq -r '.metadatas[0][0].confidence // 0.5')
            local new_conf=$(echo "$existing_conf + 0.05" | bc)

            mcp_chroma_update_documents \
                --collection "jarvis-patterns" \
                --ids "[\"$existing_id\"]" \
                --metadatas "[{
                    \"confidence\": $new_conf,
                    \"last_confirmed\": $(date +%s),
                    \"confirmation_count\": $(echo $existing | jq '.metadatas[0][0].confirmation_count // 0 + 1')
                }]"
        fi
    done
}
```

### 4. Procedure Evolver (`lib/procedure-evolver.sh`)

Updates procedural memory based on performance data.

```bash
#!/bin/bash
# Procedure Evolver - Updates system prompts based on what works

evolve_procedures() {
    local task_type="$1"

    # Get current procedure
    local current=$(mcp_chroma_query \
        --collection "jarvis-procedures" \
        --query_texts "$task_type" \
        --n_results 1)

    local current_procedure=$(echo "$current" | jq -r '.documents[0][0] // "No procedure exists"')
    local current_version=$(echo "$current" | jq -r '.metadatas[0][0].version // 0')

    # Get recent successful episodes for this task type
    local successes=$(mcp_chroma_query \
        --collection "jarvis-episodes" \
        --query_texts "$task_type" \
        --n_results 20 \
        --where '{"outcome": "success", "task_type": "'$task_type'"}')

    # Get recent failures
    local failures=$(mcp_chroma_query \
        --collection "jarvis-episodes" \
        --query_texts "$task_type" \
        --n_results 10 \
        --where '{"outcome": "failure", "task_type": "'$task_type'"}')

    # Get relevant patterns
    local patterns=$(mcp_chroma_query \
        --collection "jarvis-patterns" \
        --query_texts "$task_type" \
        --n_results 10)

    # Generate evolved procedure
    local evolution_prompt="You are evolving a procedure for '$task_type' tasks.

## Current Procedure (v$current_version)
$current_procedure

## Recent Successes
$(echo "$successes" | jq -r '.documents[0] | .[]' | head -10)

## Recent Failures
$(echo "$failures" | jq -r '.documents[0] | .[]' | head -5)

## Learned Patterns
$(echo "$patterns" | jq -r '.documents[0] | .[]' | head -10)

## Your Task
Create an improved procedure that:
1. Incorporates successful patterns
2. Avoids failure patterns
3. Is actionable and specific
4. Builds on the current procedure (don't start from scratch)

Output the new procedure as a markdown document."

    local new_procedure=$(call_claude "$evolution_prompt")

    # Validate the new procedure isn't significantly worse
    # (Simple heuristic: must be longer than 100 chars and contain steps)
    if [[ ${#new_procedure} -gt 100 ]] && echo "$new_procedure" | grep -qE '^[0-9]+\.' ; then
        local new_version=$((current_version + 1))
        local id="procedure-$task_type"

        # Upsert the procedure
        mcp_chroma_add_documents \
            --collection "jarvis-procedures" \
            --ids "[\"$id\"]" \
            --documents "[$(echo "$new_procedure" | jq -Rs .)]" \
            --metadatas "[{
                \"type\": \"procedure\",
                \"task_type\": \"$task_type\",
                \"version\": $new_version,
                \"last_updated\": $(date +%s)
            }]"

        log_info "Evolved procedure for '$task_type' to v$new_version"
    else
        log_warn "New procedure failed validation, keeping current version"
    fi
}
```

---

## Integration Points

### 1. DBOS Workflow Integration

Modify `dbos/workflows.py` to integrate reflection:

```python
from dbos import DBOS

@DBOS.step()
def step_reflect_on_outcome(job: JarvisJob, execution_result: dict) -> dict:
    """Post-task reflection step - stores learnings."""
    import subprocess

    result = subprocess.run(
        ["bash", "-c", f"source lib/reflector.sh && reflect_on_task '{job.working_dir}' '{json.dumps(job.dict())}' '{execution_result.get('status', 'unknown')}'"],
        capture_output=True,
        text=True
    )

    return {
        "reflection_output": result.stdout,
        "reflection_error": result.stderr if result.returncode != 0 else None
    }

@DBOS.step()
def step_retrieve_context(job: JarvisJob) -> dict:
    """Pre-task retrieval step - gets relevant memories."""
    import subprocess

    result = subprocess.run(
        ["bash", "-c", f"source lib/memory-retriever.sh && retrieve_context '{job.command}' '{job.metadata.get('task_type', 'general')}'"],
        capture_output=True,
        text=True
    )

    return {
        "retrieved_context": result.stdout
    }
```

### 2. Agent Wrapper Integration

Modify `agent-scripts/agent-wrapper.sh` to inject retrieved context:

```bash
# After line ~320, before ENHANCED_PROMPT construction

if [[ "${SWARM_FEATURE_SELF_IMPROVEMENT:-1}" == "1" ]]; then
    source "$WRAPPER_DIR/../lib/memory-retriever.sh"

    RETRIEVED_CONTEXT=$(retrieve_context "$ORIGINAL_PROMPT" "$TASK_TYPE")

    if [[ -n "$RETRIEVED_CONTEXT" ]]; then
        ENHANCED_PROMPT+="

---
## Learned Context (from previous tasks)

$RETRIEVED_CONTEXT

Use these learnings to inform your approach. Adapt patterns to the current task.
"
    fi
fi
```

### 3. Swarm Harness Integration

Modify `bin/swarm-harness` to trigger reflection after task completion:

```bash
# After exit code capture (around line 540)

if [[ "${SWARM_FEATURE_SELF_IMPROVEMENT:-1}" == "1" ]]; then
    source "$HARNESS_DIR/../lib/reflector.sh"

    log_info "Running post-task reflection..."
    reflect_on_task "$TASK_DIR" "$TASK_JSON" "$STATUS"
fi
```

---

## Consolidation Schedule

```bash
# Add to crontab or run in swarm-supervisor cleanup
# Daily consolidation at 3 AM
0 3 * * * /path/to/bin/jarvis-consolidate

# Or trigger at end of session in swarm-supervisor
if [[ "$SESSION_COMPLETE" == "true" ]]; then
    source lib/consolidator.sh
    consolidate_memories "$SESSION"
fi
```

---

## Feature Flags

```bash
# In lib/swarm-features.sh

# Self-improvement layer
SWARM_FEATURE_SELF_IMPROVEMENT="${SWARM_FEATURE_SELF_IMPROVEMENT:-1}"  # Master switch
SWARM_FEATURE_REFLECTION="${SWARM_FEATURE_REFLECTION:-1}"              # Post-task reflection
SWARM_FEATURE_MEMORY_RETRIEVAL="${SWARM_FEATURE_MEMORY_RETRIEVAL:-1}"  # Pre-task context
SWARM_FEATURE_CONSOLIDATION="${SWARM_FEATURE_CONSOLIDATION:-1}"        # Periodic consolidation
SWARM_FEATURE_PROCEDURE_EVOLUTION="${SWARM_FEATURE_PROCEDURE_EVOLUTION:-0}"  # Experimental

# Memory settings
JARVIS_MEMORY_COLLECTION_EPISODES="${JARVIS_MEMORY_COLLECTION_EPISODES:-jarvis-episodes}"
JARVIS_MEMORY_COLLECTION_PATTERNS="${JARVIS_MEMORY_COLLECTION_PATTERNS:-jarvis-patterns}"
JARVIS_MEMORY_COLLECTION_PROCEDURES="${JARVIS_MEMORY_COLLECTION_PROCEDURES:-jarvis-procedures}"
JARVIS_CONSOLIDATION_THRESHOLD="${JARVIS_CONSOLIDATION_THRESHOLD:-10}"
```

---

## Implementation Tasks for /parallel

### Task 1: Core Memory Functions
- Create `lib/memory-core.sh` with ChromaDB collection initialization
- Create `lib/reflector.sh` with `reflect_on_task()`
- Create `lib/memory-retriever.sh` with `retrieve_context()` and `rank_memories()`

### Task 2: Consolidation System
- Create `lib/consolidator.sh` with `consolidate_memories()` and `consolidate_task_type()`
- Create `bin/jarvis-consolidate` CLI wrapper

### Task 3: Procedure Evolution
- Create `lib/procedure-evolver.sh` with `evolve_procedures()`
- Add verification gates for procedure changes

### Task 4: DBOS Integration
- Modify `dbos/workflows.py` to add reflection and retrieval steps
- Modify `dbos/api.py` to expose memory endpoints

### Task 5: Agent Integration
- Modify `agent-scripts/agent-wrapper.sh` to inject retrieved context
- Modify `bin/swarm-harness` to trigger post-task reflection
- Update `lib/swarm-features.sh` with new feature flags

---

## Success Criteria

1. **Memory Persistence**: Patterns from Session A are available in Session B
2. **Retrieval Quality**: Top-3 retrieved patterns are relevant to task (human eval)
3. **Reflection Value**: Agents perform better on similar tasks after reflection
4. **Consolidation**: 10 episodes consolidate into 2-3 semantic patterns
5. **No Regression**: Task success rate doesn't decrease with self-improvement enabled

---

## References

- [Reflexion: Language Agents with Verbal Reinforcement Learning](https://arxiv.org/abs/2303.11366) - NeurIPS 2023
- [Gödel Agent: Self-Referential Framework](https://arxiv.org/abs/2410.04444) - Oct 2024
- [LangChain Reflection Agents](https://blog.langchain.com/reflection-agents/)
- [Better Ways to Build Self-Improving AI Agents](https://yoheinakajima.com/better-ways-to-build-self-improving-ai-agents/) - Yohei Nakajima
- [Long-Term Agentic Memory with LangGraph](https://medium.com/@anil.jain.baba/long-term-agentic-memory-with-langgraph-824050b09852)
- [ChromaDB Memory Management Cookbook](https://cookbook.chromadb.dev/strategies/memory-management/)
