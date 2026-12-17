"""Offline sync: idempotent push of queued client mutations, and delta pull.

Every queued mutation carries a ``client_uuid`` generated on the device. That
id is the idempotency key: applying the same operation twice returns the first
result instead of creating a duplicate row, which is what makes a flaky mobile
connection safe to retry.
"""

from __future__ import annotations

import hashlib
import json
from datetime import UTC, datetime
from typing import Any

from pydantic import ValidationError as SchemaError
from sqlalchemy import select
from sqlalchemy.dialects.postgresql import insert as postgres_insert
from sqlalchemy.dialects.sqlite import insert as sqlite_insert
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError, ConflictError
from app.core.logging import get_logger
from app.db.types import normalize_datetime_param
from app.models.body import BodyMeasurement, BodyWeight
from app.models.habit import HabitLog
from app.models.nutrition import Meal, WaterLog
from app.models.sync import SyncOperation
from app.models.user import User
from app.models.workout import WorkoutSession
from app.schemas.body import BodyWeightWrite, MeasurementWrite
from app.schemas.habit import HabitLogWrite
from app.schemas.nutrition import MealCreate, WaterLogWrite
from app.schemas.sync import SyncOperationIn, SyncPushRequest
from app.schemas.workout import (
    SessionExerciseWrite,
    SessionFinishRequest,
    SessionStartRequest,
    SetWrite,
)
from app.services import body_service, habit_service, nutrition_service, workout_service

logger = get_logger(__name__)

#: Cap on rows returned per entity in a single pull.
PULL_LIMIT = 500


async def _already_applied(db: AsyncSession, user: User, client_uuid: str) -> SyncOperation | None:
    return await db.scalar(
        select(SyncOperation).where(
            SyncOperation.user_id == user.id, SyncOperation.client_uuid == client_uuid
        )
    )


async def _apply(
    db: AsyncSession, user: User, operation: SyncOperationIn
) -> tuple[str, str | None]:
    """Apply one operation, returning ``(status, server_id)``."""
    payload = dict(operation.payload)
    payload.setdefault("client_uuid", operation.client_uuid)

    if operation.entity == "workout_session":
        return await _apply_workout_session(db, user, payload)

    if operation.entity == "body_weight":
        entry = await body_service.record_weight(db, user, BodyWeightWrite(**payload), commit=False)
        return "applied", str(entry.id)

    if operation.entity == "body_measurement":
        entry = await body_service.record_measurement(
            db, user, MeasurementWrite(**payload), commit=False
        )
        return "applied", str(entry.id)

    if operation.entity == "meal":
        meal = await nutrition_service.create_meal(db, user, MealCreate(**payload), commit=False)
        return "applied", str(meal.id)

    if operation.entity == "water_log":
        await nutrition_service.log_water(db, user, WaterLogWrite(**payload), commit=False)
        return "applied", None

    if operation.entity == "habit_log":
        habit_id = payload.pop("habit_id", None)
        if not habit_id:
            raise AppError("A habit log needs a habit_id.", code="missing_habit_id")
        import uuid as _uuid

        _, entry = await habit_service.log(
            db, user, _uuid.UUID(str(habit_id)), HabitLogWrite(**payload), commit=False
        )
        return "applied", str(entry.id)

    raise AppError(f"Unsupported entity: {operation.entity}", code="unsupported_entity")


async def _apply_workout_session(
    db: AsyncSession, user: User, payload: dict[str, Any]
) -> tuple[str, str | None]:
    """Create-or-finish a session recorded offline.

    The device sends the full session (exercises + sets) once it is finished, so
    the server starts it and immediately applies the finish in one step.
    """
    exercises = payload.pop("exercises", None)
    finished = payload.pop("finished", True)
    completed_at = payload.pop("completed_at", None)
    duration_seconds = payload.pop("duration_seconds", None)
    notes = payload.pop("notes", None)
    perceived_effort = payload.pop("perceived_effort", None)

    start_payload = {
        key: payload[key]
        for key in ("program_id", "day_id", "name", "name_ar", "started_at", "client_uuid")
        if key in payload
    }
    finish = (
        SessionFinishRequest(
            completed_at=completed_at,
            duration_seconds=duration_seconds,
            notes=notes,
            perceived_effort=perceived_effort,
            exercises=exercises,
        )
        if finished
        else None
    )
    session, created = await workout_service.start(
        db, user, SessionStartRequest(**start_payload), commit=False
    )
    if session.is_deleted or session.status == "abandoned":
        raise ConflictError("This workout was discarded on the server.")
    if finish is None:
        return ("applied" if created else "duplicate"), str(session.id)
    if session.status == "completed":
        if finish.exercises is not None and finish.exercises != _exercise_snapshot(session):
            raise ConflictError("This workout was already finished with different sets.")
        if any(
            incoming is not None and incoming != stored
            for incoming, stored in (
                (finish.notes, session.notes),
                (finish.perceived_effort, session.perceived_effort),
                (finish.duration_seconds, session.duration_seconds),
            )
        ):
            raise ConflictError("This workout was already finished with different details.")
        return "duplicate", str(session.id)

    await workout_service.finish(db, session.id, user, finish, commit=False)
    return "applied", str(session.id)


def _exercise_snapshot(session: WorkoutSession) -> list[SessionExerciseWrite]:
    return [
        SessionExerciseWrite(
            exercise_id=str(item.exercise_id),
            position=item.position,
            tracking_type=item.tracking_type,
            rest_seconds=item.rest_seconds,
            notes=item.notes,
            superset_group=item.superset_group,
            target_snapshot=item.target_snapshot,
            sets=[SetWrite.model_validate(logged, from_attributes=True) for logged in item.sets],
        )
        for item in session.exercises
    ]


def _fingerprint(operation: SyncOperationIn) -> str:
    body = [operation.entity, operation.operation, operation.payload]
    return hashlib.sha256(json.dumps(body, sort_keys=True).encode()).hexdigest()


async def _claim_operation(
    db: AsyncSession, user: User, operation: SyncOperationIn, fingerprint: str
) -> SyncOperation | None:
    # A concurrent retry waits on the unique key. The claim and the mutation
    # share a transaction, so a failed operation releases its claim as well.
    insert = sqlite_insert if db.get_bind().dialect.name == "sqlite" else postgres_insert
    return await db.scalar(
        insert(SyncOperation)
        .values(
            user_id=user.id,
            client_uuid=operation.client_uuid,
            entity_type=operation.entity,
            operation=operation.operation,
            result={"fingerprint": fingerprint},
        )
        .on_conflict_do_nothing(index_elements=["user_id", "client_uuid"])
        .returning(SyncOperation)
    )


async def push(db: AsyncSession, user: User, request: SyncPushRequest) -> dict[str, Any]:
    results: list[dict[str, Any]] = []

    for operation in request.operations:
        server_id = message = None
        try:
            fingerprint = _fingerprint(operation)
            receipt = await _claim_operation(db, user, operation, fingerprint)
            if receipt is None:
                existing = await _already_applied(db, user, operation.client_uuid)
                assert existing is not None
                if (
                    existing.entity_type != operation.entity
                    or existing.operation != operation.operation
                    or existing.result.get("fingerprint", fingerprint) != fingerprint
                ):
                    raise ConflictError(
                        "This operation ID was already used for a different change."
                    )
                status, server_id = "duplicate", existing.server_id
            else:
                status, server_id = await _apply(db, user, operation)
                receipt.status = status
                receipt.server_id = server_id
            await db.commit()
        except Exception as error:
            await db.rollback()
            # Rollback expires the caller as well as the failed mutation.
            await db.refresh(user, ["id", "profile"])
            if isinstance(error, AppError):
                status = "conflict" if isinstance(error, ConflictError) else "failed"
                message = error.message
            elif isinstance(error, (SchemaError, ValueError)):
                status, message = "failed", "Some of the queued values aren't valid."
            else:
                # Driver and validation exceptions can contain private inputs.
                status, message = "failed", "We couldn't sync this change. It will be retried."
                logger.warning(
                    "sync.operation_error", entity=operation.entity, error_type=type(error).__name__
                )
            server_id = None

        results.append(
            {
                "client_uuid": operation.client_uuid,
                "entity": operation.entity,
                "status": status,
                "server_id": server_id,
                "message": message,
            }
        )

    return {
        "results": results,
        "applied": sum(result["status"] == "applied" for result in results),
        "duplicates": sum(result["status"] == "duplicate" for result in results),
        "failed": sum(result["status"] in {"failed", "conflict"} for result in results),
        "server_time": datetime.now(UTC),
    }


def _rows(model: Any, instances: list[Any]) -> list[dict[str, Any]]:
    import datetime as _dt
    import uuid as _uuid

    def value(item: Any) -> Any:
        if isinstance(item, _uuid.UUID):
            return str(item)
        if isinstance(item, _dt.datetime | _dt.date):
            return item.isoformat()
        return item

    return [
        {column.key: value(getattr(row, column.key)) for column in model.__table__.columns}
        for row in instances
    ]


async def pull(db: AsyncSession, user: User, *, since: datetime | None) -> dict[str, Any]:
    """Everything that changed server-side since ``since``."""

    cutoff = normalize_datetime_param(db, since)

    async def changed(model: Any) -> list[Any]:
        stmt = select(model).where(model.user_id == user.id)
        if cutoff is not None:
            stmt = stmt.where(model.updated_at > cutoff)
        return list(await db.scalars(stmt.order_by(model.updated_at).limit(PULL_LIMIT)))

    sessions = await changed(WorkoutSession)
    weights = await changed(BodyWeight)
    measurements = await changed(BodyMeasurement)
    meals = await changed(Meal)
    water = await changed(WaterLog)
    habit_logs = await changed(HabitLog)

    has_more = any(
        len(rows) >= PULL_LIMIT
        for rows in (sessions, weights, measurements, meals, water, habit_logs)
    )

    return {
        "since": since,
        "server_time": datetime.now(UTC),
        "workout_sessions": _rows(WorkoutSession, sessions),
        "body_weights": _rows(BodyWeight, weights),
        "body_measurements": _rows(BodyMeasurement, measurements),
        "meals": _rows(Meal, meals),
        "water_logs": _rows(WaterLog, water),
        "habit_logs": _rows(HabitLog, habit_logs),
        "has_more": has_more,
    }
