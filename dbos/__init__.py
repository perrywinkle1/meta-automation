"""
DBOS Durable Swarm Module

This module provides durable execution for the Jarvis swarm system:
- SwarmSystem: Main entry point for swarm execution
- SwarmOrchestrator: Task decomposition and scheduling
- PatternBroker: Real-time pattern sharing
- Workflows: DBOS durable workflow definitions
"""

from .swarm_integration import (
    SwarmSystem,
    RedisClient,
    ServiceStatus,
    get_swarm_system,
    run_swarm,
    health_check,
)

from .models import (
    JarvisJob,
    JobResult,
    JobStatus,
    JobPriority,
    ValidationConfig,
    BudgetConfig,
)

__all__ = [
    # Integration
    "SwarmSystem",
    "RedisClient",
    "ServiceStatus",
    "get_swarm_system",
    "run_swarm",
    "health_check",
    # Models
    "JarvisJob",
    "JobResult",
    "JobStatus",
    "JobPriority",
    "ValidationConfig",
    "BudgetConfig",
]
