# cast

Chromecast and DLNA casting for the app. Vendored fork of `dart_cast`.

- Upstream: https://github.com/abdelaziz-mahdy/dart_cast
- Pinned commit: `fc53c72cd84af8b4b7253e506741a7efd87ecbf5` (pubspec 0.7.5)
- Licence: MIT, see `LICENSE`.

This fork retains device discovery, sessions, the media proxy, HLS support, and the
Chromecast and DLNA protocol implementations. GenoTV handles AirPlay through its
native platform integration.

Edits against upstream, all to satisfy the repo's `analysis_options.yaml`: unawaited futures
wrapped in `unawaited(...)`, two `ignore: prefer_initializing_formals` comments, package name
`cast` (entry file stays `lib/dart_cast.dart` so upstream diffs stay readable), and AirPlay mentions in comments removed.
