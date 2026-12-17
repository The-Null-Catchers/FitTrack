# FitTrack portfolio evidence

## Source and baseline

- GitHub `main` matched the requested starting revision `d19907e49b16adf63ec9e4ae8ad1b01cf08e7459`. Its [CI run](https://github.com/The-Null-Catchers/FitTrack/actions/runs/44525123705) and [Release run](https://github.com/The-Null-Catchers/FitTrack/actions/runs/44525123504) completed successfully.
- The pristine checkout passed 172 backend tests and 201 Flutter tests locally. The opt-in Flutter contract and screenshot cases were skipped in the baseline unit run. Admin formatting, type checking, lint and production build passed on Node.js 22.
- All eight CI jobs passed at `1acd73c9ac2ff82fccefd8b6b5e660676d5df696`. The follow-up commit records those results. The [pull request](https://github.com/The-Null-Catchers/FitTrack/pull/37) shows the delivery SHA and its checks. [Verified CI run](https://github.com/The-Null-Catchers/FitTrack/actions/runs/46261312892).

## Verification

| Check | Result |
| --- | --- |
| Backend | 175 tests passed on Python 3.11.17 against SQLite. Ruff lint and format passed. |
| Migrations | Alembic upgraded both the initial migration and the new workout-name migration on an isolated SQLite file. PostgreSQL 16 migration, schema comparison and reference seeding passed. [PostgreSQL job](https://github.com/The-Null-Catchers/FitTrack/actions/runs/46261312892/job/141341420098). |
| Flutter | 205 unit and widget tests passed on Flutter 3.27.4 and Dart 3.6.2. Analysis reported no issues. All 15 live HTTP contract tests passed separately. [Mobile job](https://github.com/The-Null-Catchers/FitTrack/actions/runs/46261312892/job/141341419855). |
| Live offline contract | File-backed SQLite and a real FastAPI HTTP connection. Two sets persisted locally, survived app-state recreation and had one value edited offline. The completed session, both sets, 602.5 kg volume and exercise progress were verified on the server. |
| Retry and recovery | The API committed the workout and water entry, then the harness dropped the reply. Replay returned two duplicate results. With one reply deliberately omitted, the client retained that entry and removed the acknowledged workout. The next sync emptied the queue. The test also checked a revoked session, account switching and sign-in to the original account. |
| Full acceptance | `scripts/acceptance.py` passed all 75 checks against a seeded local FastAPI, SQLite and local signed media. Docker Compose development and production-overlay config validation passed. CI also passed the 75-check walkthrough and live Flutter contracts against PostgreSQL, Redis, MinIO and the worker. Both container images built and API liveness passed. [Acceptance job](https://github.com/The-Null-Catchers/FitTrack/actions/runs/46261312892/job/141342093850) · [Docker job](https://github.com/The-Null-Catchers/FitTrack/actions/runs/46261312892/job/141341420161). |
| Admin | Prettier, TypeScript, ESLint and a production build on Node.js 22.23.5. Next.js was updated to 15.5.29 after the baseline audit found a moderate advisory. The patched npm install reported zero advisories. [Admin job](https://github.com/The-Null-Catchers/FitTrack/actions/runs/46261312892/job/141341420081). |
| Localization | Flutter rendered six screen states in English and Arabic at 320×480, 360×640 and 412×915. The renderer checks for layout errors. The gallery contains six 412×915 PNGs of real widgets with synthetic bundled data and DejaVu Sans. |
| Android | CI built a 27.3 MB release APK for `app.fittrack.fittrack` version 1.0.0 (2), using the compile-validation debug key. The APK contained arm64-v8a, armeabi-v7a, x86 and x86_64 libraries. Physical-device and emulator execution remain pending. ADB listed no connected devices. [Android job](https://github.com/The-Null-Catchers/FitTrack/actions/runs/46261312892/job/141341420207). |
| Media | Six [portfolio screenshots](screenshots/portfolio/) and a [90-second script](PORTFOLIO_DEMO.md#90-second-recording-script). A native device recording is pending. |

The Flutter contract exercises disk reopening and process-state recreation in
a test runner. Physical radio disconnects, Android process termination,
lock-screen behavior and device timing need the [acceptance walkthrough](PORTFOLIO_DEMO.md).

## Performance sample

Benchmark source `fcd1f288d1b9b3ae97fb18eeae2f04e185457e00`. The host ran Linux 7.2.15 x86_64, on an
Intel Core i5-1035G1 with eight logical CPUs and 16 GB of system memory. One
Uvicorn process served a file-backed SQLite database over loopback using
CPython 3.11.17, SQLite 3.53.1, local file storage and the mock coach.

```sh
python3.11 scripts/benchmark_sync.py --url http://127.0.0.1:8000 --workouts 250
```

The seeded catalogue had 80 exercises. A new synthetic account pushed 250
completed workouts with three sets each, in five 50-operation batches. Each
operation was replayed twice and the final history count was checked. Each
read endpoint was requested 20 times over the same HTTP connection. The
script measures client wall-clock response time using `perf_counter`.

| Request | Samples | Median | Maximum |
| --- | ---: | ---: | ---: |
| Apply a 50-workout batch | 5 | 2,937.54 ms | 3,404.59 ms |
| Replay a 50-workout batch | 10 | 201.37 ms | 210.30 ms |
| History, first 20 | 20 | 30.37 ms | 33.19 ms |
| Training overview, 30 days | 20 | 87.82 ms | 204.10 ms |
| Exercise catalogue, first 50 | 20 | 23.40 ms | 31.74 ms |

The workload exercised 750 sets and 500 duplicated operations. These are
local API measurements. PostgreSQL query timings, native startup and SQLite
I/O latency on Android, photo throughput, admin page load and worker recovery
under sustained load remain unmeasured.

## Security and remaining limits

- Passwords use bcrypt, and refresh credentials are stored as fingerprints. Access-token authorization now checks the matching session record. Refresh rotation holds a PostgreSQL row lock. Local expiry and sign-out preserve each account's queue. v1 rows without an identifiable stored owner stay isolated.
- Photo ownership is enforced on the API, including the export download path. Admins see counts and aggregate storage use. Exported files contain personal information, so keep them out of recordings and public fixtures.
- API request logs omit local media paths. Simulated email and push providers log delivery events without message contents. Ingress must be configured to trust only its own client IP forwarding. Redis-based rate limiting fails open if Redis is unavailable.
- Training restore covers completed workouts, custom exercises, program prescriptions and locale. Other exported domains remain readable as JSON. A capped delta response has no continuation cursor. Persistent server conflicts require manual review.
- Some server-authored labels and errors can still appear in English. Receipt checks, widget layout tests and synthetic captures provide separate evidence from Android hardware testing.
