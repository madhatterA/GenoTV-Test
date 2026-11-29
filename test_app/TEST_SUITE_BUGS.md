# Test-suite bugs

Problems in the GenoTV Test suite itself (not in the app).

## Open

| Step | Problem | Notes |
|---|---|---|
| C4-movies, C4-tv (poster "..." menu) | After keyboard steps the hover "..." button does not appear when the test moves the mouse; it appears only after a mouse click. The step fails. | Not settled: an earlier full run passed C4, so this may also be an app bug (the app leaving keyboard mode only on a click, not a mouse move). The step now wakes the mouse, waits 2 s for the button and retries 3 times; still failing. |
| All steps on phones (2026-11-06) | iPhone and POCO ran the desktop keyboard/mouse driver (no GENOTV_DRIVER in the build): shortcuts, sidebar, hover menus and every Play-link step ("no menu entry home") failed. | Fixed: phones default to the touch driver; TV builds still pass `GENOTV_DRIVER=tv`. |
| A1 when started from the Test page | Waited 40 s for Home posters that were not on screen. | Fixed: a hand-started run goes Home first and reports launch time NOT RUN. |
| P4 on iOS | Expected software H.264; the iPhone decodes it in hardware (title says hardware). | Fixed: expects videotoolbox. |
| P35 PGS on iPhone | mpv selected the PGS track (sid=1) but the read 0.4 s later says sid=no. | Open: not traced; passes on macOS. |
| iOS log export | Exported logs go to the app's private Documents folder; the Files app shows no "GenoTV Test" folder, so the owner cannot reach them. | To do (owner 2026-11-06): on iOS save exports where the owner can open them (Downloads / a visible "GenoTV Test" folder in Files: `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace` in `test_app/ios/Runner/Info.plist`). Until then pull with `xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier com.genotv.videoPlayer.test`. |


## Fixed (2026-11-05)

| Step | Problem | Fix |
|---|---|---|
| B2, B3c and other wide-layout steps | The in-app run started at the app's default small window, where the sidebar becomes the menu pill. | Desktop runs switch to fullscreen with the app's Fullscreen setting, restored afterwards. |
| G11a | The action logger hid a driver counter the step reads (crash). | Steps read driver counters through `rawDriver`. |
| I5, U1, title-opening steps | After playback, Home row 0 is "Continue watching"; its cards resume the video instead of opening the title page. | Title steps use the first catalogue row (`titleRow()` / `firstTitle`). |
| I5 Farsi pass | The Test sidebar entry had only an English label. | Farsi label added. |
| C4 | Fixed 0.3 s wait for the hover button was too short. | Waits up to 2 s and retries. |
| P18 | The step's local web server ran on the app's main isolate, where the app's transport can block. | The server runs in its own isolate. |
| P17 | Time limit counted the video download. | Limit 30 s. |
| Play link "field missing" | The player's error page ("Unable to continue", left by the engine bug above) stayed on top; go-home did not know it. | go-home backs out of `error-icon` / `player-error-overlay` pages, using the page's own Back button when Esc does not reach it. |
| Playback checks | Went through the Play link page for every clip (slow, and blocked by the page's stuck states). | Checks open the app's player route directly; P4 still uses the Play link page. Cache "Minimal" during the run, players closed as soon as checked. |
| P6 | Expected software decoding of H.264 High 10; Apple VideoToolbox decodes it. | Apple devices expect `videotoolbox`. |
| P53 | MP3 check fell back to an AAC copy. | No backup for that clip. |
| H4, Play link | Typing set the field's text without focusing it, so Enter went to the last focused control (the menu) and nothing was submitted. | The field is focused first, like a click into it. H4 passes. |
| U1 | The double tap did not scroll the poster into view, so neither tap landed. | Double tap brings the target on screen first (like a single tap). |
| U5 | Counted the desktop's stream pane as a second play flow. | Counts provider lists only. U5 passes: no double flow (not an app bug). |
| All steps | An uncaught async error was not seen by the suite. | It now fails the step it happened in. |
