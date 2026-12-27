/// The single cross-Part interface surface, its fakes and its contract test suites.
///
/// Owned by Part 01. See `planning/part-01-*/PART.md`.
library;

export 'src/media/byte_range.dart';
export 'src/media/media_item.dart';
export 'src/media/source_spec.dart';
export 'src/playback/engine_properties.dart';
export 'src/playback/media_info.dart';
export 'src/playback/playback_controller.dart';
export 'src/playback/playback_event.dart';
export 'src/playback/playback_failure.dart';
export 'src/playback/playback_state.dart';
export 'src/playback/track.dart';
export 'src/playback/video_surface.dart';
export 'src/persistence/favourites_repository.dart';
export 'src/persistence/next_up_repository.dart';
export 'src/persistence/persistence_failure.dart';
export 'src/persistence/playback_progress.dart';
export 'src/persistence/progress_repository.dart';
export 'src/persistence/stream_library_repository.dart';
export 'src/persistence/transport_state_repository.dart';
export 'src/platform/app_update.dart';
export 'src/platform/audio_output.dart';
export 'src/platform/audio_plan.dart';
export 'src/platform/display_mode.dart';
export 'src/platform/platform_capabilities.dart';
export 'src/platform/platform_failure.dart';
export 'src/provider/source_provider.dart';
export 'src/transport/download_retention.dart';
export 'src/transport/source_status.dart';
export 'src/transport/stream_source.dart';
export 'src/transport/transport_failure.dart';
export 'src/transport/transport_options.dart';
export 'src/transport/transport_stats.dart';
