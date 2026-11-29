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
