# media_kit 1.2.6 portable debug reference-cache fix

Pinned source: pub.dev media_kit 1.2.6 (MIT); runtime source, assets and metadata copied unchanged except `lib/src/player/native/utils/native_reference_holder.dart`.

The upstream debug holder persists a raw native buffer address in a PID-only file. Windows reuses PIDs; a later process dereferences a dead allocation before mpv opens any media. The app and playback package select this local copy, as they already do for media_kit_video. No dependency/version change.

The cache now includes the Dart VM birth time, read from the local VM service getVM response. VM birth time stays stable across hot-restart, including unauthenticated/fixed-port services. A debug process without an available VM service uses a fresh UUID and never recovers disk pointers. Release/profile behavior remains upstream (holder disabled). This is shared Dart code on every native platform; no engine, libass or fixture change.

The `getVM` lookup validates the process ID and start time, bounds each request,
and closes the service client. A failed lookup logs the error and allocates a fresh buffer.
