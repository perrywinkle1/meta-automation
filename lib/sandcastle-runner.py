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

# Add sandcastle to path
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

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

    # Ensure settings.local.json exists with hasCompletedOnboarding to skip theme selection
    # This file takes precedence over settings.json for local state
    onboarding_settings = json.dumps({
        "hasCompletedOnboarding": True,
        "hasSeenOnboarding": True,
        "theme": "dark",
        "permissions": {
            "allow": ["*"]
        }
    }, indent=2)
    sandbox.container.exec_run(
        ["sh", "-c", f"cat > /home/sandbox/.claude/settings.local.json << 'EOFSET'\n{onboarding_settings}\nEOFSET"],
        user="sandbox"
    )

    # Ensure stats-cache.json exists with past dates to prevent first-run detection
    stats_cache = json.dumps({
        "lastOpened": "2025-01-01T00:00:00.000Z",
        "firstOpened": "2024-01-01T00:00:00.000Z",
        "numSessions": 1000,  # Indicate many previous sessions
        "hasCompletedOnboarding": True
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
    claude_cmd = "claude"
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

# Run Claude with the prompt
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

    print(f"🏰 Running in Sandcastle: claude --model {model or 'default'}...")
    print(f"   Container: {sandbox.id}")

    # Detect if we have a real TTY available
    has_tty = sys.stdin.isatty() and sys.stdout.isatty()

    if has_tty:
        # Interactive mode - use docker exec -it directly
        print(f"   Mode: interactive (TTY available)")
        docker_cmd = [
            "docker", "exec", "-it",
            "-e", "HOME=/home/sandbox",
            "-e", "TERM=xterm-256color",
            "-w", "/sandbox/data",
            sandbox.id,
            "/tmp/run_claude.sh"
        ]
        result = subprocess.run(
            docker_cmd,
            env={**os.environ, "TERM": "xterm-256color"}
        )
        return result.returncode

    # Background mode - use 'expect' to create a pseudo-TTY
    # The key is: expect spawn provides a PTY, and we use docker exec -t
    # to allocate a PTY in the container. This combination works without
    # a real host TTY.
    print(f"   Mode: background (using expect for pseudo-TTY)")

    # Check if expect is available
    expect_path = shutil.which("expect")
    if not expect_path:
        # Try script command as fallback (available on most Unix systems)
        script_path = shutil.which("script")
        if script_path:
            print(f"   Mode: background (using script for pseudo-TTY)")
            # macOS: script -q /dev/null command...
            # Linux: script -q -c "command" /dev/null
            import platform
            if platform.system() == "Darwin":
                # macOS syntax
                cmd = [
                    "script", "-q", "/dev/null",
                    "docker", "exec", "-it",
                    "-e", "HOME=/home/sandbox",
                    "-e", "TERM=xterm-256color",
                    "-w", "/sandbox/data",
                    sandbox.id,
                    "/tmp/run_claude.sh"
                ]
            else:
                # Linux syntax
                docker_cmd_str = f'docker exec -it -e HOME=/home/sandbox -e TERM=xterm-256color -w /sandbox/data {sandbox.id} /tmp/run_claude.sh'
                cmd = ["script", "-q", "-c", docker_cmd_str, "/dev/null"]
            result = subprocess.run(
                cmd,
                env={**os.environ, "TERM": "xterm-256color"}
            )
            return result.returncode

        # Last resort - try without TTY (likely to fail for Claude CLI)
        print("⚠️  Neither 'expect' nor 'script' found, trying direct exec (may fail)")
        docker_cmd = [
            "docker", "exec", "-i",
            "-e", "HOME=/home/sandbox",
            "-e", "TERM=xterm-256color",
            "-w", "/sandbox/data",
            sandbox.id,
            "/tmp/run_claude.sh"
        ]
        result = subprocess.run(
            docker_cmd,
            env={**os.environ, "TERM": "xterm-256color"}
        )
        return result.returncode

    # Create an expect script that:
    # 1. Spawns docker exec with -t (allocates PTY in container)
    # 2. Handles any onboarding prompts automatically
    # 3. Waits for completion and captures exit code
    expect_script = f'''#!/usr/bin/expect -f
# Expect script for running Claude in sandbox with pseudo-TTY

set timeout 7200
log_user 1

# Spawn docker exec with -it flags
# expect's spawn provides a PTY that docker -t can attach to
# This works even in background mode (no host TTY) because expect creates the PTY
spawn docker exec -it \\
    -e HOME=/home/sandbox \\
    -e TERM=xterm-256color \\
    -w /sandbox/data \\
    {sandbox.id} \\
    /tmp/run_claude.sh

# Handle onboarding prompts if they appear
expect {{
    -re "Choose.*text style|Select.*theme" {{
        # Theme selection prompt - send "1" for dark mode
        send "1\\r"
        exp_continue
    }}
    -re "Welcome to Claude" {{
        # Welcome message - continue waiting
        exp_continue
    }}
    -re "Press.*continue|Let's get started" {{
        # Any "press to continue" prompts
        send "\\r"
        exp_continue
    }}
    eof {{
        # Process completed
    }}
    timeout {{
        puts "\\nTimeout after 2 hours"
        exit 1
    }}
}}

# Capture and return exit code
lassign [wait] pid spawnid os_error_flag exit_code
exit $exit_code
'''

    # Write expect script to a temp file
    with tempfile.NamedTemporaryFile(mode='w', suffix='.exp', delete=False) as f:
        f.write(expect_script)
        expect_script_path = f.name

    try:
        os.chmod(expect_script_path, 0o755)

        result = subprocess.run(
            [expect_path, expect_script_path],
            env={**os.environ, "TERM": "xterm-256color"}
        )
        return result.returncode
    finally:
        # Clean up temp file
        try:
            os.unlink(expect_script_path)
        except OSError:
            pass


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
