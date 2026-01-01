"""
Configuration for Jarvis DBOS Worker.

DBOS requires a Postgres database for durable execution.
You can use a local Postgres or a cloud-hosted one.
"""
import os
from dataclasses import dataclass, field
from typing import Optional


@dataclass
class DBOSConfig:
    """DBOS configuration."""

    # Postgres connection for DBOS system database
    # This stores workflow state, checkpoints, and recovery data
    database_url: str = field(
        default_factory=lambda: os.environ.get(
            "DBOS_DATABASE_URL",
            "postgresql://localhost:5432/jarvis_dbos"
        )
    )

    # Application name
    app_name: str = "jarvis-worker"

    # Worker configuration
    worker_threads: int = field(
        default_factory=lambda: int(os.environ.get("DBOS_WORKER_THREADS", "4"))
    )

    # API server configuration
    api_host: str = field(
        default_factory=lambda: os.environ.get("JARVIS_API_HOST", "0.0.0.0")
    )
    api_port: int = field(
        default_factory=lambda: int(os.environ.get("JARVIS_API_PORT", "8001"))
    )

    # Jarvis paths
    meta_automation_home: str = field(
        default_factory=lambda: os.environ.get(
            "META_AUTOMATION_HOME",
            os.path.expanduser("~/meta-automation")
        )
    )
    default_workspace: str = field(
        default_factory=lambda: os.environ.get(
            "JARVIS_WORKSPACE",
            os.path.expanduser("~/jarvis-workspace")
        )
    )

    # Redis (optional, for compatibility with existing swarm)
    redis_url: Optional[str] = field(
        default_factory=lambda: os.environ.get("REDIS_URL")
    )


@dataclass
class PostgresSetup:
    """Helper to set up Postgres for DBOS."""

    @staticmethod
    def create_database_sql(db_name: str = "jarvis_dbos") -> str:
        """SQL to create the DBOS database."""
        return f"""
-- Create database for DBOS
CREATE DATABASE {db_name};

-- DBOS will create its own tables automatically
-- No manual schema setup required
"""

    @staticmethod
    def docker_command(db_name: str = "jarvis_dbos") -> str:
        """Docker command to run a local Postgres for testing."""
        return f"""
docker run -d \\
  --name jarvis-postgres \\
  -e POSTGRES_DB={db_name} \\
  -e POSTGRES_USER=postgres \\
  -e POSTGRES_PASSWORD=postgres \\
  -p 5432:5432 \\
  postgres:16-alpine
"""


def get_config() -> DBOSConfig:
    """Get the current configuration."""
    return DBOSConfig()


def print_config():
    """Print current configuration (for debugging)."""
    config = get_config()
    print("Jarvis DBOS Worker Configuration")
    print("=" * 40)
    print(f"Database URL: {config.database_url}")
    print(f"App Name: {config.app_name}")
    print(f"Worker Threads: {config.worker_threads}")
    print(f"API Host: {config.api_host}")
    print(f"API Port: {config.api_port}")
    print(f"Meta-Automation Home: {config.meta_automation_home}")
    print(f"Default Workspace: {config.default_workspace}")
    print(f"Redis URL: {config.redis_url or 'Not configured'}")


if __name__ == "__main__":
    print_config()
    print()
    print("To set up Postgres with Docker:")
    print(PostgresSetup.docker_command())
