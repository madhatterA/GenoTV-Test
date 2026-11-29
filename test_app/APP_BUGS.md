# App bugs found by the in-app test suite

Bugs in GenoTV itself, seen by GenoTV Test runs on macOS (2026-11-05). The test did the right
thing; the app did not.

| Step | What happens | Expected |
|---|---|---|
| Any video on Android (POCO, 2026-11-06) | "The video output could not start": native surface never attached (player mounted only after start). | Fixed 2026-11-06, needs a device re-run. |
| iPhone: open a video, leave the opening page | Null-check crash in cast setup; or "stream handle is disposed" when closed while opening. | Fixed 2026-11-06, needs a device re-run. |
| P12/P15 HLS on iPhone (Apple bipbop) | Never starts within 30 s; unified-streaming HLS plays. | Open: needs a focused device check. |
| P34 DV profile 10 AV1 | No decoder: FFmpeg 6.0 does not know the `dav1` sample entry. | Open: engine patch or newer FFmpeg. |
| Detail Play → DigiMoviez | Seen only in the old computer-driven harness; in the app the error shows in the source list. Uncaught errors now fail the step that raised them, so a real one will show up. | — |

Slow, probably network: F3 (CCloud 1080p of The End of Oak Street) took 11.8 s to the first
frame once.

## Fixed (2026-11-05/06)

| Found by | Bug | Cause | Fix |
|---|---|---|---|
| U1 | A double tap on a poster opened the title page twice. | Each tap called `_openDetail`, which pushed a page every time. | A repeat open of the same title within 0.8 s is ignored (`composition.dart`). U1 passes; U4 (re-opening a title) still passes. |
| P38 | A slow but working server (~15 s to connect) failed with "origin did not answer within 8 s". | Both probe attempts waited 8 s. | The retry waits 2.5x longer (20 s by default); a dead origin still fails (`range_support_probe.dart`, with a test). |
| P35, P34 | PGS subtitles cannot be shown; Dolby Vision 10 (AV1) has no video. | The Apple engine's FFmpeg 6.0 is built without `pgssub` and does not map the `dav1` tag. | `pgssub` added to the decoder list (`build_libmpv_ios_sim.sh`), `dav1` → AV1 added to `ios_metal_ffmpeg.patch`. Engine rebuilt (arm64 + x86_64) and packaged; P35 (PGS selects, `hdmv_pgs_subtitle`) and P34 (4K AV1 Dolby Vision 10) pass. |
| P18 | A file that ends early (cut off, partly downloaded) played ~4 s, then stayed on "buffering" forever. | The cache gate only counted "at the end" when the buffer reached the container's stated duration; a cut-off file still claims its full length. | The gate also ends when mpv's `demuxer-cache-state` says the demuxer reached EOF (`buffering_model.dart`, `media_kit_playback_controller.dart`). P18 now ends cleanly. |
| P6–P53 | "The streaming engine failed to start" after a few videos; every later video failed until restart. | With cache "Minimal" the cache cleaner deleted a seek window folder (`aria2-window-…`) that had just been created for the playing stream; closing that window then failed on the missing folder and was reported as the engine failing. | The cleaner leaves window folders alone while any stream is open (`cache_budget.dart`); removing an already-gone window folder is not a failure (`aria2_window.dart`). |

## Open, investigated 2026-11-05

| Step | What happens | Cause | Fix needed |
|---|---|---|---|
| P12, P15 | HLS started slowly: FFmpeg loaded all 24 playlists of Apple's example before playing (FFmpeg trac #2886). | — | **Fixed (fast start, `hls_start.dart`):** the app reads the master playlist, picks the highest-bandwidth variant (mpv's own default) and opens an mpv EDL file joining it with its audio group's renditions (each a selectable audio track); subtitle renditions are added as external subtitles; live streams and media playlists play as before. Apple's example now opens 3 playlists instead of 24; with the network free P15 started in 7.8 s (was: no start in 30–60 s). |
| P15 | After the test gives up on a slow HLS open, the next video waits for that open to finish. | Closing a session does not abort mpv's in-flight network open. | Abort the open when the session closes (to be designed). |
| P12 | No HLS stream on the list has two languages in one audio group. | Apple's example has one track per audio group (by codec), so one variant carries one audio track; this is correct HLS behaviour. | Needs a different test stream. |
| (found by the uncaught-error check) | "PlaybackController has no open media" thrown uncaught when a video is closed while still opening. | `AudioDeviceKeepAlive.release` paused a controller that never opened media. | **Fixed:** such a controller is disposed instead of kept (`audio_device_keep_alive.dart`, with a test). |
| P32, P40 | iPhone 4K60 DV MOV (145 MB) and TrueHD Atmos M2TS (203 MB) do not reach 1 s in 30 s. | Large first reads on this connection (MOV index at the end of the file). | Re-check on a faster link before treating as a bug. |
| CCloud | Many CCloud links are dead or too slow from this Mac. | Their `peer.tci.cdn…dl150m.info` host does not answer over Wi-Fi at all and redirects to a ~1 Mbit/s "offload" server over the VPN. | Source-side. The test now speed-tests every link (1 MB in ≤ 4 s) and names dead/slow ones; CCloud has no 4K among its popular movies. |
