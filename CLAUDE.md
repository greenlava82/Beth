# Beth

Flutter app for live musicians: a setlist-driven visual metronome that listens
through the mic and detects the band's tempo in real time. Primary targets are
Android (tested on a Pixel; closed testing on Google Play) and iOS (public
TestFlight beta), equally. macOS is a band sync test device; the other
Flutter platforms are scaffolded but not maintained. The
iOS app is iPhone only. Store listing text and graphics are in `store/play/` and
`store/apple/`; `tool/store_demo.dart` runs the app with invented songs and
synthesized drums for store screenshots.

## Naming

- **Beth** — the app's only name: Android launcher label, iOS
  `CFBundleName` and display name, web `name`/`short_name`/title, macOS
  bundle (`Beth.app`), app/window titles, Dart package (`beth`), root widget
  (`BethApp`), method channel (`beth/files`), backup tag (`beth-playlists`).
- The app used to be called **SCBeatWiz** / **SC Beat Wizard**. Don't use
  those names in anything new. They remain only where kept on purpose:
  import of old shared setlists (`# SCBeatWiz setlist:`) and backups
  (`scbeatwiz-playlists`), which must keep working. The GitHub repo was
  renamed from `greenlava82/SCBeatWiz` to `greenlava82/Beth` (GitHub
  redirects the old URL).
- Never "BPM Metronome" or `bpm_metronome` in anything user-facing.
- The iOS and Android app ID is `com.greenlava82.beth` (TestFlight and Google
  Play; permanent). The Android `namespace` and Kotlin package are still
  `com.example.bpm_metronome` (internal only), and macOS is deliberately still
  `com.example.bpmMetronome`; changing an app ID makes a new app that loses
  existing installs' saved setlists. Don't change any without asking.

## Layout

- `lib/main.dart` — the whole UI and app state (`MetronomeScreen`): setlists,
  metronome, tempo graph, mic handling, MIDI trigger, persistence.
- `lib/playlist.dart` — `Playlist` / `SetlistItem` (name, BPM, optional
  duration), JSON encode/decode (tolerant of old or partial data — older saves
  may still contain `timeSignature`/`notes`, which are ignored), duration
  helpers. Pure Dart.
- `lib/playlist_text.dart` — plain-text setlist export (`playlistToText`),
  lenient import (`parsePlaylistText`, also accepts the app's JSON) and the
  all-playlists backup (`playlistsToBackup`: JSON tagged
  `"kind": "beth-playlists"`, `"version": 1`; the old `scbeatwiz-playlists`
  tag is still accepted; imports set `isBackup` and keep empty playlists).
  Pure Dart.
- Backup/restore UI is in `main.dart` (`_showBackupSheet()`). Saving on
  Android goes through the `beth/files` method channel in
  `MainActivity.kt` (`ACTION_CREATE_DOCUMENT`, i.e. "Save to…" Downloads /
  Drive); elsewhere through `share_plus` ("Save to Files" on iOS). Restore
  uses `file_selector`. Keep `flutter_midi_command` at 1.4 or later and
  `share_plus` at 13 or later: both need `win32` 6, and older ones conflict
  (older MIDI versions also don't build on Gradle 9).
- `lib/tempo_detector.dart` — `TempoDetector`, pure Dart, no Flutter imports.
  Spectral-flux onset detection (2048 FFT, 10 ms hop, log bands) → harmonic-comb
  autocorrelation over the last 8 s → octave choice via a preferred range +
  optional hint (the song's BPM) → smoothed estimate with confidence 0..1.
- `lib/app_version.dart` — `AppVersion` (version from `pubspec.yaml`, build
  number = git commit count, short commit hash), pure Dart. The build number
  and commit are set at build time by `tool/flutter_versioned.sh`; plain
  `flutter run` shows "dev". Shown in About Beth, written into backups
  (`"app"`), and sent in band sync details (`"app": "1.0.0+130"`) so
  followers see the leader's build. The CYD gets the same scheme from
  `firmware/cyd-follower/version.py`. Tests: `test/app_version_test.dart`.
- `lib/tempo_lock.dart` — `TempoLock`, decides when the detected tempo has
  locked onto the song's marking (±3%, conf ≥ 0.2, held 3 s) so the count-in
  metronome can auto-pause.
- `test/tempo_detector_test.dart` — synthesizes audio (drums, snaps, piano,
  guitar, legato bass, swing, 3/4, tempo change, noise) and checks detection.
- `lib/tempo_display_gate.dart` — `TempoDisplayGate`: when the readout shows
  a BPM instead of "Listening…" — show at confidence ≥ 0.2, keep until it falls
  0.1 lower (hysteresis), then hold the last BPM 3 s. All three are sliders in
  the drawer's "Tempo readout" sheet. Pure Dart; tests in
  `test/tempo_display_gate_test.dart`.
- `lib/tempo_drift.dart` — `TempoDriftTracker`: on tempo (±2%) / drifting
  (2–5%) / off (>5%) vs the song's BPM, with 1% hysteresis and half/double-time
  handling; drives the readout colour and rushing/dragging badge. Pure Dart.
- `lib/band_sync_protocol.dart` — band sync wire format, pure Dart. iOS can
  only advertise a name and service UUIDs, so the leader's live state (session
  id, sequence, song index, target/heard BPM ×10, confidence, drift, flags,
  details version, check byte) is packed into the 16 bytes of a 128-bit
  "service UUID". `BandSyncDetails` (playlist + song names) is JSON read once
  over GATT; `BandSyncFreshness` (stale 4 s / lost 12 s) counts only new
  sequence numbers, since the radio repeats the last advertisement.
- `lib/band_sync_icon.dart` — session icons: session id % 96 → one of 16
  shapes × 6 colours with a sayable name ("orange anchor"), so bandmates
  can check they joined the right leader. Not on the wire: followers derive
  it from the session id. The leader keeps the band's icon (`bandIcon`) by
  picking a random session id with that icon (`sessionIdForIcon`). The
  firmware ports the mapping (vectors in `band_sync_vectors.h`); after
  changing the shapes (`bandSyncIconGlyphs` in `band_sync_icon_view.dart`),
  run `flutter test tool/render_session_icons_test.dart` to regenerate
  `firmware/cyd-follower/src/session_icons.h`, and reflash the CYD.
  Tests: `test/band_sync_icon_test.dart`.
- `lib/band_sync.dart` — BLE transport on `bluetooth_low_energy` (MIT):
  `BandSyncLeader` re-advertises on change plus a 1 s heartbeat and serves the
  details characteristic; `BandSyncFollower` scans without connecting, tracks
  leaders by session id (addresses rotate) and restarts the scan every
  10 min (Android downgrades scans over 30 min). Never pass an advertised
  name: on Android it renames the phone's Bluetooth adapter.
- `lib/band_sync_screen.dart` — follower screen; the leader is wired into
  `main.dart` via `_bandSyncSnapshot()` / `_buildBandMenu()`.
- `test/band_sync_protocol_test.dart` — payload, UUID, details and freshness
  tests.
- `test/band_sync_vectors_test.dart` — generates
  `firmware/cyd-follower/test/band_sync_vectors.h` from the Dart encoder and
  fails if it's stale. After a protocol change run
  `UPDATE_VECTORS=1 flutter test test/band_sync_vectors_test.dart`, then update
  the firmware decoder to match.
- `firmware/cyd-follower/` — PlatformIO (Arduino, NimBLE, TFT_eSPI) band sync
  follower for the ESP32 "Cheap Yellow Display"; see its README. Its decoder
  (`lib/band_sync/`) is a C++ port of `band_sync_protocol.dart`; keep them
  in step. `pio test -e native` runs its tests on the Mac;
  `pio run -t upload` flashes (CYD on `/dev/cu.usbserial-*`, 460800 baud).
  The tested board (micro-USB + USB-C) has an ILI9341, not an ST7789, and an
  8-bit TFT_eSPI sprite gives it wrong colours: draw through the 16-bit
  strip. Only the user can see the screen, so ask them what it shows.
- CYD touch uses the XPT2046_Touchscreen library on VSPI (a hand-rolled
  bit-banged reader gave garbage mid-screen). Calibrate from the raw values
  a `-DTOUCH_DEBUG=1` build logs while pressed; ask the user to press and
  hold the centre and each corner in turn.
- CYD sleep is ESP32 deep sleep woken by the touch panel's IRQ (GPIO 36,
  ext0). `displayOff()` holds the backlight and LED pins off during sleep;
  `displayBegin()` releases them. Taps act on release, so a long hold can
  mean sleep.
- An Android leader's Bluetooth address changes on every re-advertise
  (each update), so a GATT connection must use the address from the
  newest advertisement immediately; a cached address times out.
- `lib/show_numbering.dart`, `lib/tap_tempo.dart`, `lib/show_draft.dart` —
  show creation mode, pure Dart. Numbering parses/advances labels ("3b" → "4",
  "3" → "3a"); `TapTempo` averages the last 6 taps (reset after 2 s idle);
  `ShowDraft` holds the working BPM, ½/1/2 scale, pending label and
  whole/sub auto-advance (`capture`, `setBpm`, `nudge`, `commit`). Tests:
  `show_numbering_test.dart`, `tap_tempo_test.dart`, `show_draft_test.dart`.
- `test/tempo_lock_test.dart` — unit tests for `TempoLock`.
- `test/tempo_drift_test.dart` — unit tests for `TempoDriftTracker`.
- `test/playlist_test.dart`, `test/playlist_text_test.dart` — model, JSON
  compatibility, durations, and share/import format tests.
- `test/widget_test.dart` — app smoke test.

Persisted in `SharedPreferences`: `playlists` (JSON), `preferredMinBpm`,
`preferredMaxBpm`, `historyMinutes`, `currentPlaylist`, `currentSong`,
`bandIcon` (session icon index 0..95), `showConfidence`,
`confidenceHysteresis`, `holdSeconds` (tempo readout gate).
Changing their shape needs a migration or a tolerant loader; new song fields
must default sensibly in `SetlistItem.fromJson` (see `playlist_test.dart`).

All song changes go through `_goToSong()` (starts the count-in metronome,
resets the detector, arms `TempoLock`, leaves free-running mode);
playlist list changes go through `_changePlaylists()` (keeps the current
playlist selected). `_setFreeRunning()` toggles free-running mode (no target:
detector hint 120 BPM, preferred range 80–160, graph-only layout);
`_updateMetronomeTempo()` must not retune the detector while it's on.

Screen mode is `_ScreenMode` (setlist / freeRunning / show). Show creation
mode (`_setShowMode()`, app bar playlist_add button) adds a new "New show"
playlist and builds it from captured or tapped tempos: the working BPM lives
in `ShowDraft`, the detector listens wide (`_showTempoRange` 40–240, no
expected BPM, never retuned by `_updateMetronomeTempo()`), the metronome plays
the working BPM only when started, and `TempoLock`/drift are off. Picking
another playlist ends the mode (`_updateMetronomeTempo()` notices); an empty
show is dropped on exit. UI is `_buildShowControls()`. Plan:
`docs/show-creation-plan.md`.

The main screen is built from `_buildGraphSection()` and
`_buildControlsSection()` (portrait: stacked; landscape: side by side;
free-running: graph only). Check UI changes in both orientations.

## Build, run, test

```bash
flutter pub get
flutter analyze lib test        # must report "No issues found!"
flutter test                     # all tests must pass
flutter test test/tempo_detector_test.dart -r expanded   # prints each detected tempo
```

Run on Android:

```bash
flutter devices
flutter emulators --launch Medium_Phone_API_36.1
flutter run -d <device-id>               # debug, hot reload with r / R
flutter run --release -d <device-id>     # use for judging detection timing
```

Build and sideload without `flutter run`:

```bash
tool/flutter_versioned.sh build apk --debug   # sets build number + commit
adb -s <device-id> install -r build/app/outputs/flutter-apk/app-debug.apk
adb -s <device-id> shell am start -n com.greenlava82.beth/com.example.bpm_metronome.MainActivity
adb -s <device-id> exec-out screencap -p > shot.png
```

Notes:
- iOS uploads need Xcode 27 or later: from April 2027 Apple requires the
  iOS 27 SDK and a deployment target of 15.0 or later. Commit before each
  upload so the build number (the commit count) is new, and export with
  `manageAppVersionAndBuildNumber` false, or Xcode may renumber the build.
- The app needs the microphone. On the emulator, enable *Virtual microphone
  uses host audio input* (Extended Controls → Microphone). MIDI only really
  works on hardware.
- Band sync needs two real Bluetooth devices: the iOS simulator and Android
  emulator have no Bluetooth. The macOS app works as the second device
  (`flutter build macos --debug`, then `open
  build/macos/Build/Products/Debug/Beth.app`); it has the same
  advertising limits as an iPhone. Python BLE tools run from Claude's shell
  are killed by macOS (no Bluetooth permission), and macOS permission
  prompts and the Pixel's *Nearby devices* prompt are for the user to answer.
- After `am start`, wait until `adb shell dumpsys window | grep mCurrentFocus`
  shows `com.greenlava82.beth` before tapping or screenshotting; early screenshots are
  black. If the phone is locked, ask the user to unlock it — never enter a PIN.
- Adding a plugin regenerates `macos/Flutter/GeneratedPluginRegistrant.swift`;
  commit it with the dependency change.

## Branding (icon and splash)

- Source of truth is `tool/render_branding_test.dart`, which draws the mark
  with Flutter's canvas into `assets/branding/*.png` (no image tools needed).
  Colours: background `#1E1846`, lavender `#CFBCFF`, amber `#FFD180`.
- The same script writes the CYD follower's logo
  (`firmware/cyd-follower/src/branding_images.h`, run-length RGB565 blended
  onto the CYD's `#121018` background, full and 11% strength). Reflash the
  CYD after changing the mark; `display.cpp` checks the background matches.
- Regenerate in order:
  `flutter test tool/render_branding_test.dart`, then
  `dart run flutter_launcher_icons`, then `dart run flutter_native_splash:create`.
- After regenerating, review the diff before committing:
  - `flutter_launcher_icons` sets
    `ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS = AppIcon` in
    `ios/Runner.xcodeproj/project.pbxproj` (a known bug) — revert it.
  - `flutter_native_splash` reformats `ios/Runner/Info.plist`; keep the
    original formatting and only its `UIStatusBarHidden` key.
  - The Android adaptive foreground gets an extra 16% inset from the
    generator; the render script draws it larger to compensate.
- To see the Android 12+ splash icon when launching from adb, use
  `adb shell am start --splashscreen-show-icon -n …` (shell launches
  otherwise show a plain background).

## Making changes

- Detection logic belongs in `tempo_detector.dart` / `tempo_lock.dart` /
  `tempo_drift.dart`, band sync format logic in `band_sync_protocol.dart`,
  and playlist data/format logic in `playlist.dart` / `playlist_text.dart` — not
  `main.dart` — and must come with tests. Keep those files free of Flutter
  imports so they stay fast to unit-test.
- When tuning the detector, run the full synthetic suite: fixes for one case
  (e.g. octave choice) easily regress another (e.g. 3/4 time reading as 2/3
  tempo).
- `main.dart` is **not** `dart format`-clean. Don't run `dart format` on it
  (it rewrites the whole file and buries the real change); match the
  surrounding style by hand. Formatting new standalone files is fine.
- Prefer verifying UI changes on a real device or emulator (screenshot) in
  addition to `flutter analyze`.
- Battery: the app keeps the screen on for hours, so avoid redrawing when
  nothing changes. Keep fl_chart's implicit animation off (`duration:
  Duration.zero`); a tween per update made the whole screen redraw ~30 times
  a second. Listening pauses in the background via
  `didChangeAppLifecycleState`. To measure, use a release build and
  `adb shell top -H -p <pid>` (the `N.raster` thread is drawing) plus
  `dumpsys SurfaceFlinger --latency '<app SurfaceView layer>'` for frames/s.

## Commits

- **Atomic commits:** one commit per feature or concern. Split logic + tests
  from UI wiring, and separate unrelated UI changes, even when they were built
  together. Every commit must pass `flutter analyze` on its own (and
  `flutter test` when it touches tested code).
- Subject: imperative, ≤ ~65 chars, no trailing period
  (e.g. "Add Capture button to save the heard tempo to the song").
  Body: what changed and why, wrapped prose; mention user-visible behavior and
  any thresholds/defaults chosen.
- Never commit `.vscode/` or `devtools_options.yaml` (local editor files,
  ignored by git).
- Merge PRs with a merge commit, never a squash: build numbers are the commit
  count. Tag each store upload's commit `ios-<build>` or `android-<build>`.
- Work on a feature branch; `main` is updated via GitHub PRs.
- Push only when asked. Rewriting pushed history (rebase to split commits)
  needs explicit approval, and then `git push --force-with-lease`.

## Git / GitHub

- Remote: `origin` = `git@github-greenlava82:greenlava82/Beth.git`. The
  `github-greenlava82` SSH alias selects the right key; the plain `github.com`
  host authenticates as a different (work) account and gets "permission
  denied". Don't change the remote URL or SSH config.
- `gh` is logged in as greenlava82; use `--repo greenlava82/Beth`.
- No CI is configured — local `flutter analyze` + `flutter test` are the gate.
