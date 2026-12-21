# Project guide for Claude

Private, end-to-end-encrypted family location app (Life360-style experience, our own
branding). Fork of Grid (Rezivure/Grid-Mobile): Flutter + Matrix E2EE, AGPL-3.0.

## The owner
- New to coding. Explain in plain words, give exact commands (Windows PowerShell), keep
  steps few and focused on what they'll see in the app.
- Run tests yourself (`flutter test test/services/`) instead of asking them to.
- Keep the fork anonymous: GitHub "Aliketos", noreply email, app ID `com.aliketos.familymap`.
  Never commit `.env`, `android/app/google-services.json`, keystores, or `logs/`.
- Be strict about debug-only vs release behavior. Emulator helpers must be debug + emulator
  only. Record every temporary or debug change in `DEV_NOTES.md`.

## Where the design came from
The design and the first code (plan rules, native map pins, killed-app handoff, test routes)
were worked out with the owner in a separate Claude chat that has the full history of
the reasoning. Work from `docs/PLAN.md`, this file and `DEV_NOTES.md` first; they hold the
decisions. Only in extreme cases, when a design question truly can't be answered from them
and guessing would risk building the wrong thing, ask the owner to take one short,
specific question to that design chat, and wait for the answer before building that part.
Don't do this for ordinary choices; make a sensible call and mention it.

## Environment
- Flutter pinned to 3.41.5 (don't upgrade). Java 21 Temurin via `flutter config --jdk-dir`.
  Gradle 8.11.1, NDK 28.0.12433566. Windows laptop, no Mac.
- Test devices: Android emulators (x86_64 debug builds only) and a Pixel 10 Pro.
- Testing on Grid's servers for now (`.env`), test accounts "tester"/"tester2".
- One `flutter run` per terminal (parallel builds collide on Windows).
- Logs from a killed app: `adb logcat | findstr Plan` in a separate terminal.

## Design source of truth
**Read `docs/PLAN.md` before any location, drive, history, battery or sync work.** It is the
full design (copy of the "Location sending and GPS plan" Claude Doc). If a decision changes,
update `docs/PLAN.md` in the same commit and tell the owner so the Claude Doc can be updated.
Key decisions (don't relitigate):
- Nobody viewing: latest location at most every 15 min, only if actually moved
  (>max(20 m, accuracy)); important moments (stopped, drive start/end, battery saver on,
  battery <=10%) send right away. GPS snapshot when a reading is worse than 20 m.
- GPS (high preset) for the whole drive; cell/Wi-Fi (low) otherwise. Drive starts on a fresh
  driving report or >=15 mph confirmed by the move; ends after 10 min parked or 2 min confirmed walking;
  the trip itself ends where/when the car stopped.
- Viewing: driver streams every 15 s to the viewer (with peak speed); Locate button (60 s
  cooldown, auto-press once per person per session on an obvious zoom).
- No "being viewed" indicator. Week starts Monday.
- Server keeps nothing over 24-48 h. Phones keep 28 days (locations, paths, driving
  reports); each phone is the master copy of its own history; nightly sync ~2 am.
- Battery <=10%: final update + uniform alert "(Name) is at X% - temporarily stopping
  location"; manual Locate still allowed (5-min cooldown); no lower shutoff.

## Code map (plan work)
- `lib/services/location/plan_send_policy.dart` - when to upload.
- `lib/services/location/plan_reading_level.dart` - drive detector, GPS level.
- `lib/services/location/plan_engine.dart` - both together, state saved to prefs.
- `lib/services/location/plan_headless.dart` - killed-app (Android) handoff + config.
- `lib/services/location/plan_heartbeat_cap.dart` - <=15 min service heartbeat while alive.
- `lib/services/location/location_dispatch.dart` - app side; `android_background_task.dart`
  - killed-app side. Plan rules are behind Developer settings switch `plan_rules_enabled`.
- Map pins: `lib/screens/map/native_user_markers.dart` (native MapLibre symbols).
- Live viewing: `lib/services/live/` (leases as `m.grid.live_lease` room state, driver
  stream as to-device, viewer); lease power level for older rooms `live_lease_grant.dart`.
- Trips: `lib/services/trips/` (math, recorder, `m.grid.trip` message, sender),
  `lib/repositories/trip_repository.dart`; trail `lib/screens/map/native_drive_trails.dart`;
  report `lib/widgets/driving_report_modal.dart`. New UI strings need all 22 ARB files
  (`test/l10n` fails otherwise).
- Test GPX routes: `test_routes/` (normal/ and edge_cases/).
- Location library source (read only): pub cache `git/libre-location-*`.

## Killed-app timing (done)
- Killed: the handler sets 15 s driving / 5 min otherwise (`plan_headless.dart`).
- Alive with plan rules on: service heartbeat held at <=15 min as a backup so the handler
  takes over within 15 min (`plan_heartbeat_cap.dart`, wraps `LibreLocationPlatform.instance`;
  library not edited). The 15-min send rule has 1 min slack (sends from 14 min).

## Build order
Done: trip recording + stats, drive trail after a drive (15 min), weekly driving reports,
car badge on pins + instant update on drive start/end.
Built, being tested: driver live stream + live trail (Phase 1).
Next: Locate (Phase 2), battery moments, nightly sync / 48 h server, own server, Google activity
recognition on Android (`reportPlanActivity`), remove unused `lib/widgets/user_map_marker.dart`,
dead man's switch notification during drives ("Location sharing paused. Tap to resume", quiet,
rescheduled about 2 min ahead on every reading), and for the iPhone version: end a drive at the
next wake-up if it had no reading for 10+ min (both in PLAN.md's platform notes).
