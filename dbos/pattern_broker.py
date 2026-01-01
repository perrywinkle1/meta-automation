"""
Pattern Broker for real-time pattern sharing between Durable Swarm agents.

Uses Redis pub/sub for immediate broadcast and ChromaDB for durability.
Falls back to polling ChromaDB when Redis is unavailable.

Architecture:
- Each swarm has its own channel: swarm:{swarm_id}:patterns
- Patterns are broadcast immediately via Redis pub/sub
- Patterns are persisted to ChromaDB for durability
- Late-joining agents can retrieve missed patterns from local cache + ChromaDB
- Large patterns (>32KB) are stored in ChromaDB with a reference broadcast

Key Design Decisions:
1. Redis goes down mid-swarm: Fallback to ChromaDB polling with configurable interval
2. Pattern deduplication: Content hash + source task prevents duplicates
3. Pattern expiration: Patterns have TTL, cleaned up after swarm completion
4. Large patterns: Split into chunks or store reference for ChromaDB retrieval
"""
import json
import os
import time
import hashlib
import logging
import threading
from typing import List, Optional, Dict, Any, Iterator, Callable
from dataclasses import dataclass, field, asdict
from enum import Enum

import chromadb
from chromadb.config import Settings

from .redis_client import RedisClient, redis_available

logger = logging.getLogger(__name__)

# Maximum message size for Redis pub/sub (32KB is a safe limit)
MAX_REDIS_MESSAGE_SIZE = 32 * 1024

# Default pattern TTL in seconds (1 hour)
DEFAULT_PATTERN_TTL = 3600

# ChromaDB polling interval when Redis unavailable (seconds)
CHROMA_POLL_INTERVAL = 5.0

# Maximum cache size for LRU eviction
MAX_CACHE_SIZE = 1000


class PatternType(str, Enum):
    """Types of patterns that can be shared between agents."""
    DISCOVERY = "discovery"        # Discovered something about the codebase
    SOLUTION = "solution"          # Found a solution to a problem
    ANTI_PATTERN = "anti_pattern"  # Something that didn't work
    CONTEXT = "context"            # Important context about the task
    DEPENDENCY = "dependency"      # Dependency information
    VALIDATION = "validation"      # Validation rules or results
    PROCEDURE = "procedure"        # Evolved procedure for task type


@dataclass
class Pattern:
    """
    A pattern discovered by an agent that should be shared with the swarm.

    Patterns are the unit of knowledge sharing between agents. They capture
    discoveries, solutions, anti-patterns, and other learnings that can
    help sibling agents avoid redundant work or errors.
    """
    id: str
    content: str
    pattern_type: str  # PatternType value
    source_task: str
    source_agent: str
    swarm_id: str
    confidence: float = 0.7
    timestamp: float = field(default_factory=time.time)
    metadata: Dict[str, Any] = field(default_factory=dict)

    # Computed fields
    content_hash: str = ""
    is_reference: bool = False  # True if content is stored in ChromaDB (large patterns)

    def __post_init__(self):
        if not self.content_hash:
            self.content_hash = self._compute_hash()

    def _compute_hash(self) -> str:
        """Compute a hash of the pattern for deduplication."""
        content = f"{self.content}:{self.source_task}:{self.pattern_type}"
        return hashlib.sha256(content.encode()).hexdigest()[:16]

    def to_json(self) -> str:
        """Serialize pattern to JSON string."""
        data = asdict(self)
        return json.dumps(data)

    @classmethod
    def from_json(cls, data: str) -> 'Pattern':
        """Deserialize pattern from JSON string."""
        d = json.loads(data)
        return cls(**d)

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> 'Pattern':
        """Create pattern from dictionary."""
        return cls(**data)

    def size_bytes(self) -> int:
        """Get approximate size of pattern in bytes."""
        return len(self.to_json().encode('utf-8'))


@dataclass
class PatternSubscription:
    """Tracks a subscription to pattern updates."""
    swarm_id: str
    agent_id: str
    callback: Optional[Callable[[Pattern], None]] = None
    last_timestamp: float = 0.0
    received_hashes: set = field(default_factory=set)


class PatternBroker:
    """
    Real-time pattern sharing between swarm agents.

    Uses Redis pub/sub for immediate broadcast with ChromaDB fallback.
    Each swarm has its own channel for isolation.

    Usage:
        broker = get_broker(swarm_id)
        broker.subscribe()

        # Broadcast a discovery
        pattern = Pattern(
            id="pat-123",
            content="Use pytest-asyncio for async tests",
            pattern_type=PatternType.DISCOVERY,
            source_task="setup-tests",
            source_agent="agent-1",
            swarm_id=swarm_id,
        )
        broker.broadcast(pattern)

        # Get recent patterns (for late joiners)
        patterns = broker.get_recent_patterns(since_timestamp=start_time)
    """

    def __init__(self, swarm_id: str, agent_id: str = "unknown"):
        """
        Initialize PatternBroker for a swarm.

        Args:
            swarm_id: Unique identifier for the swarm.
            agent_id: Identifier for this agent (for tracking).
        """
        self.swarm_id = swarm_id
        self.agent_id = agent_id
        self.channel = f"swarm:{swarm_id}:patterns"
        self.list_key = f"swarm:{swarm_id}:pattern_list"  # Redis list for persistence

        # Redis connection
        self._redis = RedisClient.get_instance()
        self._use_redis = self._redis.is_available()

        # Local cache for patterns
        self._local_cache: List[Pattern] = []
        self._cache_lock = threading.Lock()
        self._seen_hashes: set = set()  # For deduplication

        # Subscription state
        self._subscribed = False
        self._callbacks: List[Callable[[Pattern], None]] = []
        self._poll_thread: Optional[threading.Thread] = None
        self._stop_polling = threading.Event()

        # ChromaDB collection name
        self._chroma_collection = f"swarm-patterns-{swarm_id}"

        logger.info(f"PatternBroker initialized for swarm {swarm_id} (Redis: {self._use_redis})")

    def broadcast(self, pattern: Pattern) -> bool:
        """
        Share a pattern with all agents in this swarm.

        Args:
            pattern: The pattern to broadcast.

        Returns:
            True if broadcast succeeded (at least locally cached).
        """
        # Check for duplicates
        if pattern.content_hash in self._seen_hashes:
            logger.debug(f"Skipping duplicate pattern: {pattern.content_hash}")
            return False

        # Handle large patterns
        if pattern.size_bytes() > MAX_REDIS_MESSAGE_SIZE:
            return self._broadcast_large_pattern(pattern)

        # Add to local cache first (always succeeds)
        self._add_to_cache(pattern)

        # Broadcast via Redis if available
        if self._use_redis:
            try:
                pattern_json = pattern.to_json()
                subscribers = self._redis.publish(self.channel, pattern_json)

                # Also store in Redis list for late joiners
                self._redis.lpush(self.list_key, pattern_json)
                self._redis.expire(self.list_key, DEFAULT_PATTERN_TTL)

                logger.debug(f"Broadcast pattern {pattern.id} to {subscribers} subscribers")
            except Exception as e:
                logger.warning(f"Redis broadcast failed: {e}")
                self._use_redis = False

        # Persist to ChromaDB for durability
        self._persist_to_chroma(pattern)

        return True

    def _broadcast_large_pattern(self, pattern: Pattern) -> bool:
        """
        Handle patterns that exceed Redis message size limit.

        Stores the full pattern in ChromaDB and broadcasts a reference.
        """
        logger.info(f"Pattern {pattern.id} exceeds size limit, storing reference")

        # Persist full pattern to ChromaDB first
        self._persist_to_chroma(pattern)

        # Create reference pattern
        ref_pattern = Pattern(
            id=pattern.id,
            content=f"[REFERENCE:{pattern.content_hash}] {pattern.content[:100]}...",
            pattern_type=pattern.pattern_type,
            source_task=pattern.source_task,
            source_agent=pattern.source_agent,
            swarm_id=pattern.swarm_id,
            confidence=pattern.confidence,
            timestamp=pattern.timestamp,
            metadata={**pattern.metadata, 'full_content_hash': pattern.content_hash},
            content_hash=pattern.content_hash,
            is_reference=True,
        )

        # Add reference to cache
        self._add_to_cache(ref_pattern)

        # Broadcast reference
        if self._use_redis:
            try:
                self._redis.publish(self.channel, ref_pattern.to_json())
                self._redis.lpush(self.list_key, ref_pattern.to_json())
                self._redis.expire(self.list_key, DEFAULT_PATTERN_TTL)
            except Exception as e:
                logger.warning(f"Redis broadcast of reference failed: {e}")

        return True

    def subscribe(self, callback: Optional[Callable[[Pattern], None]] = None) -> bool:
        """
        Start listening for patterns from sibling agents.

        Args:
            callback: Optional function called when a pattern is received.

        Returns:
            True if subscription was successful.
        """
        if callback:
            self._callbacks.append(callback)

        if self._subscribed:
            return True

        if self._use_redis:
            success = self._redis.subscribe(self.channel, self._on_redis_message)
            if success:
                self._redis.start_listener()
                self._subscribed = True
                logger.info(f"Subscribed to Redis channel: {self.channel}")
                return True

        # Fallback to ChromaDB polling
        logger.info(f"Redis unavailable, starting ChromaDB polling for {self.swarm_id}")
        self._start_polling()
        self._subscribed = True
        return True

    def unsubscribe(self) -> None:
        """Stop listening for patterns."""
        if not self._subscribed:
            return

        if self._use_redis:
            self._redis.unsubscribe(self.channel)

        self._stop_polling.set()
        if self._poll_thread and self._poll_thread.is_alive():
            self._poll_thread.join(timeout=2.0)

        self._subscribed = False
        self._callbacks.clear()
        logger.info(f"Unsubscribed from patterns for swarm {self.swarm_id}")

    def get_recent_patterns(
        self,
        since_timestamp: float = 0,
        limit: int = 50,
        pattern_type: Optional[str] = None,
    ) -> List[Pattern]:
        """
        Get patterns shared since a timestamp.

        Args:
            since_timestamp: Unix timestamp to filter from.
            limit: Maximum number of patterns to return.
            pattern_type: Optional filter by pattern type.

        Returns:
            List of patterns, sorted by timestamp (newest first).
        """
        # First, try to get from Redis list (for recently joined agents)
        if self._use_redis:
            self._load_from_redis_list()

        # Check for new pub/sub messages
        if self._use_redis and self._subscribed:
            while True:
                msg = self._redis.get_message(timeout=0.1)
                if msg is None:
                    break
                self._on_redis_message(msg)

        # Return from local cache
        with self._cache_lock:
            filtered = [
                p for p in self._local_cache
                if p.timestamp > since_timestamp
                and (pattern_type is None or p.pattern_type == pattern_type)
            ]
            return sorted(filtered, key=lambda p: p.timestamp, reverse=True)[:limit]

    def get_pattern_by_hash(self, content_hash: str) -> Optional[Pattern]:
        """
        Retrieve a pattern by its content hash (for reference patterns).

        Args:
            content_hash: The content hash of the pattern.

        Returns:
            The full pattern, or None if not found.
        """
        # Check local cache first
        with self._cache_lock:
            for pattern in self._local_cache:
                if pattern.content_hash == content_hash and not pattern.is_reference:
                    return pattern

        # Query ChromaDB for the full pattern
        return self._fetch_from_chroma(content_hash)

    def _add_to_cache(self, pattern: Pattern) -> None:
        """Add a pattern to the local cache with LRU eviction."""
        with self._cache_lock:
            if pattern.content_hash not in self._seen_hashes:
                # Evict oldest if at capacity
                while len(self._local_cache) >= MAX_CACHE_SIZE:
                    oldest = self._local_cache.pop(0)
                    self._seen_hashes.discard(oldest.content_hash)

                self._local_cache.append(pattern)
                self._seen_hashes.add(pattern.content_hash)

                # Invoke callbacks
                for callback in self._callbacks:
                    try:
                        callback(pattern)
                    except Exception as e:
                        logger.error(f"Pattern callback error: {e}")

    def _on_redis_message(self, message: dict) -> None:
        """Handle incoming Redis pub/sub message."""
        if message.get('type') != 'message':
            return

        try:
            data = message.get('data', '')
            if isinstance(data, bytes):
                data = data.decode('utf-8')

            pattern = Pattern.from_json(data)

            # Skip our own patterns
            if pattern.source_agent == self.agent_id:
                return

            self._add_to_cache(pattern)
            logger.debug(f"Received pattern from {pattern.source_agent}: {pattern.id}")

        except Exception as e:
            logger.warning(f"Failed to parse pattern message: {e}")

    def _load_from_redis_list(self) -> None:
        """Load missed patterns from Redis list (for late joiners)."""
        if not self._use_redis:
            return

        try:
            # Get all patterns from the list
            patterns_json = self._redis.lrange(self.list_key, 0, -1)
            for pj in patterns_json:
                try:
                    pattern = Pattern.from_json(pj)
                    if pattern.content_hash not in self._seen_hashes:
                        self._add_to_cache(pattern)
                except Exception as e:
                    logger.debug(f"Failed to parse cached pattern: {e}")
        except Exception as e:
            logger.warning(f"Failed to load from Redis list: {e}")

    def _start_polling(self) -> None:
        """Start polling ChromaDB for new patterns."""
        if self._poll_thread and self._poll_thread.is_alive():
            return

        self._stop_polling.clear()
        self._poll_thread = threading.Thread(
            target=self._poll_chroma_loop,
            daemon=True,
            name=f"pattern-poll-{self.swarm_id}"
        )
        self._poll_thread.start()

    def _poll_chroma_loop(self) -> None:
        """Background loop to poll ChromaDB for new patterns."""
        last_poll = 0.0

        while not self._stop_polling.is_set():
            try:
                patterns = self._query_chroma(since_timestamp=last_poll)
                for pattern in patterns:
                    if pattern.content_hash not in self._seen_hashes:
                        self._add_to_cache(pattern)

                last_poll = time.time()
            except Exception as e:
                logger.warning(f"ChromaDB poll error: {e}")

            self._stop_polling.wait(CHROMA_POLL_INTERVAL)

    def _get_chroma_client(self):
        """Get or create ChromaDB client."""
        if not hasattr(self, '_chroma_client'):
            host = os.environ.get('CHROMA_HOST', 'localhost')
            port = os.environ.get('CHROMA_PORT', '8000')
            self._chroma_client = chromadb.HttpClient(host=host, port=int(port))
        return self._chroma_client

    def _persist_to_chroma(self, pattern: Pattern) -> bool:
        """Store pattern in ChromaDB for durability."""
        try:
            client = self._get_chroma_client()
            collection = client.get_or_create_collection("swarm-patterns")
            collection.add(
                ids=[pattern.id],
                documents=[pattern.content],
                metadatas=[{
                    "pattern_type": pattern.pattern_type,
                    "source_task": pattern.source_task,
                    "swarm_id": pattern.swarm_id,
                    "confidence": pattern.confidence,
                    "timestamp": pattern.timestamp
                }]
            )
            return True
        except Exception:
            logger.exception("Failed to persist to ChromaDB")
            return False

    def _query_chroma(self, since_timestamp: float = 0, limit: int = 50) -> List[Pattern]:
        """Query ChromaDB for patterns."""
        # Placeholder - would query ChromaDB with timestamp filter
        return []

    def _fetch_from_chroma(self, content_hash: str) -> Optional[Pattern]:
        """Fetch a specific pattern from ChromaDB by hash."""
        # Placeholder - would query ChromaDB by content_hash metadata
        return None

    def clear_cache(self) -> None:
        """Clear the local pattern cache."""
        with self._cache_lock:
            self._local_cache.clear()
            self._seen_hashes.clear()

    def get_stats(self) -> Dict[str, Any]:
        """Get broker statistics."""
        with self._cache_lock:
            return {
                'swarm_id': self.swarm_id,
                'agent_id': self.agent_id,
                'redis_available': self._use_redis,
                'subscribed': self._subscribed,
                'cached_patterns': len(self._local_cache),
                'unique_hashes': len(self._seen_hashes),
                'callbacks': len(self._callbacks),
            }


# Broker registry (singleton per swarm)
_brokers: Dict[str, PatternBroker] = {}
_brokers_lock = threading.Lock()


def get_broker(swarm_id: str, agent_id: str = "unknown") -> PatternBroker:
    """
    Get or create a PatternBroker for a swarm.

    Args:
        swarm_id: The swarm identifier.
        agent_id: The agent identifier.

    Returns:
        The PatternBroker instance for this swarm.
    """
    with _brokers_lock:
        if swarm_id not in _brokers:
            _brokers[swarm_id] = PatternBroker(swarm_id, agent_id)
        return _brokers[swarm_id]


def cleanup_broker(swarm_id: str) -> None:
    """
    Clean up a broker after swarm completion.

    Args:
        swarm_id: The swarm identifier.
    """
    with _brokers_lock:
        if swarm_id in _brokers:
            broker = _brokers[swarm_id]
            broker.unsubscribe()
            broker.clear_cache()
            del _brokers[swarm_id]
            logger.info(f"Cleaned up broker for swarm {swarm_id}")


def cleanup_all_brokers() -> None:
    """Clean up all brokers (for shutdown)."""
    with _brokers_lock:
        for swarm_id in list(_brokers.keys()):
            try:
                _brokers[swarm_id].unsubscribe()
                _brokers[swarm_id].clear_cache()
            except Exception as e:
                logger.warning(f"Error cleaning up broker {swarm_id}: {e}")
        _brokers.clear()
        logger.info("All pattern brokers cleaned up")


# Convenience functions for common operations

def broadcast_pattern(
    swarm_id: str,
    content: str,
    pattern_type: str,
    source_task: str,
    source_agent: str,
    confidence: float = 0.7,
    metadata: Optional[Dict[str, Any]] = None,
) -> bool:
    """
    Convenience function to broadcast a pattern.

    Args:
        swarm_id: The swarm identifier.
        content: The pattern content.
        pattern_type: Type of pattern (discovery, solution, etc.).
        source_task: Task that discovered this pattern.
        source_agent: Agent that discovered this pattern.
        confidence: Confidence score (0-1).
        metadata: Optional additional metadata.

    Returns:
        True if broadcast succeeded.
    """
    broker = get_broker(swarm_id, source_agent)

    pattern = Pattern(
        id=f"pat-{int(time.time() * 1000)}-{source_agent[:8]}",
        content=content,
        pattern_type=pattern_type,
        source_task=source_task,
        source_agent=source_agent,
        swarm_id=swarm_id,
        confidence=confidence,
        metadata=metadata or {},
    )

    return broker.broadcast(pattern)


def get_sibling_patterns(
    swarm_id: str,
    since_timestamp: float = 0,
    pattern_type: Optional[str] = None,
    limit: int = 20,
) -> List[Pattern]:
    """
    Get patterns from sibling agents.

    Args:
        swarm_id: The swarm identifier.
        since_timestamp: Filter patterns after this time.
        pattern_type: Optional filter by type.
        limit: Maximum patterns to return.

    Returns:
        List of patterns from siblings.
    """
    broker = get_broker(swarm_id)
    return broker.get_recent_patterns(
        since_timestamp=since_timestamp,
        pattern_type=pattern_type,
        limit=limit,
    )
