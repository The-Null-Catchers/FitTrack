"""Measure sync, replay, history and analytics on an isolated synthetic FitTrack stack."""

from __future__ import annotations

import argparse
import json
import platform
import statistics
import subprocess
import uuid
from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from functools import partial
from time import perf_counter

import httpx


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", default="http://127.0.0.1:8000")
    parser.add_argument("--workouts", type=int, default=250)
    args = parser.parse_args()
    if args.workouts < 1:
        parser.error("--workouts must be positive")

    with httpx.Client(base_url=f"{args.url.rstrip('/')}/api/v1/", timeout=90) as client:
        request = client.post(
            "auth/register",
            json={
                "email": f"benchmark-{uuid.uuid4().hex}@example.com",
                "password": "SyntheticBenchmark123!",
                "full_name": "Synthetic Benchmark",
            },
        )
        request.raise_for_status()
        client.headers["Authorization"] = f"Bearer {request.json()['access_token']}"
        catalogue = client.get("exercises", params={"per_page": 50})
        catalogue.raise_for_status()
        exercise = catalogue.json()["items"][0]
        started = datetime.now(UTC) - timedelta(hours=1)
        data = [
            {
                "client_uuid": str(uuid.uuid4()),
                "entity": "workout_session",
                "payload": {
                    "name": "Synthetic benchmark workout",
                    "started_at": (started - timedelta(hours=i)).isoformat(),
                    "completed_at": (
                        started - timedelta(hours=i) + timedelta(minutes=40)
                    ).isoformat(),
                    "duration_seconds": 2400,
                    "exercises": [
                        {
                            "exercise_id": exercise["id"],
                            "sets": [
                                {
                                    "set_number": j,
                                    "weight_kg": 42.5,
                                    "reps": 8,
                                    "is_completed": True,
                                }
                                for j in range(1, 4)
                            ],
                        }
                    ],
                },
            }
            for i in range(args.workouts)
        ]
        batches = [data[i : i + 50] for i in range(0, len(data), 50)]

        def push(batch: list[dict], expected: str) -> None:
            response = client.post("sync/push", json={"operations": batch})
            response.raise_for_status()
            counts = response.json()
            if counts[expected] != len(batch) or counts["failed"] != 0:
                raise RuntimeError("Unexpected sync acknowledgment counts.")

        def measure(action: Callable[[], object], count: int) -> list[float]:
            samples = []
            for _ in range(count):
                before = perf_counter()
                action()
                samples.append((perf_counter() - before) * 1000)
            return samples

        def get(path: str) -> dict:
            response = client.get(path)
            response.raise_for_status()
            return response.json()

        applied = [measure(partial(push, batch, "applied"), 1)[0] for batch in batches]
        # Replay every operation twice to distinguish retries from new work.
        retries = [
            elapsed
            for batch in batches
            for elapsed in measure(partial(push, batch, "duplicates"), 2)
        ]
        assert get("workout-sessions?per_page=20")["meta"]["total"] == args.workouts

        results = {}
        for label, values in {
            "sync_apply_batch": applied,
            "sync_duplicate_batch": retries,
            "history_first_page": measure(
                lambda: get("workout-sessions?per_page=20"), 20
            ),
            "training_overview_30d": measure(
                lambda: get("progress/overview?range=30d"), 20
            ),
            "exercise_catalogue_first_page": measure(
                lambda: get("exercises?per_page=50"), 20
            ),
        }.items():
            ordered = sorted(values)
            results[label] = {
                "requests": len(values),
                "median_ms": round(statistics.median(values), 2),
                "max_ms": round(ordered[-1], 2),
            }

    print(
        json.dumps(
            {
                "source_sha": subprocess.check_output(
                    ["git", "rev-parse", "HEAD"], text=True
                ).strip(),
                "client": platform.platform(),
                "python": platform.python_version(),
                "synthetic_workouts": args.workouts,
                "sets_per_workout": 3,
                "batch_size": 50,
                "replayed_operations": args.workouts * 2,
                "http_latency": results,
            },
            indent=2,
        )
    )


if __name__ == "__main__":
    main()
