#!/usr/bin/env python3
"""
sandcastle-runner.py - Run Claude/Jarvis inside a Sandcastle sandbox.

Creates an isolated Docker environment with:
- Network restricted to whitelisted domains
- Filesystem isolation (only project dir mounted)
- Resource limits (CPU, memory)
- Claude Code CLI pre-installed

Usage:
    python3 sandcastle-runner.py --prompt "your task" --working-dir /path/to/project
    python3 sandcastle-runner.py --prompt "your task" --model sonnet --timeout 3600
"""

import sys
import os
import argparse
import signal

# Add sandcastle to path (meta-automation root contains sandcastle/)
META_HOME = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, META_HOME)

from sandcastle import Sandbox, SandboxConfig


def create_agent_sandbox(
    working_dir: str,
    timeout: int = 7200,
    cpu: float = 4.0,
    memory: str = "8g",
    extra_domains: list = None
) -> Sandbox:
    """Create a sandbox configured for running Jarvis/Claude agents."""

    # Default allowed domains for agent work
    allowed_domains = [
        # Code hosting
        "github.com",
        "api.github.com",
        "raw.githubusercontent.com",

        # Package registries
        "npmjs.org",
        "registry.npmjs.org",
        "pypi.org",
        "files.pythonhosted.org",

        # AI APIs
        "api.anthropic.com",
        "api.openai.com",

        # Documentation
        "docs.python.org",
        "developer.mozilla.org",
        "developer.apple.com",

        # Web search (for research)
        "www.google.com",
        "duckduckgo.com",
    ]

    if extra_domains:
        allowed_domains.extend(extra_domains)

    config = SandboxConfig(
        mode="agent",
        cpu_count=cpu,
        memory_limit=memory,
        memory_swap=f"{int(memory.rstrip('g')) * 2}g",
        storage_quota="20g",
        timeout=timeout,
        allow_network=True,
        network_mode="bridge",
        allowed_domains=allowed_domains,
        persist_data=True,
        storage_path=working_dir,
        env_vars={
            "ANTHROPIC_API_KEY": os.environ.get("ANTHROPIC_API_KEY", ""),
            "GITHUB_TOKEN": os.environ.get("GITHUB_TOKEN", ""),
            "HOME": "/home/sandbox",
        }
    )

    sandbox = Sandbox(config=config)
    return sandbox


def copy_claude_config_to_sandbox(sandbox: Sandbox) -> bool:
    """Copy ~/.claude config into the sandbox for OAuth authentication."""
    import tarfile
    import io
    import json

    claude_dir = os.path.expanduser("~/.claude")
    if not os.path.exists(claude_dir):
        print("⚠️  No ~/.claude directory found - Claude may need to authenticate")
        return False

    print("📋 Copying Claude config into sandbox...")

    # Create a tar archive of ~/.claude (entire directory)
    tar_stream = io.BytesIO()
    with tarfile.open(fileobj=tar_stream, mode='w') as tar:
        tar.add(claude_dir, arcname='.claude')
    tar_stream.seek(0)

    # Copy into container's home directory
    sandbox.container.put_archive('/home/sandbox', tar_stream)

    # Create settings.json with API key auth configuration
    # Claude CLI checks these settings to determine auth mode
    settings = json.dumps({
        "hasCompletedOnboarding": True,
        "hasSeenOnboarding": True,
        "theme": "dark",
        "permissions": {
            "allow": ["*"]
        },
        # Tell CLI to use API key from environment
        "primaryApiKeySource": "environment",
        "authMode": "api_key"
    }, indent=2)
    sandbox.container.exec_run(
        ["sh", "-c", f"cat > /home/sandbox/.claude/settings.json << 'EOFSET'\n{settings}\nEOFSET"],
        user="sandbox"
    )

    # Create settings.local.json for additional local overrides
    local_settings = json.dumps({
        "hasCompletedOnboarding": True,
        "permissions": {"allow": ["*"]}
    }, indent=2)
    sandbox.container.exec_run(
        ["sh", "-c", f"cat > /home/sandbox/.claude/settings.local.json << 'EOFLOC'\n{local_settings}\nEOFLOC"],
        user="sandbox"
    )

    # Ensure stats-cache.json exists with past dates to prevent first-run detection
    stats_cache = json.dumps({
        "version": 1,
        "lastOpened": "2025-01-01T00:00:00.000Z",
        "firstOpened": "2024-01-01T00:00:00.000Z",
        "numSessions": 1000,
        "hasCompletedOnboarding": True,
        "lastComputedDate": "2025-12-31",
        "dailyActivity": []
    }, indent=2)
    sandbox.container.exec_run(
        ["sh", "-c", f"cat > /home/sandbox/.claude/stats-cache.json << 'EOFSTATS'\n{stats_cache}\nEOFSTATS"],
        user="sandbox"
    )

    # Run onboarding completion script - select dark theme and complete setup
    # This handles the case where CLI still shows onboarding despite settings
    print("🔧 Running onboarding completion in sandbox...")
    onboarding_script = '''
#!/bin/bash
# Auto-complete Claude onboarding by simulating key presses
# The onboarding asks for theme selection (1-6), we select 1 (Dark mode)
echo "1" | timeout 5 claude --version 2>/dev/null || true
'''
    sandbox.container.exec_run(
        ["sh", "-c", onboarding_script],
        user="sandbox",
        environment={"HOME": "/home/sandbox", "TERM": "dumb"}
    )

    # Fix permissions
    sandbox.container.exec_run(
        ["chown", "-R", "sandbox:sandbox", "/home/sandbox/.claude"],
        user="root"
    )

    print("✅ Claude config copied and onboarding handled")
    return True


def run_claude_in_sandbox(
    sandbox: Sandbox,
    prompt: str,
    model: str = None,
    dangerously_skip_permissions: bool = True
) -> int:
    """
    Run Claude CLI inside the sandbox with proper TTY handling.

    Uses 'expect' to create a pseudo-TTY that works even when running in
    background mode (no real TTY available). This is essential for Claude
    CLI v2.x which requires TTY for onboarding and tool use.

    The key insight is:
    - docker exec -t allocates a pseudo-TTY in the container
    - docker exec -i keeps stdin open
    - When running in background (no host TTY), we use 'expect spawn' to
      provide a PTY that docker can attach to, allowing -t to work
    """
    import subprocess
    import shutil
    import tempfile

    # Copy Claude OAuth config into sandbox
    copy_claude_config_to_sandbox(sandbox)

    # Write prompt to a temp file in the container to avoid shell escaping issues
    sandbox.container.exec_run(
        ["sh", "-c", f"cat > /tmp/prompt.txt << 'EOFPROMPT'\n{prompt}\nEOFPROMPT"],
        user="sandbox"
    )

    # Build the claude command
    # Use --print mode for sandbox since it works with API key without OAuth
    claude_cmd = "claude --print"
    if model:
        claude_cmd += f" --model {model}"
    if dangerously_skip_permissions:
        claude_cmd += " --dangerously-skip-permissions"

    # Create a wrapper script that runs Claude with the prompt
    wrapper_script = f'''#!/bin/bash
set -e

export HOME=/home/sandbox
export TERM=xterm-256color
cd /sandbox/data

# Read the prompt
PROMPT=$(cat /tmp/prompt.txt)

# Run Claude in --print mode (works with API key, no OAuth needed)
exec {claude_cmd} "$PROMPT"
'''

    # Write wrapper script to container and make executable
    sandbox.container.exec_run(
        ["sh", "-c", f"cat > /tmp/run_claude.sh << 'EOFWRAP'\n{wrapper_script}\nEOFWRAP"],
        user="sandbox"
    )
    # Chmod as root to ensure it works
    sandbox.container.exec_run(
        ["chmod", "+x", "/tmp/run_claude.sh"],
        user="root"
    )

    print(f"🏰 Running in Sandcastle: claude --print --model {model or 'default'}...")
    print(f"   Container: {sandbox.id}")

    # Use --print mode which works with API key (no OAuth/TTY needed)
    # This is simpler and more reliable than trying to handle interactive auth
    docker_cmd = [
        "docker", "exec",
        "-e", "HOME=/home/sandbox",
        "-e", f"ANTHROPIC_API_KEY={os.environ.get('ANTHROPIC_API_KEY', '')}",
        "-w", "/sandbox/data",
        sandbox.id,
        "/tmp/run_claude.sh"
    ]

    result = subprocess.run(docker_cmd)
    return result.returncode


def run_interactive_session(
    sandbox: Sandbox,
    model: str = None
) -> int:
    """Run an interactive Claude session in the sandbox."""
    import subprocess

    # Build command for docker exec
    cmd = ["docker", "exec", "-it", sandbox.id]

    # Build claude command
    claude_cmd = ["claude"]
    if model:
        claude_cmd.extend(["--model", model])
    claude_cmd.append("--dangerously-skip-permissions")

    cmd.extend(claude_cmd)

    print(f"🏰 Starting interactive Sandcastle session...")
    print(f"   Container: {sandbox.id}")
    print(f"   Working dir: /sandbox/data")
    print()

    # Run interactively
    result = subprocess.run(cmd, env={
        **os.environ,
        "TERM": "xterm-256color"
    })

    return result.returncode


def main():
    parser = argparse.ArgumentParser(description="Run Claude in a Sandcastle sandbox")
    parser.add_argument("--prompt", "-p", help="Prompt to send to Claude")
    parser.add_argument("--working-dir", "-d", default=os.getcwd(), help="Working directory to mount")
    parser.add_argument("--model", "-m", help="Claude model to use (sonnet, opus, haiku)")
    parser.add_argument("--timeout", "-t", type=int, default=7200, help="Timeout in seconds")
    parser.add_argument("--cpu", type=float, default=4.0, help="CPU cores")
    parser.add_argument("--memory", default="8g", help="Memory limit")
    parser.add_argument("--interactive", "-i", action="store_true", help="Run interactive session")
    parser.add_argument("--keep-alive", action="store_true", help="Keep sandbox running after completion")
    parser.add_argument("--extra-domains", nargs="+", help="Additional domains to whitelist")

    args = parser.parse_args()

    # Validate
    if not args.prompt and not args.interactive:
        parser.error("Either --prompt or --interactive is required")

    if not os.environ.get("ANTHROPIC_API_KEY"):
        print("⚠️  Warning: ANTHROPIC_API_KEY not set")

    # Create sandbox
    print(f"🏰 Creating Sandcastle sandbox...")
    print(f"   Working dir: {args.working_dir}")
    print(f"   Resources: {args.cpu} CPUs, {args.memory} RAM")
    print(f"   Timeout: {args.timeout}s")
    if args.model:
        print(f"   Model: {args.model}")
    print()

    sandbox = create_agent_sandbox(
        working_dir=args.working_dir,
        timeout=args.timeout,
        cpu=args.cpu,
        memory=args.memory,
        extra_domains=args.extra_domains
    )

    # Handle Ctrl+C gracefully
    def signal_handler(sig, frame):
        print("\n🛑 Caught interrupt, cleaning up sandbox...")
        sandbox.destroy()
        sys.exit(1)

    signal.signal(signal.SIGINT, signal_handler)
    signal.signal(signal.SIGTERM, signal_handler)

    try:
        # Start sandbox
        sandbox.create().start()
        print(f"✅ Sandbox {sandbox.id} running")
        print()

        if args.interactive:
            exit_code = run_interactive_session(sandbox, model=args.model)
        else:
            exit_code = run_claude_in_sandbox(
                sandbox,
                prompt=args.prompt,
                model=args.model
            )

        print()
        print(f"🏁 Claude exited with code: {exit_code}")

        if args.keep_alive:
            print(f"🏰 Sandbox {sandbox.id} still running (--keep-alive)")
            print(f"   To destroy: docker rm -f {sandbox.id}")
        else:
            sandbox.destroy()
            print("🧹 Sandbox destroyed")

        return exit_code

    except Exception as e:
        print(f"❌ Error: {e}")
        sandbox.destroy()
        return 1


if __name__ == "__main__":
    sys.exit(main())
