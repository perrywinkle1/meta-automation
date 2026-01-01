"""
Swarm Integration Module

Connects the orchestrator, agent workflows, pattern broker, and API.
Provides initialization, health checks, and a high-level API for swarm execution.

This is the main entry point for the durable swarm system.
"""

import os
import uuid
import logging
from typing import Optional, Dict, Any, List
from dataclasses import dataclass, field
from datetime import datetime
from enum import Enum

from .redis_client import RedisClient

logger = logging.getLogger(__name__)


class ServiceStatus(str, Enum):
    """Status of external services."""
    AVAILABLE = "available"
    UNAVAILABLE = "unavailable"
    DEGRADED = "degraded"
    UNKNOWN = "unknown"


@dataclass
class HealthStatus:
    """Health status of the swarm system."""
    orchestrator: str = "ready"
    postgres: ServiceStatus = ServiceStatus.UNKNOWN
    redis: ServiceStatus = ServiceStatus.UNKNOWN
    chromadb: ServiceStatus = ServiceStatus.UNKNOWN
    overall: ServiceStatus = ServiceStatus.UNKNOWN
    degraded: bool = False
    checked_at: datetime = field(default_factory=datetime.utcnow)

    def to_dict(self) -> Dict[str, Any]:
        """Convert to dictionary for API responses."""
        return {
            "orchestrator": self.orchestrator,
            "postgres": self.postgres.value,
            "redis": self.redis.value,
            "chromadb": self.chromadb.value,
            "overall": self.overall.value,
            "degraded": self.degraded,
            "checked_at": self.checked_at.isoformat()
        }


class SwarmSystem:
    """
    Main entry point for the durable swarm system.

    Coordinates all components:
    - SwarmOrchestrator: Decomposes and schedules tasks
    - PatternBroker: Real-time pattern sharing between agents
    - AgentWorkflow: Individual agent durable execution
    - APIs: HTTP endpoints for job submission and monitoring

    Usage:
        swarm = SwarmSystem.get_instance()
        result = swarm.run_swarm("build a REST API", working_dir="/path/to/project")
    """

    _instance: Optional['SwarmSystem'] = None

    def __init__(self):
        self._orchestrator = None
        self._pattern_broker = None
        self._health_status = HealthStatus()
        self._initialized = False
        self._check_services()

    @classmethod
    def get_instance(cls) -> 'SwarmSystem':
        """Get or create the singleton instance."""
        if cls._instance is None:
            cls._instance = SwarmSystem()
        return cls._instance

    @classmethod
    def reset_instance(cls):
        """Reset the singleton instance (for testing)."""
        cls._instance = None

    def _check_services(self):
        """Check availability of all required services."""
        self._health_status = HealthStatus()

        # Check Postgres (via DBOS)
        self._health_status.postgres = self._check_postgres()

        # Check Redis
        self._health_status.redis = self._check_redis()

        # Check ChromaDB
        self._health_status.chromadb = self._check_chromadb()

        # Determine overall status
        if self._health_status.postgres == ServiceStatus.UNAVAILABLE:
            # Postgres is required for DBOS
            self._health_status.overall = ServiceStatus.UNAVAILABLE
            self._health_status.degraded = True
        elif (self._health_status.redis == ServiceStatus.UNAVAILABLE or
              self._health_status.chromadb == ServiceStatus.UNAVAILABLE):
            # Redis and ChromaDB are optional but degrade functionality
            self._health_status.overall = ServiceStatus.DEGRADED
            self._health_status.degraded = True
        else:
            self._health_status.overall = ServiceStatus.AVAILABLE
            self._health_status.degraded = False

        self._health_status.checked_at = datetime.utcnow()

    def _check_postgres(self) -> ServiceStatus:
        """Check if Postgres is available."""
        try:
            import psycopg2
            db_url = os.environ.get(
                'DBOS_DATABASE_URL',
                'postgresql://localhost:5432/jarvis_dbos'
            )
            # Parse connection string
            conn = psycopg2.connect(db_url, connect_timeout=5)
            conn.close()
            return ServiceStatus.AVAILABLE
        except ImportError:
            logger.warning("psycopg2 not installed")
            return ServiceStatus.UNKNOWN
        except Exception as e:
            logger.warning(f"Postgres connection failed: {e}")
            return ServiceStatus.UNAVAILABLE

    def _check_redis(self) -> ServiceStatus:
        """Check if Redis is available."""
        try:
            redis_client = RedisClient.get_instance()
            if redis_client.is_available():
                return ServiceStatus.AVAILABLE
            return ServiceStatus.UNAVAILABLE
        except Exception as e:
            logger.warning(f"Redis check failed: {e}")
            return ServiceStatus.UNAVAILABLE

    def _check_chromadb(self) -> ServiceStatus:
        """Check if ChromaDB is available."""
        try:
            import requests
            host = os.environ.get('CHROMA_HOST', 'localhost')
            port = os.environ.get('CHROMA_PORT', '8000')
            resp = requests.get(
                f"http://{host}:{port}/api/v2/heartbeat",
                timeout=5
            )
            if resp.status_code == 200:
                return ServiceStatus.AVAILABLE
            return ServiceStatus.UNAVAILABLE
        except ImportError:
            logger.warning("requests package not installed")
            return ServiceStatus.UNKNOWN
        except Exception as e:
            logger.warning(f"ChromaDB check failed: {e}")
            return ServiceStatus.UNAVAILABLE

    def health_check(self, refresh: bool = False) -> Dict[str, Any]:
        """
        Get health status of all services.

        Args:
            refresh: If True, re-check all services

        Returns:
            Dictionary with service statuses
        """
        if refresh:
            self._check_services()
        return self._health_status.to_dict()

    def get_orchestrator(self):
        """
        Get the swarm orchestrator (lazy loading).

        Returns:
            SwarmOrchestrator instance or None if not available
        """
        if self._orchestrator is None:
            try:
                from .swarm_orchestrator import SwarmOrchestrator
                self._orchestrator = SwarmOrchestrator()
            except ImportError as e:
                logger.warning(f"Could not import SwarmOrchestrator: {e}")
                return None
        return self._orchestrator

    def get_pattern_broker(self):
        """
        Get the pattern broker (lazy loading).

        Returns:
            PatternBroker instance or None if not available
        """
        if self._pattern_broker is None:
            try:
                from .pattern_broker import get_broker
                self._pattern_broker = get_broker()
            except ImportError as e:
                logger.warning(f"Could not import PatternBroker: {e}")
                return None
        return self._pattern_broker

    def run_swarm(
        self,
        command: str,
        working_dir: str,
        max_agents: int = 10,
        max_minutes: int = 60,
        enable_learning: bool = True,
        share_patterns_realtime: bool = True,
        validation: Optional[Dict[str, Any]] = None,
        **kwargs
    ) -> Dict[str, Any]:
        """
        High-level API to run a swarm job.

        This is the main entry point for executing complex tasks with
        the durable swarm system.

        Args:
            command: The task/prompt to execute
            working_dir: Working directory for execution
            max_agents: Maximum parallel agents (default: 10)
            max_minutes: Total timeout in minutes (default: 60)
            enable_learning: Enable self-improvement features
            share_patterns_realtime: Enable real-time pattern sharing
            validation: Validation configuration

        Returns:
            Dictionary with job result including:
            - id: Swarm job ID
            - status: Current status
            - agents: Agent statuses
            - result: Final result (if completed)
        """
        # Generate unique swarm ID
        swarm_id = f"swarm-{uuid.uuid4().hex[:8]}"

        # Build the job
        try:
            from .execution_plan import SwarmJob
            job = SwarmJob(
                id=swarm_id,
                command=command,
                working_dir=working_dir,
                max_agents=max_agents,
                max_minutes=max_minutes,
                enable_learning=enable_learning,
                share_patterns_realtime=share_patterns_realtime,
                validation=validation,
                **kwargs
            )
        except ImportError:
            # Fallback if execution_plan module not yet created
            job = {
                "id": swarm_id,
                "command": command,
                "working_dir": working_dir,
                "max_agents": max_agents,
                "max_minutes": max_minutes,
                "enable_learning": enable_learning,
                "share_patterns_realtime": share_patterns_realtime,
                "validation": validation,
                **kwargs
            }

        # Check health before proceeding
        health = self.health_check(refresh=True)
        if health["overall"] == ServiceStatus.UNAVAILABLE.value:
            return {
                "id": swarm_id,
                "status": "failed",
                "error": "Required services unavailable",
                "health": health
            }

        # Get orchestrator
        orchestrator = self.get_orchestrator()
        if orchestrator is None:
            # Fallback to single-agent execution
            return self._run_single_agent(job)

        # Run the swarm via orchestrator
        try:
            if hasattr(job, 'model_dump'):
                result = orchestrator.run_swarm(job)
            else:
                result = orchestrator.run_swarm_dict(job)
            return result
        except Exception as e:
            logger.error(f"Swarm execution failed: {e}")
            return {
                "id": swarm_id,
                "status": "failed",
                "error": str(e)
            }

    def _run_single_agent(self, job) -> Dict[str, Any]:
        """
        Fallback to single-agent execution when orchestrator unavailable.
        Uses the basic jarvis_workflow from workflows.py.
        """
        try:
            from .workflows import jarvis_workflow
            from .models import JarvisJob, BudgetConfig, CapabilitiesConfig

            # Convert to JarvisJob format
            if isinstance(job, dict):
                jarvis_job = JarvisJob(
                    id=job.get("id", f"job-{uuid.uuid4().hex[:8]}"),
                    command=job.get("command", ""),
                    working_dir=job.get("working_dir", os.getcwd()),
                    budget=BudgetConfig(
                        max_minutes=job.get("max_minutes", 30)
                    ),
                    capabilities=CapabilitiesConfig()
                )
            else:
                jarvis_job = JarvisJob(
                    id=job.id,
                    command=job.command,
                    working_dir=job.working_dir,
                    budget=BudgetConfig(max_minutes=job.max_minutes)
                )

            result = jarvis_workflow(jarvis_job.model_dump())
            return {
                "id": jarvis_job.id,
                "status": result.get("status", "unknown"),
                "mode": "single-agent",
                "result": result
            }
        except Exception as e:
            logger.error(f"Single-agent fallback failed: {e}")
            job_id = job.get("id") if isinstance(job, dict) else job.id
            return {
                "id": job_id,
                "status": "failed",
                "error": str(e),
                "mode": "single-agent"
            }

    def list_active_swarms(self) -> List[Dict[str, Any]]:
        """
        List all active swarm jobs.

        Returns:
            List of active swarm status dictionaries
        """
        orchestrator = self.get_orchestrator()
        if orchestrator is None:
            return []

        try:
            return orchestrator.list_active()
        except Exception as e:
            logger.error(f"Failed to list active swarms: {e}")
            return []

    def get_swarm_status(self, swarm_id: str) -> Optional[Dict[str, Any]]:
        """
        Get status of a specific swarm.

        Args:
            swarm_id: The swarm job ID

        Returns:
            Status dictionary or None if not found
        """
        orchestrator = self.get_orchestrator()
        if orchestrator is None:
            return None

        try:
            return orchestrator.get_status(swarm_id)
        except Exception as e:
            logger.error(f"Failed to get swarm status: {e}")
            return None

    def cancel_swarm(self, swarm_id: str) -> bool:
        """
        Cancel a running swarm.

        Args:
            swarm_id: The swarm job ID

        Returns:
            True if cancellation was successful
        """
        orchestrator = self.get_orchestrator()
        if orchestrator is None:
            return False

        try:
            return orchestrator.cancel(swarm_id)
        except Exception as e:
            logger.error(f"Failed to cancel swarm: {e}")
            return False


# Module-level functions for convenience

def get_swarm_system() -> SwarmSystem:
    """Get the singleton SwarmSystem instance."""
    return SwarmSystem.get_instance()


def run_swarm(command: str, working_dir: str, **kwargs) -> Dict[str, Any]:
    """
    Convenience function to run a swarm.

    Args:
        command: The task to execute
        working_dir: Working directory
        **kwargs: Additional options

    Returns:
        Job result dictionary
    """
    return get_swarm_system().run_swarm(command, working_dir, **kwargs)


def health_check(refresh: bool = False) -> Dict[str, Any]:
    """Get health status of the swarm system."""
    return get_swarm_system().health_check(refresh=refresh)
