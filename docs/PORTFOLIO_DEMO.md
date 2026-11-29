# FitTrack portfolio demo

Use a disposable local environment and synthetic accounts. The server-backed walkthrough demonstrates sync with FastAPI. **Explore offline demo** on the welcome screen opens a separate bundled catalogue and history whose changes stay on that device.

## Start the server and admin dashboard

Install Docker with Compose, Flutter 3.27.4 and an Android SDK with JDK 17. Python 3.11 is needed for the optional API walkthrough and benchmark. Node.js 22 is needed when running the admin dashboard outside Compose.

From the repository root:

```sh
cp -n .env.example .env
docker compose up -d --build
docker compose run --rm api seed --demo
curl -fsS http://localhost:8000/ready
```

Open [API documentation](http://localhost:8000/docs) and [admin dashboard](http://localhost:3000). The seed creates a synthetic member `demo@fittrack.app` with password `FitTrack2024!` and an admin `admin@fittrack.app` with password `AdminFitTrack2024!`. Use those published credentials only in your isolated demo instance. Compose includes PostgreSQL, Redis, MinIO, a worker, and both applications.

## Run Flutter against the API

Use a fresh debug installation on a test device or emulator. For a physical device over USB:

```sh
adb devices -l
adb reverse tcp:8000 tcp:8000
cd apps/mobile
./tool/bootstrap_platforms.sh
flutter pub get
flutter run --dart-define=API_BASE_URL=http://127.0.0.1:8000
```

For an Android emulator use `http://10.0.2.2:8000`. The Android debug manifest
permits local HTTP. To compile a release variant for verification, run
`flutter build apk --release --dart-define=API_BASE_URL=https://unused.invalid`.
To use that variant with a real backend, build it with an isolated HTTPS
endpoint trusted by the test device. Keep production signing credentials out
of this walkthrough.

## Rehearse the server-backed story

1. Sign in with the seeded member. Browse the exercise library, open the active program and start its first training day. In Profile switch from English to Arabic and back to check the shared navigation and exercise names.
2. Record a synthetic set, for example 42.5 kg × 8, and show the rest timer. Put the app in the background, then return and check the remaining time against elapsed wall time.
3. Disconnect the transport. On an emulator switch off Wi-Fi and mobile data. On USB, run `adb reverse --remove tcp:8000` to cut the loopback tunnel. If the device still has a network interface, that second method simulates loss of server reachability and can show a timeout.
4. Record another set at 45 kg × 6. Close the app process without clearing app data, for example with `adb shell am force-stop app.fittrack.fittrack`. Reopen it offline, resume the workout and inspect both logged sets. Edit the first set to 47.5 kg × 7.
5. Finish while offline and check the queued count in Profile. Reconnect or restore the USB reverse tunnel. Resume the app, or tap the sync row in Profile, and wait for the queue to clear.
6. Open Workout History, then Progress and the trained exercise. Verify one completed workout with two completed sets and 602.5 kg of volume. The live contract test below deliberately drops a committed response and replays the exact operation ID to verify the duplicate acknowledgment.
7. Open habits and nutrition. Open the admin System and Users pages. Check the worker heartbeat, queue entries and operational counts. Keep account credentials and any photos out of the recording.

If a server conflict parks the workout, review whether another device has a conflicting active workout. Resolve the server state, then use the Profile sync row to retry. A completion with different details on the server requires review before retrying. Keep the original account available for queued work, and use the same account after a session expires. A pending draft remains on the device across sign-out.

## Run the automated walkthrough

With the seeded stack running:

```sh
python3.11 -m pip install httpx pillow
FITTRACK_URL=http://localhost:8000 python3.11 scripts/acceptance.py
cd apps/mobile
flutter test test/contract --dart-define=LIVE_API=true \
  --dart-define=API_BASE_URL=http://127.0.0.1:8000
```

The live Flutter test creates fresh synthetic accounts. It commits a workout and a water entry, drops the response, then intentionally omits one acknowledgment on retry. It checks exactly one workout, both edited sets, queue isolation across sign-out and account switching, and per-exercise progress. The bundled demo has its own Flutter tests and screenshot renderer.

## Export and restore a training backup

In the server-backed app, open Profile, Privacy, then Export my data. Save the
JSON from the share sheet. Use a new synthetic account with no workouts,
programs or custom exercises. Open Privacy, tap Restore training data and
select that version 2 export. Confirm the completed workout and set values,
the program's prescriptions, custom exercise names and account language.
Programs are restored as drafts. Keep the export private because it also
contains personal records outside the restore scope.

For API-based validation, download `GET /api/v1/profile/export` with the source
account's bearer token, then POST the same JSON to
`/api/v1/profile/restore-training` with the destination account's token. The
[API guide](API.md#profile) lists the included and excluded data.

## Capture verification

On Linux with SQLite and DejaVu Sans installed:

```sh
cd apps/mobile
FITTRACK_PORTFOLIO=1 FITTRACK_SCREENSHOT_DIR=/tmp/fittrack-portfolio \
  flutter test test/tools/render_screens_test.dart
```

The renderer uses real Flutter widgets and synthetic bundled data. For native captures, set the emulator or device to each requested viewport and save a PNG with `adb exec-out screencap -p > screen.png`. For the device acceptance log, record model, Android version, app version, `git rev-parse HEAD`, screen dimensions, date, expected behavior and actual results. Repeat with the screen locked past timer expiry, with the clock moved in both directions, and after app force-stop. Use a spare account to test expiry, sign-out and account switching. A USB tunnel removal and an airplane-mode run provide different failure paths.

## 90-second recording script

| Time | Show | Narration |
| --- | --- | --- |
| 0–12 s | Home, Arabic switch, exercise library | “FitTrack keeps the workout usable when the connection goes away.” |
| 12–28 s | Program day, set grid, rest timer | “The prescription, logged set and timer are available in the workout.” |
| 28–50 s | Disconnect, log a set, close and reopen, edit the first set | “The draft survives a restart. Both sets are here, and I can still edit them.” |
| 50–68 s | Finish offline, reconnect, open history | “Finishing queues the workout. When the server acknowledges it, the queue clears and history shows the completed session.” |
| 68–80 s | Replay result from the live contract run and exercise progress | “Replaying the same operation returns the existing workout. Both edited values appear in progression.” |
| 80–90 s | Admin system health and habits | “The admin dashboard shows system and queue status. Workout and photo access stay with the member account.” |

If `/ready` reports a dependency down, run `docker compose ps` and inspect the corresponding service logs in this isolated stack. If a device cannot connect, verify the Android build is debug for local HTTP and check the endpoint, tunnel and port. For the local-only demo, use the welcome-screen button and the separate [offline demo guide](OFFLINE_DEMO.md).
