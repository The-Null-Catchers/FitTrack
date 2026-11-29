# FitTrack portfolio roadmap

The portfolio branch builds on main at `d19907e49b16adf63ec9e4ae8ad1b01cf08e7459`. See the [evidence log](docs/PORTFOLIO_EVIDENCE.md) for precise test outcomes and environment.

## Delivered

- Account-scoped, transactional SQLite workout drafts and outbox writes. Late server responses preserve current local edits.
- Transactional server sync receipts and replay, with explicit conflicts and per-operation acknowledgments.
- Live Flutter-to-FastAPI coverage for offline edits, SQLite reopening, session expiry, account switching, response loss, partial responses, replay, history and progress.
- Rest timer deadline restoration and bilingual captures from real Flutter widgets.
- Authenticated versioned export and transactional restore of training data into an empty account.
- Admin worker heartbeat and queue counts, accessible navigation and owner enforcement on private photo downloads.
- A reproducible [demo walkthrough](docs/PORTFOLIO_DEMO.md), recording script and [engineering case study](docs/CASE_STUDY.md).

## Next validation

1. Rehearse on physical Android with the documented checklist. Verify radio changes, backgrounding, lock screen, process death and release typography. Record a short device walkthrough.
2. Profile PostgreSQL under representative production load and test worker interruption and recovery with Redis and MinIO. Keep timings attached to the dataset and source revision.
3. Extend backup recovery to other domains and design a continuation cursor for capped delta responses. Keep server snapshots from overwriting unacknowledged local work.
4. Give users a conflict review flow for parked workouts whose server history differs from the saved local snapshot.

Keep the portfolio demo on synthetic accounts. The bundled demo has independent local evidence.
