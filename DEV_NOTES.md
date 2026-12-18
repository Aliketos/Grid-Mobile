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

## Debug-only by design (safe to keep)

- **x86_64 in debug builds only** (`android/app/build.gradle`, `buildTypes.debug.ndk`).
  Lets debug builds run on the Android emulator. Release builds stay ARM-only.

## Environment

- **Flutter is pinned to 3.41.5** to match Grid's CI. Don't run `flutter upgrade` for this
  project; newer Flutter requires Gradle 9.3+, which Grid doesn't use yet.
- **Java 21** (Temurin) is set with `flutter config --jdk-dir`. Android Studio's bundled
  Java 25 is too new for Gradle 8.11.
- **App ID:** `com.aliketos.familymap`. The internal namespace stays `app.mygrid.grid`.
- **Firebase:** `android/app/google-services.json` is local only (gitignored).
