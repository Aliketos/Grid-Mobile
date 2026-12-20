# Dev notes

Things that are set up for testing, or that must change before a real release.
Keep this list current whenever a temporary or debug-only change is made.

## Debug / testing only (fix before release)

- **`.env` points to Grid's servers** (`matrix.mygrid.app`, `gauth.mygrid.app`, Grid's map tiles).
  Testing only. Switch every value to our own server before real use. `.env` is gitignored.
- **Test account on Grid's server.** Delete it from in-app Settings once we move to our own server.
- **Release signing falls back to the debug key** (`android/app/build.gradle`, `signingConfigs`).
  When `local.properties` has no `storeFile`, release builds are signed with the debug key.
  The Play Store will not accept that. Create a real release keystore before publishing,
  and never commit it.

- **"Use plan sending rules (experimental)" switch** (Developer settings; pref
  `plan_rules_enabled`; `plan_send_policy.dart`, `plan_reading_level.dart`, `plan_engine.dart`). When on, it also
  picks the GPS level (library `low` preset for walking/still, `high` for the whole drive: a drive
  ends only after 10 min parked or 2 min of confirmed walking) and takes a
  GPS snapshot for uploads whose reading is worse than 20 m. Off by default so
  Grid's Sharing modes stay the battery baseline. Available in all builds (behind the hidden
  Developer Tools) so it can be battery-tested in a release build. Remove the switch and make
  the plan the default once it's proven.
  - **Killed app (Android):** the same rules run in the background handler
    (`android_background_task.dart`) from state saved in prefs (`plan_engine.dart`,
    `plan_headless.dart`). The app stamps `plan_main_alive_at` every 30 s; while that's fresh
    the background handler sends nothing (it gets readings even while the app is open, and
    used to send every one of them). When killed, the library reads GPS + cell/Wi-Fi together
    at the service's interval, so the level is set as that interval: 15 s during a drive,
    5 min otherwise (`plan_headless.dart`).
  - **Backup timer while the app is alive** (`plan_heartbeat_cap.dart`, Android only): with plan
    rules on, the service heartbeat is held at 15 min or less, so the killed-app handler takes
    over within 15 min of the app being killed. The library's AutoAdapter would otherwise
    stretch it to 30 min in the background. The library isn't edited: the app wraps
    `LibreLocationPlatform.instance` and shortens any heartbeat over 15 min on every config
    change (background, activity, preset). Logs `[Plan] service heartbeat ...` when it does.
  - **Battery-test both intervals**: the 5-minute killed-app interval and the 15-minute backup
    while the app is alive. Grid's low preset used up to 30 min.
  - The 15-minute latest-location rule has 1 minute of slack (`plan_send_policy.dart`,
    `latestSlack`): a moved phone sends from 14 min on, so check timing can't turn 15 into 30.
  - Known limit while killed: no activity reports, so "walked away from the car" can't be
    seen; the drive ends after 10 min parked instead. Google activity recognition fixes this.
  - **Trip recording, drive trail, driving report** (`lib/services/trips/`,
    `lib/repositories/trip_repository.dart`, `native_drive_trails.dart`,
    `driving_report_modal.dart`): trips are only recorded while the plan rules switch is on
    (they hang off the plan's drive start/end). The trail and report still show trips that
    other phones send. Database version 4 -> 5 adds the `Trips` and `TripPoints` tables.
    Logs: `adb logcat | findstr Trip`.
  - **Drive translations were written by Claude** for all 22 languages (keys starting
    `drives`). Have native speakers check them before a real release.
  - **Car badge + instant send on drive start/end**: location messages carry `driving`
    (plan rules on only). The badge shows for 20 min after the latest "driving" message
    (`UserDeviceStatusCache`, in memory: after an app restart it comes back with the next
    message). Logs: `[Plan] sending drive change`. Test: run a GPX drive on one emulator, watch
    the pin on the other; the badge should appear within seconds of `[Plan] drive started`.
    After the route stops, the drive ends (badge off, trip saved) only after 10 min parked;
    the saved trip still ends at the moment the car stopped.
  - The emulator can report a stale GPS speed (~30 mph) while standing still. The drive
    detector ignores a 15+ mph speed unless the position moved to match (`speedConfirmed` in
    `plan_reading_level.dart`), so this no longer starts a drive or keeps one alive.
    Unconfirmed 15+ mph triggers one quick GPS reading (at most every 5 min) to confirm.
  - **Emulator artifact after a GPX route ends**: the emulator keeps reporting the last
    position with speed ~10 m/s and isMoving=true about every 56 s (`HeadlessTask` lines).
    The speed check ignores the speed (no matching move), but with the app killed
    isMoving=true keeps resetting the parked clock, so the drive never ends. Real phones don't
    do this. Fix on the emulator: send one fixed point with Extended controls > Location >
    Set location; that clears it and the drive ends 10 min later.
  - Fixed: `main.dart` created two RoomService objects (one for SyncManager, one in the
    Provider), both listening to locations, so every reading was judged twice (the second
    `[Plan] reading` line with `moved=0 m in 0 s`) and locations, trips and drive changes
    were sent twice. Now there is one.
  - **Debug-only log line per reading** (`PlanEngine.onFix`, behind `kDebugMode`):
    `[Plan] reading speed=13.4 m/s moved=180 m in 15 s, confirmed=yes, driving=no`. Also
    `[Plan] unconfirmed driving speed: taking a quick GPS reading`. Not in release builds.
  - Fixed while doing this: the killed-app send used the original reading's numbers, so the
    sharper GPS snapshot was never sent. It now sends the snapshot.
  - Not wired yet: the live trail during a drive (needs the driver live stream).

## Debug-only by design (safe to keep)

- **x86_64 in debug builds only** (`android/app/build.gradle`, `buildTypes.debug.ndk`).
  Lets debug builds run on the Android emulator. Release builds stay ARM-only.

- **"Force moving (emulator testing)" switch** (Developer settings; files:
  `lib/services/debug/emulator_motion_override.dart`, `isDebugEmulator` in
  `MainActivity.kt`). Emulators have no real motion sensors, so the location
  library thinks a GPX route is "stationary". The switch forces "moving". It only
  appears in debug builds on an emulator, is never saved, and resets on restart.

## Environment

- **Flutter is pinned to 3.41.5** to match Grid's CI. Don't run `flutter upgrade` for this
  project; newer Flutter requires Gradle 9.3+, which Grid doesn't use yet.
- **Java 21** (Temurin) is set with `flutter config --jdk-dir`. Android Studio's bundled
  Java 25 is too new for Gradle 8.11.
- **App ID:** `com.aliketos.familymap`. The internal namespace stays `app.mygrid.grid`.
- **Firebase:** `android/app/google-services.json` is local only (gitignored).
