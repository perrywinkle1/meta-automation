"""
Pytest configuration and shared fixtures for Durable Swarm tests.
"""

import os
import sys
import pytest

# Add dbos directory to path
sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', 'dbos'))


def pytest_addoption(parser):
    """Add custom command line options."""
    parser.addoption(
        "--run-integration",
        action="store_true",
        default=False,
        help="Run integration tests that require external services"
    )
    parser.addoption(
        "--run-slow",
        action="store_true",
        default=False,
        help="Run slow performance tests"
    )


def pytest_collection_modifyitems(config, items):
    """Modify test collection based on markers and options."""
    # Skip integration tests unless --run-integration is passed
    if not config.getoption("--run-integration"):
        skip_integration = pytest.mark.skip(
            reason="need --run-integration option to run"
        )
        for item in items:
            if "integration" in item.keywords:
                item.add_marker(skip_integration)

    # Skip slow tests unless --run-slow is passed
    if not config.getoption("--run-slow"):
        skip_slow = pytest.mark.skip(reason="need --run-slow option to run")
        for item in items:
            if "slow" in item.keywords:
                item.add_marker(skip_slow)


@pytest.fixture(scope="session")
def project_root():
    """Get the project root directory."""
    return os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


@pytest.fixture(scope="session")
def dbos_dir(project_root):
    """Get the dbos directory."""
    return os.path.join(project_root, "dbos")


@pytest.fixture
def clean_env():
    """Provide a clean environment for tests."""
    # Store original env
    original_env = os.environ.copy()

    # Set test environment
    os.environ["SWARM_FEATURE_SELF_IMPROVEMENT"] = "0"
    os.environ["SWARM_FEATURE_REFLECTION"] = "0"

    yield

    # Restore original env
    os.environ.clear()
    os.environ.update(original_env)
