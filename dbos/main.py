#!/usr/bin/env python3
"""
Jarvis DBOS Worker - Main Entry Point

A durable execution worker for Jarvis that survives crashes and
resumes from checkpoints.

Usage:
    python main.py                    # Start API server
    python main.py --setup-db         # Set up Postgres database
    python main.py --config           # Show configuration

Environment Variables:
    DBOS_DATABASE_URL     - Postgres connection string
    JARVIS_API_PORT       - API server port (default: 8000)
    META_AUTOMATION_HOME  - Path to meta-automation (default: ~/meta-automation)
"""
import os
import sys
import argparse
import subprocess

# Add current directory to path for imports
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from config import get_config, print_config, PostgresSetup


def setup_database():
    """Set up the Postgres database for DBOS."""
    config = get_config()
    print("Setting up Postgres database for DBOS...")
    print()

    # Check if docker is available
    try:
        subprocess.run(["docker", "--version"], capture_output=True, check=True)
        print("Docker detected. Starting Postgres container...")
        print()
        print("Run this command:")
        print(PostgresSetup.docker_command())
        print()
        print("Then set the environment variable:")
        print("export DBOS_DATABASE_URL=postgresql://postgres:postgres@localhost:5432/jarvis_dbos")

    except (subprocess.CalledProcessError, FileNotFoundError):
        print("Docker not found. Please install Postgres manually:")
        print()
        print(PostgresSetup.create_database_sql())
        print()
        print("Then set DBOS_DATABASE_URL to your connection string.")


def start_server():
    """Start the DBOS worker API server."""
    config = get_config()

    print("=" * 60)
    print("  Jarvis DBOS Worker")
    print("  Durable Execution for AI Agent Orchestration")
    print("=" * 60)
    print()
    print(f"API Server: http://{config.api_host}:{config.api_port}")
    print(f"Database: {config.database_url.split('@')[-1] if '@' in config.database_url else config.database_url}")
    print(f"Workspace: {config.default_workspace}")
    print()
    print("Endpoints:")
    print("  POST /jobs          - Submit a job")
    print("  GET  /jobs          - List all jobs")
    print("  GET  /jobs/{id}     - Get job status")
    print("  POST /batch         - Submit batch of jobs")
    print("  GET  /health        - Health check")
    print()
    print("Starting server...")
    print()

    # Ensure workspace exists
    os.makedirs(config.default_workspace, exist_ok=True)

    # Start uvicorn
    import uvicorn
    from api import app

    uvicorn.run(
        app,
        host=config.api_host,
        port=config.api_port,
        log_level="info"
    )


def main():
    parser = argparse.ArgumentParser(
        description="Jarvis DBOS Worker - Durable Execution for AI Agents"
    )
    parser.add_argument(
        "--setup-db",
        action="store_true",
        help="Set up the Postgres database"
    )
    parser.add_argument(
        "--config",
        action="store_true",
        help="Show current configuration"
    )
    parser.add_argument(
        "--port",
        type=int,
        default=None,
        help="Override API server port"
    )

    args = parser.parse_args()

    if args.port:
        os.environ["JARVIS_API_PORT"] = str(args.port)

    if args.setup_db:
        setup_database()
    elif args.config:
        print_config()
    else:
        start_server()


if __name__ == "__main__":
    main()
