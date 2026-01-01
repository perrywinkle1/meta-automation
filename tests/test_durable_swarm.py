"""
Durable Swarm Test Suite

Comprehensive tests for the durable swarm system including:
- Unit tests for individual components
- Integration tests for component interaction
- End-to-end tests for full swarm execution

Run with: pytest tests/test_durable_swarm.py -v
Run integration tests: pytest tests/test_durable_swarm.py -v -m integration
"""

import os
import sys
import json
import uuid
import tempfile
from datetime import datetime
from unittest.mock import Mock, patch, MagicMock
from typing import Dict, Any

import pytest

# Add dbos to path for imports
sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', 'dbos'))


# =============================================================================
# Fixtures
# =============================================================================

@pytest.fixture
def temp_workspace():
    """Create a temporary workspace directory."""
    with tempfile.TemporaryDirectory() as tmpdir:
        yield tmpdir


@pytest.fixture
def mock_redis():
    """Mock Redis client for testing."""
    with patch('dbos.swarm_integration.RedisClient') as mock:
        instance = Mock()
        instance.is_available.return_value = True
        instance.publish.return_value = True
        mock.get_instance.return_value = instance
        yield instance


@pytest.fixture
def mock_services():
    """Mock all external services."""
    with patch.dict(os.environ, {
        'DBOS_DATABASE_URL': 'postgresql://test:test@localhost:5432/test',
        'REDIS_HOST': 'localhost',
        'REDIS_PORT': '6379',
        'CHROMA_HOST': 'localhost',
        'CHROMA_PORT': '8000',
    }):
        yield


# =============================================================================
# Test Models
# =============================================================================

class TestModels:
    """Tests for Pydantic models in the swarm system."""

    def test_job_status_enum(self):
        """Test JobStatus enum values."""
        from models import JobStatus
        assert JobStatus.PENDING.value == "pending"
        assert JobStatus.COMPLETED.value == "completed"
        assert JobStatus.FAILED.value == "failed"

    def test_jarvis_job_creation(self):
        """Test JarvisJob model creation."""
        from models import JarvisJob, JobPriority

        job = JarvisJob(
            id="test-job-1",
            command="Build a REST API",
            working_dir="/tmp/test"
        )

        assert job.id == "test-job-1"
        assert job.command == "Build a REST API"
        assert job.priority == JobPriority.NORMAL
        assert job.budget.max_minutes == 30

    def test_jarvis_job_with_validation(self):
        """Test JarvisJob with validation config."""
        from models import JarvisJob, ValidationConfig

        job = JarvisJob(
            id="test-job-2",
            command="Write tests",
            working_dir="/tmp/test",
            validation=ValidationConfig(
                files_must_exist=["tests/test_main.py"],
                test="pytest tests/"
            )
        )

        assert len(job.validation.files_must_exist) == 1
        assert job.validation.test == "pytest tests/"

    def test_job_result_serialization(self):
        """Test JobResult serialization."""
        from models import JobResult, JobStatus

        result = JobResult(
            job_id="test-1",
            status=JobStatus.COMPLETED,
            exit_code=0,
            duration_seconds=45.5
        )

        # Test JSON serialization
        json_str = result.model_dump_json()
        data = json.loads(json_str)
        assert data["job_id"] == "test-1"
        assert data["exit_code"] == 0


# =============================================================================
# Test Execution Plan
# =============================================================================

class TestExecutionPlan:
    """Tests for the execution plan module."""

    def test_subtask_creation(self):
        """Test SubTask creation with defaults."""
        try:
            from execution_plan import SubTask
        except ImportError:
            pytest.skip("execution_plan module not yet created")

        task = SubTask(
            id="task-1",
            name="test-task",
            prompt="Do something useful",
            owner_files=["src/main.py"],
            depends_on=[]
        )

        assert task.id == "task-1"
        assert task.name == "test-task"
        assert len(task.owner_files) == 1
        assert task.estimated_minutes == 20  # default

    def test_subtask_with_dependencies(self):
        """Test SubTask with dependencies."""
        try:
            from execution_plan import SubTask
        except ImportError:
            pytest.skip("execution_plan module not yet created")

        task = SubTask(
            id="task-2",
            name="dependent-task",
            prompt="Build on previous work",
            owner_files=["src/api.py"],
            depends_on=["task-1"],
            priority=5
        )

        assert "task-1" in task.depends_on
        assert task.priority == 5

    def test_execution_plan_waves(self):
        """Test ExecutionPlan wave organization."""
        try:
            from execution_plan import ExecutionPlan, SubTask
        except ImportError:
            pytest.skip("execution_plan module not yet created")

        # Create tasks with dependencies
        task1 = SubTask(
            id="db",
            name="database",
            prompt="Set up database schema",
            owner_files=["prisma/schema.prisma"],
            depends_on=[]
        )
        task2 = SubTask(
            id="auth",
            name="auth-service",
            prompt="Implement authentication",
            owner_files=["src/auth/"],
            depends_on=["db"]
        )
        task3 = SubTask(
            id="api",
            name="api-routes",
            prompt="Create REST endpoints",
            owner_files=["src/routes/"],
            depends_on=["db"]
        )
        task4 = SubTask(
            id="tests",
            name="test-suite",
            prompt="Write tests",
            owner_files=["tests/"],
            depends_on=["auth", "api"]
        )

        # Build plan
        plan = ExecutionPlan.from_tasks([task1, task2, task3, task4])

        # Verify wave structure
        assert len(plan.waves) == 3
        assert len(plan.waves[0]) == 1  # db only
        assert len(plan.waves[1]) == 2  # auth and api (parallel)
        assert len(plan.waves[2]) == 1  # tests

    def test_get_ready_tasks(self):
        """Test getting tasks ready for execution."""
        try:
            from execution_plan import ExecutionPlan, SubTask
        except ImportError:
            pytest.skip("execution_plan module not yet created")

        task1 = SubTask(id="t1", name="first", prompt="", owner_files=[], depends_on=[])
        task2 = SubTask(id="t2", name="second", prompt="", owner_files=[], depends_on=["t1"])

        plan = ExecutionPlan.from_tasks([task1, task2])

        # Initially only t1 is ready
        ready = plan.get_ready_tasks(completed=set())
        assert len(ready) == 1
        assert ready[0].id == "t1"

        # After t1 completes, t2 is ready
        ready = plan.get_ready_tasks(completed={"t1"})
        assert len(ready) == 1
        assert ready[0].id == "t2"


# =============================================================================
# Test Pattern Broker
# =============================================================================

class TestPatternBroker:
    """Tests for the pattern broker module."""

    def test_pattern_creation(self):
        """Test Pattern model creation."""
        try:
            from pattern_broker import Pattern
        except ImportError:
            pytest.skip("pattern_broker module not yet created")

        pattern = Pattern(
            id="pattern-1",
            category="testing",
            content="Use pytest-asyncio for async tests",
            confidence=0.85,
            source_agent="agent-1"
        )

        assert pattern.category == "testing"
        assert pattern.confidence == 0.85

    def test_broadcast_pattern(self, mock_redis):
        """Test broadcasting patterns to swarm."""
        try:
            from pattern_broker import PatternBroker, Pattern
        except ImportError:
            pytest.skip("pattern_broker module not yet created")

        broker = PatternBroker()
        pattern = Pattern(
            id="pattern-1",
            category="testing",
            content="Use fixtures for test data",
            confidence=0.9,
            source_agent="agent-2"
        )

        result = broker.broadcast(pattern, swarm_id="swarm-123")
        assert result is True

    def test_fallback_without_redis(self):
        """Test broker fallback when Redis unavailable."""
        try:
            from pattern_broker import PatternBroker, Pattern
        except ImportError:
            pytest.skip("pattern_broker module not yet created")

        with patch('dbos.pattern_broker.RedisClient') as mock:
            instance = Mock()
            instance.is_available.return_value = False
            mock.get_instance.return_value = instance

            broker = PatternBroker()
            pattern = Pattern(
                id="pattern-1",
                category="testing",
                content="Fallback test",
                confidence=0.7,
                source_agent="agent-1"
            )

            # Should not raise, just store locally
            result = broker.broadcast(pattern, swarm_id="swarm-123")
            # Fallback mode may return False or store locally
            assert result is not None


# =============================================================================
# Test Swarm Orchestrator
# =============================================================================

class TestSwarmOrchestrator:
    """Tests for the swarm orchestrator."""

    def test_orchestrator_creation(self):
        """Test orchestrator instantiation."""
        try:
            from swarm_orchestrator import SwarmOrchestrator
        except ImportError:
            pytest.skip("swarm_orchestrator module not yet created")

        orchestrator = SwarmOrchestrator()
        assert orchestrator is not None

    def test_decompose_simple_task(self):
        """Test task decomposition."""
        try:
            from swarm_orchestrator import SwarmOrchestrator
            from execution_plan import SwarmJob
        except ImportError:
            pytest.skip("swarm_orchestrator module not yet created")

        orchestrator = SwarmOrchestrator()
        job = SwarmJob(
            id="test-swarm",
            command="Add a logout button",
            working_dir="/tmp/test"
        )

        subtasks = orchestrator.decompose(job)
        assert len(subtasks) >= 1

    def test_decompose_complex_task(self):
        """Test complex task decomposition into multiple subtasks."""
        try:
            from swarm_orchestrator import SwarmOrchestrator
            from execution_plan import SwarmJob
        except ImportError:
            pytest.skip("swarm_orchestrator module not yet created")

        orchestrator = SwarmOrchestrator()
        job = SwarmJob(
            id="test-swarm",
            command="Build a REST API with authentication, database, and tests",
            working_dir="/tmp/test",
            max_agents=5
        )

        subtasks = orchestrator.decompose(job)
        # Should decompose into multiple parallel tasks
        assert len(subtasks) >= 2

    def test_build_execution_plan(self):
        """Test building execution plan from subtasks."""
        try:
            from swarm_orchestrator import SwarmOrchestrator
            from execution_plan import SubTask
        except ImportError:
            pytest.skip("swarm_orchestrator module not yet created")

        orchestrator = SwarmOrchestrator()
        subtasks = [
            SubTask(id="t1", name="first", prompt="", owner_files=[], depends_on=[]),
            SubTask(id="t2", name="second", prompt="", owner_files=[], depends_on=["t1"]),
        ]

        plan = orchestrator.build_plan(subtasks)
        assert len(plan.waves) == 2


# =============================================================================
# Test Swarm Integration
# =============================================================================

class TestSwarmIntegration:
    """Tests for the swarm integration module."""

    def test_swarm_system_singleton(self):
        """Test SwarmSystem singleton pattern."""
        from swarm_integration import SwarmSystem

        # Reset for clean test
        SwarmSystem.reset_instance()

        system1 = SwarmSystem.get_instance()
        system2 = SwarmSystem.get_instance()

        assert system1 is system2

        # Cleanup
        SwarmSystem.reset_instance()

    def test_health_check_structure(self, mock_services):
        """Test health check returns expected structure."""
        from swarm_integration import SwarmSystem

        SwarmSystem.reset_instance()
        with patch('dbos.swarm_integration.SwarmSystem._check_postgres') as mock_pg, \
             patch('dbos.swarm_integration.SwarmSystem._check_redis') as mock_redis, \
             patch('dbos.swarm_integration.SwarmSystem._check_chromadb') as mock_chroma:

            from swarm_integration import ServiceStatus
            mock_pg.return_value = ServiceStatus.AVAILABLE
            mock_redis.return_value = ServiceStatus.AVAILABLE
            mock_chroma.return_value = ServiceStatus.AVAILABLE

            system = SwarmSystem.get_instance()
            health = system.health_check()

            assert "orchestrator" in health
            assert "postgres" in health
            assert "redis" in health
            assert "chromadb" in health
            assert "degraded" in health
            assert "overall" in health

        SwarmSystem.reset_instance()

    def test_health_check_degraded_mode(self, mock_services):
        """Test health check correctly identifies degraded mode."""
        from swarm_integration import SwarmSystem, ServiceStatus

        SwarmSystem.reset_instance()
        with patch.object(SwarmSystem, '_check_postgres', return_value=ServiceStatus.AVAILABLE), \
             patch.object(SwarmSystem, '_check_redis', return_value=ServiceStatus.UNAVAILABLE), \
             patch.object(SwarmSystem, '_check_chromadb', return_value=ServiceStatus.AVAILABLE):

            system = SwarmSystem.get_instance()
            health = system.health_check()

            assert health["degraded"] is True
            assert health["overall"] == "degraded"

        SwarmSystem.reset_instance()

    def test_redis_client_singleton(self):
        """Test RedisClient singleton pattern."""
        from swarm_integration import RedisClient

        # Reset for test
        RedisClient._instance = None

        with patch('redis.Redis') as mock_redis:
            mock_instance = Mock()
            mock_instance.ping.return_value = True
            mock_redis.return_value = mock_instance

            client1 = RedisClient.get_instance()
            client2 = RedisClient.get_instance()

            assert client1 is client2

        RedisClient._instance = None

    def test_run_swarm_returns_id(self, mock_services, temp_workspace):
        """Test run_swarm returns a job ID."""
        from swarm_integration import SwarmSystem

        SwarmSystem.reset_instance()
        with patch.object(SwarmSystem, '_check_postgres') as mock_pg, \
             patch.object(SwarmSystem, '_check_redis') as mock_redis, \
             patch.object(SwarmSystem, '_check_chromadb') as mock_chroma, \
             patch.object(SwarmSystem, 'get_orchestrator', return_value=None):

            from swarm_integration import ServiceStatus
            mock_pg.return_value = ServiceStatus.AVAILABLE
            mock_redis.return_value = ServiceStatus.AVAILABLE
            mock_chroma.return_value = ServiceStatus.AVAILABLE

            system = SwarmSystem.get_instance()

            # Mock the fallback execution
            with patch.object(system, '_run_single_agent') as mock_single:
                mock_single.return_value = {
                    "id": "swarm-test123",
                    "status": "completed"
                }

                result = system.run_swarm(
                    command="Test command",
                    working_dir=temp_workspace
                )

                assert "id" in result
                assert result["id"].startswith("swarm-")

        SwarmSystem.reset_instance()


# =============================================================================
# Test Redis Client
# =============================================================================

class TestRedisClient:
    """Tests for Redis client functionality."""

    def test_redis_unavailable_graceful(self):
        """Test graceful handling when Redis unavailable."""
        from swarm_integration import RedisClient

        RedisClient._instance = None

        with patch('redis.Redis') as mock_redis:
            mock_redis.side_effect = Exception("Connection refused")

            client = RedisClient.get_instance()
            assert not client.is_available()
            assert not client.publish("test", "message")

        RedisClient._instance = None

    def test_redis_publish_success(self):
        """Test successful Redis publish."""
        from swarm_integration import RedisClient

        RedisClient._instance = None

        with patch('redis.Redis') as mock_redis:
            mock_instance = Mock()
            mock_instance.ping.return_value = True
            mock_instance.publish.return_value = 1
            mock_redis.return_value = mock_instance

            client = RedisClient.get_instance()
            assert client.is_available()
            assert client.publish("swarm:test:patterns", '{"test": true}')

        RedisClient._instance = None


# =============================================================================
# Test Workflows
# =============================================================================

class TestWorkflows:
    """Tests for DBOS workflow steps."""

    def test_step_analyze_complexity_simple(self):
        """Test complexity analysis for simple task."""
        from workflows import step_analyze_complexity
        from models import JarvisJob

        job = JarvisJob(
            id="test-1",
            command="Fix typo in README",
            working_dir="/tmp"
        )

        # Note: step_analyze_complexity requires DBOS context
        # In unit tests, we test the logic directly
        result = step_analyze_complexity.__wrapped__(job)

        assert result["complexity"] == "simple"
        assert result["should_decompose"] is False

    def test_step_analyze_complexity_complex(self):
        """Test complexity analysis for complex task."""
        from workflows import step_analyze_complexity
        from models import JarvisJob

        # Create a long command
        long_command = " ".join(["word"] * 600)

        job = JarvisJob(
            id="test-2",
            command=long_command,
            working_dir="/tmp"
        )

        result = step_analyze_complexity.__wrapped__(job)

        assert result["complexity"] == "complex"
        assert result["should_decompose"] is True

    def test_step_generate_prompt(self, temp_workspace):
        """Test prompt generation."""
        from workflows import step_generate_prompt
        from models import JarvisJob

        job = JarvisJob(
            id="test-3",
            command="Build something",
            working_dir=temp_workspace
        )

        env_info = {
            "meta_home": "/opt/meta-automation",
            "jarvis_bin": "/opt/meta-automation/bin/jarvis"
        }

        prompt_file = step_generate_prompt.__wrapped__(job, env_info)

        assert os.path.isfile(prompt_file)
        with open(prompt_file) as f:
            content = f.read()
            assert "Build something" in content
            assert temp_workspace in content


# =============================================================================
# Integration Tests
# =============================================================================

@pytest.mark.integration
class TestSwarmIntegrationE2E:
    """End-to-end integration tests.

    These tests require external services (Postgres, Redis, ChromaDB).
    Run with: pytest -m integration
    """

    @pytest.fixture
    def live_services(self):
        """Check if live services are available."""
        import socket

        def check_port(host, port):
            try:
                sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                sock.settimeout(1)
                result = sock.connect_ex((host, port))
                sock.close()
                return result == 0
            except Exception:
                return False

        postgres_up = check_port('localhost', 5432)
        redis_up = check_port('localhost', 6379)
        chroma_up = check_port('localhost', 8000)

        if not all([postgres_up, redis_up, chroma_up]):
            pytest.skip("Required services not running. Start with: docker compose up -d")

        yield {
            "postgres": postgres_up,
            "redis": redis_up,
            "chroma": chroma_up
        }

    def test_full_health_check(self, live_services):
        """Test health check with live services."""
        from swarm_integration import SwarmSystem

        SwarmSystem.reset_instance()
        system = SwarmSystem.get_instance()
        health = system.health_check(refresh=True)

        assert health["postgres"] == "available"
        assert health["redis"] == "available"
        assert health["overall"] in ["available", "degraded"]

        SwarmSystem.reset_instance()

    def test_redis_pattern_broadcast(self, live_services):
        """Test real Redis pub/sub."""
        from swarm_integration import RedisClient

        RedisClient._instance = None
        client = RedisClient.get_instance()

        assert client.is_available()

        # Test publish
        result = client.publish(
            "swarm:test:patterns",
            json.dumps({"test": True, "timestamp": datetime.utcnow().isoformat()})
        )
        assert result is True

        RedisClient._instance = None

    def test_swarm_submission(self, live_services, temp_workspace):
        """Test submitting a simple swarm job."""
        from swarm_integration import SwarmSystem

        SwarmSystem.reset_instance()
        system = SwarmSystem.get_instance()

        # This would actually run if orchestrator is available
        # For now, it falls back to single-agent mode
        result = system.run_swarm(
            command="echo 'test'",
            working_dir=temp_workspace,
            max_minutes=1
        )

        assert "id" in result
        assert "status" in result

        SwarmSystem.reset_instance()


# =============================================================================
# Performance Tests
# =============================================================================

@pytest.mark.slow
class TestPerformance:
    """Performance benchmarks for critical paths."""

    def test_plan_generation_performance(self):
        """Test execution plan generation is fast enough."""
        import time
        try:
            from execution_plan import ExecutionPlan, SubTask
        except ImportError:
            pytest.skip("execution_plan module not yet created")

        # Create many tasks
        tasks = []
        for i in range(100):
            deps = [f"task-{i-1}"] if i > 0 else []
            tasks.append(SubTask(
                id=f"task-{i}",
                name=f"Task {i}",
                prompt="Do something",
                owner_files=[f"file{i}.py"],
                depends_on=deps
            ))

        start = time.time()
        plan = ExecutionPlan.from_tasks(tasks)
        elapsed = time.time() - start

        # Should complete in under 1 second
        assert elapsed < 1.0
        assert len(plan.waves) == 100  # Linear dependency chain

    def test_health_check_performance(self, mock_services):
        """Test health check completes quickly."""
        import time
        from swarm_integration import SwarmSystem, ServiceStatus

        SwarmSystem.reset_instance()
        with patch.object(SwarmSystem, '_check_postgres', return_value=ServiceStatus.AVAILABLE), \
             patch.object(SwarmSystem, '_check_redis', return_value=ServiceStatus.AVAILABLE), \
             patch.object(SwarmSystem, '_check_chromadb', return_value=ServiceStatus.AVAILABLE):

            system = SwarmSystem.get_instance()

            start = time.time()
            for _ in range(10):
                system.health_check(refresh=False)
            elapsed = time.time() - start

            # 10 cached health checks should be instant
            assert elapsed < 0.1

        SwarmSystem.reset_instance()


# =============================================================================
# Configuration for pytest
# =============================================================================

def pytest_configure(config):
    """Configure pytest markers."""
    config.addinivalue_line(
        "markers", "integration: marks tests as integration tests (requires services)"
    )
    config.addinivalue_line(
        "markers", "slow: marks tests as slow (deselect with '-m \"not slow\"')"
    )
