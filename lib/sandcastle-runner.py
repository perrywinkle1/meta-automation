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


def run_claude_in_sandbox(
    sandbox: Sandbox,
    prompt: str,
    model: str = None,
    dangerously_skip_permissions: bool = True
) -> int:
    """Run Claude CLI inside the sandbox."""

    # Build the claude command
    cmd = ["claude"]

    if model:
        cmd.extend(["--model", model])

    if dangerously_skip_permissions:
        cmd.append("--dangerously-skip-permissions")

    # The prompt needs to be passed carefully
    cmd.append(prompt)

    # Execute in container
    print(f"🏰 Running in Sandcastle: {' '.join(cmd[:3])}...")

    exit_code, output = sandbox.container.exec_run(
        cmd,
        workdir="/sandbox/data",
        environment={
            "ANTHROPIC_API_KEY": os.environ.get("ANTHROPIC_API_KEY", ""),
            "HOME": "/home/sandbox",
            "TERM": "xterm-256color",
        },
        stdin=True,
        tty=True,
        stream=True,
        demux=True
    )

    # Stream output
    for stdout_chunk, stderr_chunk in output:
        if stdout_chunk:
            sys.stdout.write(stdout_chunk.decode())
            sys.stdout.flush()
        if stderr_chunk:
            sys.stderr.write(stderr_chunk.decode())
            sys.stderr.flush()

    return exit_code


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
