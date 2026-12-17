"""Restore the training portion of a v2 export into an isolated account."""

from __future__ import annotations

from datetime import UTC, datetime
from typing import Literal

from pydantic import Field
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import ConflictError, ValidationError
from app.models.exercise import Exercise
from app.models.program import WorkoutProgram
from app.models.user import User
from app.models.workout import WorkoutSession
from app.schemas.common import APIModel
from app.schemas.exercise import ExerciseCreate
from app.schemas.program import ProgramCreate, WorkoutDayCreate
from app.schemas.workout import SessionExerciseWrite, SessionFinishRequest, SessionStartRequest
from app.services import exercise_service, program_service, workout_service


class BackupExercise(ExerciseCreate):
    id: str
    is_deleted: bool
    deleted_at: datetime | None = None


class CatalogueExercise(APIModel):
    id: str
    slug: str


class BackupDay(WorkoutDayCreate):
    id: str


class BackupProgram(ProgramCreate):
    id: str
    is_deleted: bool
    days: list[BackupDay] = Field(max_length=30)


class BackupWorkout(SessionFinishRequest):
    id: str
    is_deleted: bool
    status: Literal["in_progress", "completed", "abandoned"]
    program_id: str | None
    day_id: str | None
    name: str = Field(min_length=1, max_length=160)
    name_ar: str | None = Field(None, max_length=160)
    started_at: datetime
    exercises: list[SessionExerciseWrite] = Field(max_length=150)


class BackupAccount(APIModel):
    locale: Literal["ar", "en"]


class TrainingBackup(APIModel):
    export_version: Literal[2]
    account: BackupAccount
    custom_exercises: list[BackupExercise] = Field(max_length=2000)
    exercise_catalogue: list[CatalogueExercise] = Field(max_length=5000)
    programs: list[BackupProgram] = Field(max_length=500)
    workout_sessions: list[BackupWorkout] = Field(max_length=5000)


async def restore(db: AsyncSession, user: User, backup: TrainingBackup) -> dict[str, int]:
    # Serialize imports for the same destination on PostgreSQL.
    await db.execute(select(User.id).where(User.id == user.id).with_for_update())
    for model, owner in (
        (Exercise, Exercise.created_by_id),
        (WorkoutProgram, WorkoutProgram.user_id),
        (WorkoutSession, WorkoutSession.user_id),
    ):
        if await db.scalar(select(model.id).where(owner == user.id).limit(1)):
            raise ConflictError("Restore training data into an account with no training records.")

    exercises: dict[str, str] = {}
    catalogue = {item.slug: item.id for item in backup.exercise_catalogue}
    deleted_catalogue_exercises: list[Exercise] = []
    if catalogue:
        public = await db.scalars(
            select(Exercise).where(
                Exercise.slug.in_(catalogue),
                Exercise.is_public.is_(True),
            )
        )
        for exercise in public:
            exercises[catalogue[exercise.slug]] = str(exercise.id)
            if exercise.is_deleted:
                # Temporarily expose the row inside this transaction so the
                # normal program/workout validators can retain historical
                # references. It is hidden again before the transaction commits.
                deleted_catalogue_exercises.append(exercise)
                exercise.is_deleted = False
        await db.flush()

    total_custom = 0
    deleted_custom_exercises: list[tuple[Exercise, datetime | None]] = []
    for source in backup.custom_exercises:
        # Clone deleted custom exercises too: old programs and workouts still
        # reference them. They are hidden again after all records are restored.
        restored = await exercise_service.create(db, source, user=user, commit=False)
        exercises[source.id] = str(restored.id)
        if source.is_deleted:
            deleted_custom_exercises.append((restored, source.deleted_at))
        total_custom += 1

    def exercise_id(source_id: str) -> str:
        if source_id not in exercises:
            raise ValidationError(
                "A training record references an exercise missing from the backup."
            )
        return exercises[source_id]

    programs: dict[str, str] = {}
    days: dict[str, str] = {}
    for source in backup.programs:
        if source.is_deleted:
            continue
        day_data = [
            day.model_copy(
                update={
                    "exercises": [
                        item.model_copy(update={"exercise_id": exercise_id(item.exercise_id)})
                        for item in day.exercises
                    ]
                }
            )
            for day in source.days
        ]
        restored = await program_service.create(
            db, user, source.model_copy(update={"days": day_data}), commit=False
        )
        programs[source.id] = str(restored.id)
        days.update(
            {old.id: str(new.id) for old, new in zip(source.days, restored.days, strict=True)}
        )

    total_workouts = 0
    for source in backup.workout_sessions:
        if source.is_deleted or source.status != "completed":
            continue
        started, _ = await workout_service.start(
            db,
            user,
            SessionStartRequest(
                program_id=programs.get(source.program_id or ""),
                day_id=days.get(source.day_id or ""),
                name=source.name,
                name_ar=source.name_ar,
                started_at=source.started_at,
            ),
            commit=False,
        )
        snapshot = [
            item.model_copy(update={"exercise_id": exercise_id(item.exercise_id)})
            for item in source.exercises
        ]
        finish = SessionFinishRequest(
            completed_at=source.completed_at,
            duration_seconds=source.duration_seconds,
            notes=source.notes,
            perceived_effort=source.perceived_effort,
            exercises=snapshot,
        )
        await workout_service.finish(db, started.id, user, finish, commit=False)
        total_workouts += 1

    # Preserve soft-deletion state after validators have resolved every
    # historical program and workout reference.
    for exercise in deleted_catalogue_exercises:
        exercise.is_deleted = True
    for exercise, deleted_at in deleted_custom_exercises:
        exercise.is_deleted = True
        exercise.deleted_at = deleted_at or datetime.now(UTC)

    user.locale = backup.account.locale
    await db.commit()
    return {"workouts": total_workouts, "programs": len(programs), "custom_exercises": total_custom}
