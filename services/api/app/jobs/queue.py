"""Job enqueuing.

The API never does expensive work inline; it enqueues a job here. If Redis is
unavailable the enqueue is logged and skipped rather than failing the request —
these are all best-effort background tasks.
"""

from __future__ import annotations

from typing import Any

from arq.connections import RedisSettings, create_pool
from arq.constants import default_queue_name
from redis.exceptions import RedisError

from app.core.config import settings
from app.core.logging import get_logger
from app.core.redis import get_redis

logger = get_logger(__name__)
WORKER_HEARTBEAT_KEY = f"{default_queue_name}:fittrack:heartbeat"


def redis_settings() -> RedisSettings:
    return RedisSettings.from_dsn(settings.REDIS_URL)


async def enqueue(job_name: str, *args: Any, **kwargs: Any) -> str | None:
    """Queue a job. Returns the job id, or ``None`` when the queue is down."""
    try:
        pool = await create_pool(redis_settings())
        job = await pool.enqueue_job(job_name, *args, **kwargs)
        await pool.aclose()
    except Exception:
        logger.warning("jobs.enqueue_failed", job=job_name)
        return None
    return job.job_id if job else None


async def worker_health(redis_state: str) -> tuple[str, int | None]:
    """Return heartbeat state and queue entries, without reading any job payloads."""
    if redis_state != "ok":
        return "unknown", None
    try:
        async with get_redis().pipeline(transaction=False) as pipe:
            heartbeat, queued = (
                await pipe.exists(WORKER_HEARTBEAT_KEY).zcard(default_queue_name).execute()
            )
    except (RedisError, OSError):
        return "unknown", None
    return ("ok" if heartbeat else "unavailable"), queued
