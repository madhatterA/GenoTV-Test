// What the user reads about a failed source. The app reads remote streams through its own loopback relay,
// so an engine error names the relay ("Failed to open http://127.0.0.1:43215/..."); the user needs the real
// link and what its server answered. The log keeps the original failure.
import 'package:core/core.dart';

final _relay = RegExp(r'https?://(?:127\.0\.0\.1|localhost|\[::1\]):\d+/\S*');
final _status = RegExp(r'returned (\d{3})');

/// The same failure code and message with a cause fit for the user: [originNote] (what the origin answered,
/// from the transport) or the failure's text with every relay URL replaced by [origin] (host and path, no
/// query). An open or unreachable failure with an [originNote] reads as unreachable. [failure] itself when
/// there is nothing to change.
AppFailure originFailure(AppFailure failure, {required Uri origin, String? originNote}) {
  final text = '${failure.cause}';
  final real = origin.hasAuthority ? '${origin.host}${origin.path}' : '$origin';
  if (originNote != null &&
      (failure.code == 'playback.source.unreachable' || failure.code == 'playback.open.failed')) {
    return _UserFailure('playback.source.unreachable', 'The media source became unreachable', originNote, failure);
  }
  if (_relay.hasMatch(text)) {
    return _UserFailure(failure.code, failure.message, text.replaceAll(_relay, real), failure);
  }
  // A ranged probe the server refused: say which server.
  final status = failure.code == 'transport.http.unreachable' && origin.hasAuthority
      ? _status.firstMatch(text)?.group(1)
      : null;
  if (status != null) {
    return _UserFailure(failure.code, failure.message, '${origin.host} answered HTTP $status ($text)', failure);
  }
  return failure;
}

final class _UserFailure extends AppFailure {
  _UserFailure(String code, String message, String cause, AppFailure original)
    : super(code: code, message: message, cause: cause, stack: original.stack);
}
