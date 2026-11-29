"""Persist the Arabic name snapshot for bilingual workouts."""

import sqlalchemy as sa

from alembic import op

revision = "0002_workout_name_ar"
down_revision = "0001_initial"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.add_column("workout_sessions", sa.Column("name_ar", sa.String(length=160)))


def downgrade() -> None:
    op.drop_column("workout_sessions", "name_ar")
