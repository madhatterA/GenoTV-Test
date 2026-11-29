# GenoTV Test

The real GenoTV app (same `AppComposition`, same screens, by path dependency on `../app`)
plus an automated "user journey" test suite. Every product change lands in both apps
because `test_app` contains no product code. Display name "GenoTV Test", bundle id
`com.genotv.videoplayer.test` (own data folder, so the real app's settings and
sign-ins are never touched).

## In-app Test page (no computer needed)
Install GenoTV Test, open **Test** in the sidebar, press **Run all tests**. Every stage runs
inside the app, a corner panel shows each stage waiting / running / done / failed, and the
Test page then shows per-stage counts, headline timings (app start, open a title, search,
genres, sources, first frame) and where the report is. Stages: launch, sidebar, browse,
search, title pages, sources and first frame, player controls, clumsy user (section U:
double taps, mashed Back, fast scroll, Back while loading), errors, settings, playback
engine (section P), TV/phone gestures, layout. Every step start, every action the test
takes and the app's own debug lines go to the one verbose log, `app.log` in the logs
folder (the run switches Verbose logging on). Section P plays clips listed in
`lib/journey/media_sources.dart`; they are example.org placeholders for now and report
NOT RUN, see `PLAYBACK_MEDIA_TODO.md`. The only app change is
`AppComposition.buildApp(extraDestinations:)`, which the release app never passes.

## Layout
- `lib/main.dart` boots the real app inside `SelfTestHost`, which adds the Test page to the
  sidebar. `--dart-define=GENOTV_AUTORUN=<section letters>` starts a run at launch;
  `GENOTV_DRIVER=tv|phone` picks the Android D-pad or touch driver.
  Steps F3d and F6d play Oak Street (CCloud 1080p, YTS torrent) with a 5 GB cache limit
  (cache cleared first); all other video steps run with 0.
- `lib/journey/` the journey library (no test framework imports):
  - `journey_core.dart`: `JourneyStep` records `{id, section, title, action, expectation,
    limitSec, run}`, `JourneyDriver` interface, `JourneyContext`, `runSteps`.
  - `journey_report.dart`: pure Dart results, JSON and Markdown.
  - `element_driver.dart`: desktop driver (mouse + keyboard injected through the engine
    bindings; walks the live element tree). Needs no flutter_test.
  - `steps_a_launch.dart` ... `steps_j_polish.dart`: the steps, one file per section A-J,
    plus `catalog.dart` (`stepsFor('ABC...')`).
  - `journey_runner.dart`: runs steps, logs each to the app logger (`JOURNEY ...` lines in
    the debug log), records Flutter framework errors (overflow etc.) against the step,
    writes `results_<tag>.json` and `.md`. `merge.dart` merges parts into `RESULTS.md`.

## Results
Verdicts: PASS, FAIL, SLOW (worked but over the step's limit), NOT RUN (reason given).
A failing step never aborts the journey. Frame timings (p50/p90/p99 build and raster, count
over 16.7 ms) are recorded for scrolling and playback phases; raster numbers come from the
engine.

## Android
Build and install the debug APK (`flutter build apk --debug`, id
`com.genotv.video_player.test`; add `--dart-define=GENOTV_DRIVER=tv` for a TV), open Test,
Run all tests. Never run two emulators at the same time: the CCloud origin resets
connections from one IP. Emulators need `-dns-server 192.168.31.1,8.8.8.8`.
- `TvDriver` (D-pad): `activate` walks focus with the arrow keys (geometry), then Select; contextMenu = long press of
  Select; Back = the system pop request; no mouse steps. `TouchDriver` (phone): taps, long press, swipes, pull-down.
- Keys are sent as key data plus the raw Android message (the framework holds key data until the raw one arrives).
- Time limits are scaled for emulator speed and D-pad pace (`timeFactor`: tv x2.5, phone x2).
- Section K holds the TV/phone-only steps (Back, pull-to-refresh, double tap skip); steps that need a keyboard,
  a mouse, a window resize or a native menu bar report NOT RUN with the reason.

## Adding a device driver
Steps only use `JourneyDriver` (find by key/text, `activate`, `contextMenu`, `hover`,
`move`/`select`/`back`, logical `JourneyIntent`s, `typeInto`, `scroll`, viewport, player
state). Implement the interface for the new device and pass it to `JourneyContext`:
- Android TV / tvOS (D-pad): `activate` = move focus to the target with `move()` then
  `select()`; `contextMenu` = menu key; `hover` = no-op; `intent` maps to remote keys.
- Phone / iOS: `activate` = tap, `contextMenu` = long-press, `back` = back gesture.
- Windows: copy `ElementDriver`, change the key-code table (the macOS engine delivers
  key data plus a raw message; other OSes differ).
Steps that cannot work on a device throw `StepNotRun(reason)`.

## Known limits
- Pixel judgements (grey posters, smoothness, scrollbars), the native menu bar, mouse
  back button, network-off tests and account entry are NOT RUN by design.
- In the app the window cannot be resized from inside, so J1/J2 report NOT RUN, and the
  relaunch step (J4) reports NOT RUN (no in-process restart hook).
- In-app keyboard injection replays macOS key codes; other OSes need their own table.

## Libraries added
None: only the main app's packages, by path.

## Main app change
`AppComposition.buildApp(extraDestinations:)`: the Test page's sidebar slot; the release
app passes none.
Copied into `test_app/`: `macos/` (native runner, bundle id/name changed) and
`assets/Butterfly-209.mp4` (the app's fixture asset).

Older computer-driven device tests that are not in the app yet: `NOT_YET_IN_APP.md`.
