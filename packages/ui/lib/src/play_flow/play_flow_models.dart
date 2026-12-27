import 'package:contracts/contracts.dart';

/// State of one provider row in [PlaySourceScreen]'s provider list.
enum UiProviderState { idle, loading, ready, failed }

/// One provider row: caller-supplied display data only, no repository or
/// resolving logic (`ui_media.dart` header rule).
class UiProviderOption {
  const UiProviderOption({
    required this.id,
    required this.name,
    required this.state,
    this.subtitle,
    this.message,
    this.progress,
    this.needsLogin = false,
    this.unreachable = false,
  });

  final String id;
  final String name;

  /// Optional compact secondary label (e.g. alternate/new brand name).
  final String? subtitle;
  final UiProviderState state;

  /// Shown under the provider name — e.g. a failure reason or an
  /// auth-required prompt such as "MovieJavan login is not set up yet.".
  final String? message;

  /// 0..1 while loading, for a provider that reports how far along it is
  /// (Playtorrio Direct: sites answered); null shows the plain orb.
  final double? progress;

  /// The provider failed because the user is not signed in: its row offers Login.
  final bool needsLogin;

  /// The route checks found every host of this provider blocked: the row is
  /// marked before it is picked (it can still be tried).
  final bool unreachable;
}

/// The stream list panel's state, driven entirely by the caller.
sealed class UiStreamList {
  const UiStreamList();
}

/// No provider has been picked yet.
class UiStreamListNone extends UiStreamList {
  const UiStreamListNone();
}

class UiStreamListLoading extends UiStreamList {
  const UiStreamListLoading({this.progress});

  /// 0..1 when the provider reports progress; null shows the plain orb.
  final double? progress;
}

class UiStreamListFailed extends UiStreamList {
  const UiStreamListFailed(this.message, {this.needsLogin = false});

  final String message;

  /// The failure is a missing sign-in: the panel offers Login instead of Retry.
  final bool needsLogin;
}

/// What the link check found for one stream (Playtorrio Direct, CCloud).
enum StreamHealth { checking, works, dead }

class UiStreamListReady extends UiStreamList {
  const UiStreamListReady(
    this.streams, {
    this.health = const {},
    this.loadingMore = false,
  });

  final List<SourceSpec> streams;

  /// Check result per stream, keyed by the stream's address (`spec.uri.toString()`).
  /// Empty for providers whose links are not checked.
  final Map<String, StreamHealth> health;

  /// True while additional incremental batches for this provider are still
  /// arriving in the background.
  final bool loadingMore;
}
