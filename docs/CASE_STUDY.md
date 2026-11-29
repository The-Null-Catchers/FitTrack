# FitTrack engineering case study

A workout needs to survive loss of signal and application termination. Flutter keeps the live session in SQLite while FastAPI owns completed history, personal records and progress analytics. The same application presents that history in English and Arabic.

## Recording and synchronizing a workout

A single account-scoped SQLite row holds the active workout, including exercise prescriptions, set values and names. Updating the row on every edit makes restoration independent of the network. SQLite gives FitTrack transactions and disk persistence without a separate database engine or generated schema code. Keeping the full draft as JSON avoids joining multiple local tables on each edit. It also means a large workout costs a full draft rewrite each time.

Finishing offline inserts a snapshot into the outbox and removes the active row in one SQLite transaction. The app sends up to 50 operations per request. SQLite row IDs determine send order so changes to the device clock cannot reorder the queue. Each operation gets one attempt per pass. A timeout leaves its row untouched, and a partial response only removes rows that received a matching `applied` or `duplicate` result. An explicit conflict parks the payload for retry. Repeated rejections also park the payload while later entries continue.

The workout's client-generated ID identifies both the local draft and its completion request. PostgreSQL enforces uniqueness on account and operation ID. FastAPI reserves that key and commits the workout, sets, personal records and receipt in the same transaction. If the request fails before commit, it can be retried. If the response is lost after commit, replay returns the stored server ID. A changed payload using an already recorded ID returns a conflict. A completion also conflicts with an independently completed session when set details disagree. A delayed start response only attaches context to the current local draft. The server does not replace its logged sets through a start response.

The real app uses authenticated JSON over HTTP in local debug builds and HTTPS in production. The bundled demo routes those calls to a local adapter. The live contract test uses the real HTTP transport, on-disk SQLite and fault injection after the server commits. The app currently reads history and progress through their regular endpoints. The capped delta endpoint has no continuation cursor.

## Timer and localization

The rest timer stores its wall-clock deadline and uses a periodic callback to repaint. On foregrounding or recreation it reads the remaining time from that deadline. A backward clock adjustment extends the displayed remainder and a forward adjustment can put the deadline in the past. A running instance signals completion once. A process recreated after expiry clears stale timer state without a delayed signal.

Flutter uses ARB strings and locale-aware formatting with direction inherited from the widget tree. Exercise translations travel alongside the original name. Workouts store the Arabic name snapshot when one is provided. User-entered names retain their text across locale changes. The screen renderer exercises the real widget tree with synthetic fixtures and substitute fonts at three sizes. Android typography and system UI require device verification.

## Privacy and operations

Session tokens live in platform secure storage. SQLite data is scoped by the authenticated account and resumes when that account signs in again. The Android app disables Auto Backup. The local SQLite file relies on the application sandbox and the OS for storage protection. An account deletion removes its local scope.

Progress photos are decoded and re-encoded to remove metadata. The API checks ownership before issuing a signed URL, and admin views only receive counts and storage totals. The JSON export carries authenticated download paths keyed by photo IDs. File capability URLs are generated on demand and expire.

Admin authorization is checked on the server. System health reads an expiring ARQ worker heartbeat from Redis, and the queue size comes from the actual sorted set. It includes scheduled jobs and running jobs.

FitCoach's medical redirect returns a deterministic response before selecting a provider. The workout planner, substitutions and progress summaries use deterministic rules. Ordinary chat uses canned responses unless an OpenAI or Anthropic provider and key are configured. Opt-in provider context contains training preferences and aggregates. The user's message and recent conversation still travel to a configured provider. Recordings and screenshots use synthetic fixtures.

[Demo](PORTFOLIO_DEMO.md) · [Evidence](PORTFOLIO_EVIDENCE.md) · [API](API.md)
