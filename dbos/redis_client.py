"""
Redis client for Durable Swarm pattern sharing.

Provides a singleton Redis connection with pub/sub support for real-time
pattern broadcasting between swarm agents. Includes automatic reconnection
and graceful degradation when Redis is unavailable.
"""
import atexit
import os
import json
import logging
import threading
from typing import Optional, Callable, Any
from dataclasses import dataclass

try:
    import redis
    from redis.exceptions import ConnectionError, TimeoutError, RedisError
    REDIS_AVAILABLE = True
except ImportError:
    REDIS_AVAILABLE = False
    redis = None  # type: ignore
    ConnectionError = Exception  # type: ignore
    TimeoutError = Exception  # type: ignore
    RedisError = Exception  # type: ignore

logger = logging.getLogger(__name__)


@dataclass
class RedisConfig:
    """Redis connection configuration."""
    host: str
    port: int
    password: Optional[str]
    db: int
    socket_timeout: float
    socket_connect_timeout: float
    retry_on_timeout: bool
    health_check_interval: int

    @classmethod
    def from_env(cls) -> 'RedisConfig':
        """Create configuration from environment variables."""
        return cls(
            host=os.environ.get('REDIS_HOST', 'localhost'),
            port=int(os.environ.get('REDIS_PORT', 6379)),
            password=os.environ.get('REDIS_PASSWORD'),
            db=int(os.environ.get('REDIS_DB', 0)),
            socket_timeout=float(os.environ.get('REDIS_SOCKET_TIMEOUT', 5.0)),
            socket_connect_timeout=float(os.environ.get('REDIS_CONNECT_TIMEOUT', 5.0)),
            retry_on_timeout=os.environ.get('REDIS_RETRY_ON_TIMEOUT', 'true').lower() == 'true',
            health_check_interval=int(os.environ.get('REDIS_HEALTH_CHECK_INTERVAL', 30)),
        )

    @classmethod
    def from_url(cls, url: str) -> 'RedisConfig':
        """Create configuration from a Redis URL."""
        # Parse redis://[:password@]host[:port][/db]
        from urllib.parse import urlparse
        parsed = urlparse(url)
        return cls(
            host=parsed.hostname or 'localhost',
            port=parsed.port or 6379,
            password=parsed.password,
            db=int(parsed.path.lstrip('/') or 0),
            socket_timeout=5.0,
            socket_connect_timeout=5.0,
            retry_on_timeout=True,
            health_check_interval=30,
        )


class RedisClient:
    """
    Thread-safe singleton Redis client with pub/sub support.

    Provides connection pooling, automatic reconnection, and graceful
    fallback when Redis is unavailable. Used by PatternBroker for
    real-time pattern sharing between swarm agents.

    Usage:
        client = RedisClient.get_instance()
        if client.is_available():
            client.publish('channel', 'message')
    """

    _instance: Optional['RedisClient'] = None
    _lock = threading.Lock()

    def __init__(self, config: Optional[RedisConfig] = None):
        """
        Initialize Redis client.

        Args:
            config: Redis configuration. Uses environment variables if not provided.
        """
        if not REDIS_AVAILABLE:
            logger.warning("redis-py not installed. Pattern sharing will use fallback.")
            self._client = None
            self._pubsub = None
            self._config = None
            self._connected = False
            return

        self._config = config or RedisConfig.from_env()
        self._client: Optional[redis.Redis] = None
        self._pubsub: Optional[redis.client.PubSub] = None
        self._connected = False
        self._subscriptions: dict[str, list[Callable]] = {}
        self._listener_thread: Optional[threading.Thread] = None
        self._stop_listener = threading.Event()

        self._connect()
        atexit.register(self.close)

    def _connect(self) -> bool:
        """
        Establish Redis connection.

        Returns:
            True if connection successful, False otherwise.
        """
        if not REDIS_AVAILABLE or self._config is None:
            return False

        try:
            self._client = redis.Redis(
                host=self._config.host,
                port=self._config.port,
                password=self._config.password,
                db=self._config.db,
                socket_timeout=self._config.socket_timeout,
                socket_connect_timeout=self._config.socket_connect_timeout,
                retry_on_timeout=self._config.retry_on_timeout,
                health_check_interval=self._config.health_check_interval,
                decode_responses=True,
            )
            # Test connection
            self._client.ping()
            self._pubsub = self._client.pubsub(ignore_subscribe_messages=True)
            self._connected = True
            logger.info(f"Redis connected: {self._config.host}:{self._config.port}")
            return True
        except (ConnectionError, TimeoutError) as e:
            logger.warning(f"Redis connection failed: {e}")
            self._client = None
            self._pubsub = None
            self._connected = False
            return False
        except redis.RedisError:
            logger.exception("Redis operation failed")
            self._client = None
            self._pubsub = None
            self._connected = False
            return False
        except Exception:
            logger.exception("Unexpected error in Redis client")
            self._client = None
            self._pubsub = None
            self._connected = False
            return False

    @classmethod
    def get_instance(cls, config: Optional[RedisConfig] = None) -> 'RedisClient':
        """
        Get the singleton Redis client instance.

        Args:
            config: Optional configuration (only used on first call).

        Returns:
            The singleton RedisClient instance.
        """
        with cls._lock:
            if cls._instance is None:
                cls._instance = cls(config)
            return cls._instance

    @classmethod
    def reset_instance(cls) -> None:
        """Reset the singleton instance (for testing)."""
        with cls._lock:
            if cls._instance is not None:
                cls._instance.close()
                cls._instance = None

    def is_available(self) -> bool:
        """
        Check if Redis connection is available.

        Returns:
            True if Redis is connected and responsive.
        """
        if not self._connected or self._client is None:
            return False

        try:
            self._client.ping()
            return True
        except (ConnectionError, TimeoutError):
            self._connected = False
            return False
        except Exception:
            self._connected = False
            return False

    def reconnect(self) -> bool:
        """
        Attempt to reconnect to Redis.

        Returns:
            True if reconnection successful.
        """
        logger.info("Attempting Redis reconnection...")
        return self._connect()

    def publish(self, channel: str, message: str) -> int:
        """
        Publish a message to a channel.

        Args:
            channel: The channel name to publish to.
            message: The message string to publish.

        Returns:
            Number of subscribers that received the message.
            Returns 0 if Redis unavailable.
        """
        if not self.is_available():
            logger.debug(f"Redis unavailable, message not published to {channel}")
            return 0

        try:
            result = self._client.publish(channel, message)  # type: ignore
            logger.debug(f"Published to {channel}: {result} subscribers")
            return result
        except RedisError as e:
            logger.warning(f"Failed to publish to {channel}: {e}")
            self._connected = False
            return 0

    def subscribe(self, channel: str, callback: Optional[Callable[[dict], None]] = None) -> bool:
        """
        Subscribe to a channel.

        Args:
            channel: The channel name to subscribe to.
            callback: Optional callback function for messages.

        Returns:
            True if subscription successful.
        """
        if not self.is_available() or self._pubsub is None:
            logger.debug(f"Redis unavailable, cannot subscribe to {channel}")
            return False

        try:
            self._pubsub.subscribe(channel)
            if callback:
                if channel not in self._subscriptions:
                    self._subscriptions[channel] = []
                self._subscriptions[channel].append(callback)
            logger.debug(f"Subscribed to {channel}")
            return True
        except RedisError as e:
            logger.warning(f"Failed to subscribe to {channel}: {e}")
            return False

    def unsubscribe(self, channel: str) -> bool:
        """
        Unsubscribe from a channel.

        Args:
            channel: The channel name to unsubscribe from.

        Returns:
            True if unsubscription successful.
        """
        if self._pubsub is None:
            return False

        try:
            self._pubsub.unsubscribe(channel)
            if channel in self._subscriptions:
                del self._subscriptions[channel]
            logger.debug(f"Unsubscribed from {channel}")
            return True
        except RedisError as e:
            logger.warning(f"Failed to unsubscribe from {channel}: {e}")
            return False

    def get_message(self, timeout: float = 1.0) -> Optional[dict]:
        """
        Get the next message from subscribed channels.

        Args:
            timeout: Time to wait for a message in seconds.

        Returns:
            Message dict with 'type', 'channel', 'data' keys, or None.
        """
        if self._pubsub is None:
            return None

        try:
            message = self._pubsub.get_message(timeout=timeout)
            if message and message.get('type') == 'message':
                # Invoke callbacks
                channel = message.get('channel')
                if channel in self._subscriptions:
                    for callback in self._subscriptions[channel]:
                        try:
                            callback(message)
                        except Exception as e:
                            logger.error(f"Callback error for {channel}: {e}")
            return message
        except RedisError as e:
            logger.warning(f"Error getting message: {e}")
            self._connected = False
            return None

    def start_listener(self) -> bool:
        """
        Start a background thread to listen for messages.

        Returns:
            True if listener started successfully.
        """
        if self._listener_thread is not None and self._listener_thread.is_alive():
            return True

        if self._pubsub is None:
            return False

        self._stop_listener.clear()
        self._listener_thread = threading.Thread(
            target=self._listen_loop,
            daemon=True,
            name="redis-listener"
        )
        self._listener_thread.start()
        logger.info("Redis listener thread started")
        return True

    def stop_listener(self) -> None:
        """Stop the background listener thread."""
        self._stop_listener.set()
        if self._listener_thread is not None:
            self._listener_thread.join(timeout=2.0)
            self._listener_thread = None
        logger.info("Redis listener thread stopped")

    def _listen_loop(self) -> None:
        """Background loop to listen for pub/sub messages."""
        while not self._stop_listener.is_set():
            try:
                self.get_message(timeout=0.5)
            except Exception as e:
                logger.error(f"Listener error: {e}")
                if not self.is_available():
                    # Try to reconnect
                    if not self.reconnect():
                        # Wait before retrying
                        self._stop_listener.wait(5.0)

    def set(self, key: str, value: str, ex: Optional[int] = None) -> bool:
        """
        Set a key-value pair.

        Args:
            key: The key name.
            value: The value to store.
            ex: Optional expiration time in seconds.

        Returns:
            True if successful.
        """
        if not self.is_available():
            return False

        try:
            self._client.set(key, value, ex=ex)  # type: ignore
            return True
        except RedisError as e:
            logger.warning(f"Failed to set {key}: {e}")
            return False

    def get(self, key: str) -> Optional[str]:
        """
        Get a value by key.

        Args:
            key: The key name.

        Returns:
            The value, or None if not found or unavailable.
        """
        if not self.is_available():
            return None

        try:
            return self._client.get(key)  # type: ignore
        except RedisError as e:
            logger.warning(f"Failed to get {key}: {e}")
            return None

    def lpush(self, key: str, *values: str) -> int:
        """
        Push values to a list.

        Args:
            key: The list key.
            values: Values to push.

        Returns:
            Length of list after push, or 0 if failed.
        """
        if not self.is_available():
            return 0

        try:
            return self._client.lpush(key, *values)  # type: ignore
        except RedisError as e:
            logger.warning(f"Failed to lpush to {key}: {e}")
            return 0

    def lrange(self, key: str, start: int, end: int) -> list:
        """
        Get a range of values from a list.

        Args:
            key: The list key.
            start: Start index.
            end: End index (-1 for all).

        Returns:
            List of values.
        """
        if not self.is_available():
            return []

        try:
            return self._client.lrange(key, start, end)  # type: ignore
        except RedisError as e:
            logger.warning(f"Failed to lrange from {key}: {e}")
            return []

    def expire(self, key: str, seconds: int) -> bool:
        """
        Set expiration on a key.

        Args:
            key: The key name.
            seconds: Expiration time in seconds.

        Returns:
            True if successful.
        """
        if not self.is_available():
            return False

        try:
            return bool(self._client.expire(key, seconds))  # type: ignore
        except RedisError as e:
            logger.warning(f"Failed to expire {key}: {e}")
            return False

    def delete(self, *keys: str) -> int:
        """
        Delete one or more keys.

        Args:
            keys: Keys to delete.

        Returns:
            Number of keys deleted.
        """
        if not self.is_available():
            return 0

        try:
            return self._client.delete(*keys)  # type: ignore
        except RedisError as e:
            logger.warning(f"Failed to delete keys: {e}")
            return 0

    def close(self) -> None:
        """Close the Redis connection."""
        self.stop_listener()

        if self._pubsub is not None:
            try:
                self._pubsub.close()
            except Exception:
                pass
            self._pubsub = None

        if self._client is not None:
            try:
                self._client.close()
            except Exception:
                pass
            self._client = None

        self._connected = False
        logger.info("Redis connection closed")

    def __enter__(self) -> 'RedisClient':
        return self

    def __exit__(self, exc_type, exc_val, exc_tb) -> None:
        self.close()


# Convenience function for quick availability check
def redis_available() -> bool:
    """Check if Redis is available without creating a persistent connection."""
    if not REDIS_AVAILABLE:
        return False

    config = RedisConfig.from_env()
    try:
        client = redis.Redis(
            host=config.host,
            port=config.port,
            password=config.password,
            socket_timeout=2.0,
            socket_connect_timeout=2.0,
        )
        client.ping()
        client.close()
        return True
    except Exception:
        return False
