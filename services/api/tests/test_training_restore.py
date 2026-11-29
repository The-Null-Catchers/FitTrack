"""Portable workout history and account isolation."""

from datetime import UTC, datetime

from tests.conftest import _login, _make_user


async def test_training_export_restores_nested_data_atomically(
    client, db, auth_headers, seeded_library, admin_headers
):
    dest = await _make_user(
        db, email="training-restore@example.com", full_name="Restore Destination"
    )
    headers = {"Authorization": f"Bearer {await _login(client, dest.email)}"}
    exercise = await client.post(
        "/api/v1/exercises",
        json={
            "name": "Synthetic bench variation",
            "name_ar": "تمرين ضغط تجريبي",
            "muscle_group": "chest",
            "equipment": "barbell",
        },
        headers=auth_headers,
    )
    assert exercise.status_code == 201, exercise.text
    exercise_id = exercise.json()["id"]
    program = await client.post(
        "/api/v1/programs",
        json={
            "name": "خطة تجريبية",
            "days": [{"name": "Day A", "exercises": [{"exercise_id": exercise_id}]}],
        },
        headers=auth_headers,
    )
    assert program.status_code == 201, program.text
    program_data = program.json()

    response = await client.post(
        "/api/v1/sync/push",
        json={
            "operations": [
                {
                    "entity": "workout_session",
                    "client_uuid": "portable-workout-0001",
                    "payload": {
                        "program_id": program_data["id"],
                        "day_id": program_data["days"][0]["id"],
                        "name": "Day A",
                        "name_ar": "اليوم أ",
                        "started_at": datetime.now(UTC).isoformat(),
                        "exercises": [
                            {
                                "exercise_id": exercise_id,
                                "sets": [
                                    {
                                        "set_number": 1,
                                        "is_completed": True,
                                        "weight_kg": 50,
                                        "reps": 5,
                                    },
                                    {
                                        "set_number": 2,
                                        "is_completed": True,
                                        "weight_kg": 42.5,
                                        "reps": 8,
                                    },
                                ],
                            }
                        ],
                    },
                }
            ]
        },
        headers=auth_headers,
    )
    assert response.json()["applied"] == 1, response.text
    await client.patch("/api/v1/profile", json={"locale": "ar"}, headers=auth_headers)
    exported = await client.get("/api/v1/profile/export", headers=auth_headers)
    backup = exported.json()
    assert exported.headers["cache-control"] == "private, no-store"
    assert backup["export_version"] == 2
    assert len(backup["workout_sessions"][0]["exercises"][0]["sets"]) == 2
    assert "password_hash" not in exported.text
    assert "refresh_token" not in exported.text
    assert "storage_key" not in exported.text

    incomplete = await client.post("/api/v1/profile/restore-training", json={}, headers=headers)
    assert incomplete.status_code == 422
    movement = backup["workout_sessions"][0]["exercises"][0]
    movement["exercise_id"] = "missing-from-backup"
    invalid = await client.post("/api/v1/profile/restore-training", json=backup, headers=headers)
    assert invalid.status_code == 422, invalid.text
    untouched = (await client.get("/api/v1/profile/export", headers=headers)).json()
    for key in ("workout_sessions", "programs", "custom_exercises"):
        assert untouched[key] == []
    assert untouched["account"]["locale"] == "en"

    movement["exercise_id"] = exercise_id
    imported = await client.post("/api/v1/profile/restore-training", json=backup, headers=headers)
    assert imported.status_code == 200, imported.text
    assert imported.json() == {"workouts": 1, "programs": 1, "custom_exercises": 1}
    restored = (await client.get("/api/v1/profile/export", headers=headers)).json()
    session = restored["workout_sessions"][0]
    assert session["id"] != backup["workout_sessions"][0]["id"]
    assert session["name_ar"] == "اليوم أ"
    assert session["total_sets"] == 2
    assert session["total_volume_kg"] == 590
    assert restored["account"]["locale"] == "ar"
    assert restored["account"]["email"] == dest.email
    assert restored["programs"][0]["name"] == "خطة تجريبية"
    custom = restored["custom_exercises"][0]
    assert custom["id"] != exercise_id
    assert custom["name_ar"] == "تمرين ضغط تجريبي"
    assert session["exercises"][0]["exercise_id"] == custom["id"]
    assert restored["programs"][0]["days"][0]["exercises"][0]["exercise_id"] == custom["id"]

    replay = await client.post("/api/v1/profile/restore-training", json=backup, headers=headers)
    assert replay.status_code == 409
    foreign = await client.get(f"/api/v1/workout-sessions/{session['id']}", headers=admin_headers)
    assert foreign.status_code == 403

async def test_restore_preserves_soft_deleted_exercises_used_by_history(
    client, db, auth_headers, admin_headers, seeded_library
):
    """Deleted movements stay hidden but remain attached to old training data."""
    dest = await _make_user(
        db, email="deleted-restore@example.com", full_name="Deleted Restore Destination"
    )
    destination_headers = {
        "Authorization": f"Bearer {await _login(client, dest.email)}"
    }

    public_response = await client.get(
        "/api/v1/exercises",
        params={"q": "Barbell Bench Press", "per_page": 10},
        headers=auth_headers,
    )
    assert public_response.status_code == 200, public_response.text
    public_exercise = next(
        item for item in public_response.json()["items"]
        if item["name"] == "Barbell Bench Press"
    )
    public_exercise_id = public_exercise["id"]

    custom_name = "Deleted Historical Custom Movement"
    custom_response = await client.post(
        "/api/v1/exercises",
        json={
            "name": custom_name,
            "name_ar": "حركة مخصصة محذوفة",
            "muscle_group": "chest",
            "equipment": "barbell",
        },
        headers=auth_headers,
    )
    assert custom_response.status_code == 201, custom_response.text
    custom_exercise_id = custom_response.json()["id"]

    program_response = await client.post(
        "/api/v1/programs",
        json={
            "name": "Deleted movement history plan",
            "days": [
                {
                    "name": "Day A",
                    "exercises": [
                        {"exercise_id": custom_exercise_id},
                        {"exercise_id": public_exercise_id},
                    ],
                }
            ],
        },
        headers=auth_headers,
    )
    assert program_response.status_code == 201, program_response.text
    program = program_response.json()
    started_at = datetime.now(UTC).isoformat()

    sync_response = await client.post(
        "/api/v1/sync/push",
        json={
            "operations": [
                {
                    "entity": "workout_session",
                    "client_uuid": "deleted-exercises-workout-0001",
                    "payload": {
                        "program_id": program["id"],
                        "day_id": program["days"][0]["id"],
                        "name": "Day A",
                        "started_at": started_at,
                        "exercises": [
                            {
                                "exercise_id": custom_exercise_id,
                                "position": 0,
                                "sets": [
                                    {
                                        "set_number": 1,
                                        "weight_kg": 40,
                                        "reps": 8,
                                        "is_completed": True,
                                    }
                                ],
                            },
                            {
                                "exercise_id": public_exercise_id,
                                "position": 1,
                                "sets": [
                                    {
                                        "set_number": 1,
                                        "weight_kg": 45,
                                        "reps": 6,
                                        "is_completed": True,
                                    }
                                ],
                            },
                        ],
                    },
                }
            ]
        },
        headers=auth_headers,
    )
    assert sync_response.status_code == 200, sync_response.text
    assert sync_response.json()["applied"] == 1

    deleted_custom = await client.delete(
        f"/api/v1/exercises/{custom_exercise_id}", headers=auth_headers
    )
    assert deleted_custom.status_code == 204
    deleted_public = await client.delete(
        f"/api/v1/exercises/{public_exercise_id}", headers=admin_headers
    )
    assert deleted_public.status_code == 204

    exported = await client.get("/api/v1/profile/export", headers=auth_headers)
    backup = exported.json()
    source_custom = next(
        item for item in backup["custom_exercises"] if item["id"] == custom_exercise_id
    )
    assert source_custom["is_deleted"] is True
    assert source_custom["deleted_at"] is not None
    assert any(
        item["id"] == public_exercise_id for item in backup["exercise_catalogue"]
    )

    imported = await client.post(
        "/api/v1/profile/restore-training",
        json=backup,
        headers=destination_headers,
    )
    assert imported.status_code == 200, imported.text
    assert imported.json() == {"workouts": 1, "programs": 1, "custom_exercises": 1}

    restored = (await client.get(
        "/api/v1/profile/export", headers=destination_headers
    )).json()
    restored_custom = next(
        item for item in restored["custom_exercises"]
        if item["name"] == custom_name
    )
    assert restored_custom["id"] != custom_exercise_id
    assert restored_custom["is_deleted"] is True
    assert restored_custom["deleted_at"] == source_custom["deleted_at"]

    restored_catalogue_ids = {
        item["id"] for item in restored["exercise_catalogue"]
    }
    assert public_exercise_id in restored_catalogue_ids

    restored_program_ids = {
        item["exercise_id"]
        for day in restored["programs"][0]["days"]
        for item in day["exercises"]
    }
    restored_workout_ids = {
        item["exercise_id"]
        for item in restored["workout_sessions"][0]["exercises"]
    }
    assert {restored_custom["id"], public_exercise_id} <= restored_program_ids
    assert {restored_custom["id"], public_exercise_id} <= restored_workout_ids

    hidden_custom = await client.get(
        "/api/v1/exercises",
        params={"q": custom_name, "per_page": 10},
        headers=destination_headers,
    )
    assert restored_custom["id"] not in {
        item["id"] for item in hidden_custom.json()["items"]
    }
    hidden_public = await client.get(
        "/api/v1/exercises",
        params={"q": "Barbell Bench Press", "per_page": 10},
        headers=destination_headers,
    )
    assert public_exercise_id not in {
        item["id"] for item in hidden_public.json()["items"]
    }

