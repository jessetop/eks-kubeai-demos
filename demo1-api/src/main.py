"""Demo 1 API — FastAPI message board backed by Postgres.

Endpoints:
    GET  /api/messages  — return all rows from the messages table
    POST /api/messages  — insert a row, return the persisted row (201)
    GET  /api/healthz   — SELECT 1 against Postgres (readiness/liveness probe)

A background asyncio task additionally pings Postgres every 15 seconds and
logs the result, independently of user requests (design AC 2.6).

The `messages` table is created by the Postgres init script
(manifests/demo1/postgres/configmap-init.yaml), not by this API.
"""

from __future__ import annotations

import asyncio
import logging
import os
from contextlib import asynccontextmanager
from datetime import datetime
from typing import AsyncIterator

import asyncpg
from fastapi import FastAPI, HTTPException, Response, status
from pydantic import BaseModel, Field

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(name)s %(message)s",
)
logger = logging.getLogger("demo1-api")

DATABASE_URL: str = os.environ.get("DATABASE_URL", "")
DB_HEALTH_INTERVAL_SECONDS: float = 15.0
POOL_MIN_SIZE = 1
POOL_MAX_SIZE = 5


class MessageIn(BaseModel):
    """Request body for POST /api/messages."""

    body: str = Field(..., min_length=1, max_length=4096)


class Message(BaseModel):
    """A persisted message row."""

    id: int
    body: str
    created_at: datetime


class _PoolHolder:
    """Lazily-created asyncpg pool.

    Created on first use rather than at startup so the API pod does not
    CrashLoop while Postgres is still initialising — instead the readiness
    probe (/api/healthz) stays failing until the datastore is reachable.
    """

    def __init__(self) -> None:
        self._pool: asyncpg.Pool | None = None
        self._lock = asyncio.Lock()

    async def get(self) -> asyncpg.Pool:
        if self._pool is None:
            async with self._lock:
                if self._pool is None:
                    if not DATABASE_URL:
                        raise RuntimeError("DATABASE_URL environment variable is not set")
                    self._pool = await asyncpg.create_pool(
                        dsn=DATABASE_URL,
                        min_size=POOL_MIN_SIZE,
                        max_size=POOL_MAX_SIZE,
                        command_timeout=10,
                    )
                    logger.info("asyncpg pool created (min=%d max=%d)", POOL_MIN_SIZE, POOL_MAX_SIZE)
        return self._pool

    async def close(self) -> None:
        if self._pool is not None:
            await self._pool.close()
            self._pool = None
            logger.info("asyncpg pool closed")


pool_holder = _PoolHolder()


async def _db_health_loop() -> None:
    """Ping Postgres every 15 s and log the result (design AC 2.6)."""
    while True:
        try:
            pool = await pool_holder.get()
            await pool.fetchval("SELECT 1")
            logger.info("datastore health check: ok")
        except asyncio.CancelledError:
            raise
        except Exception as exc:  # noqa: BLE001 — log every failure mode, keep looping
            logger.error("datastore health check: FAILED: %s", exc)
        await asyncio.sleep(DB_HEALTH_INTERVAL_SECONDS)


@asynccontextmanager
async def lifespan(_: FastAPI) -> AsyncIterator[None]:
    health_task = asyncio.create_task(_db_health_loop(), name="db-health-loop")
    logger.info("background datastore health task started (interval=%ss)", DB_HEALTH_INTERVAL_SECONDS)
    try:
        yield
    finally:
        health_task.cancel()
        try:
            await health_task
        except asyncio.CancelledError:
            pass
        await pool_holder.close()


app = FastAPI(title="demo1-api", version="1.0.0", lifespan=lifespan)


@app.get("/api/healthz")
async def healthz(response: Response) -> dict[str, str]:
    """Readiness/liveness probe: a Ready API implies Postgres is reachable."""
    try:
        pool = await pool_holder.get()
        await pool.fetchval("SELECT 1")
    except Exception as exc:  # noqa: BLE001
        logger.warning("healthz: datastore unreachable: %s", exc)
        response.status_code = status.HTTP_503_SERVICE_UNAVAILABLE
        return {"status": "unavailable", "detail": str(exc)}
    return {"status": "ok"}


@app.get("/api/messages", response_model=list[Message])
async def list_messages() -> list[Message]:
    """Return all rows from the messages table (newest first)."""
    try:
        pool = await pool_holder.get()
        rows = await pool.fetch(
            "SELECT id, body, created_at FROM messages ORDER BY id DESC"
        )
    except Exception as exc:  # noqa: BLE001
        logger.error("GET /api/messages failed: %s", exc)
        raise HTTPException(status_code=503, detail="datastore unavailable") from exc
    return [Message(id=r["id"], body=r["body"], created_at=r["created_at"]) for r in rows]


@app.post("/api/messages", response_model=Message, status_code=status.HTTP_201_CREATED)
async def create_message(message: MessageIn) -> Message:
    """Insert a message and return the persisted row as read back from Postgres."""
    try:
        pool = await pool_holder.get()
        row = await pool.fetchrow(
            "INSERT INTO messages (body) VALUES ($1) RETURNING id, body, created_at",
            message.body,
        )
    except Exception as exc:  # noqa: BLE001
        logger.error("POST /api/messages failed: %s", exc)
        raise HTTPException(status_code=503, detail="datastore unavailable") from exc
    if row is None:  # defensive: RETURNING always yields a row on success
        raise HTTPException(status_code=500, detail="insert returned no row")
    logger.info("persisted message id=%d", row["id"])
    return Message(id=row["id"], body=row["body"], created_at=row["created_at"])
