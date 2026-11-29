import 'package:core/core.dart';

/// Stands in for Flutter's `debugPrint`/`kDebugMode` in the PlayTorrio
/// scrapers so their messages go to the app logger (CLAUDE.md: no print).
AppLogger? ptLogger;

const bool kDebugMode = true;

/// One line per message: the scrapers print expected timeouts and server
/// refusals with their stack or body, which buried real errors (APP-14).
void debugPrint(String? message, {int? wrapWidth}) {
  if (message == null) return;
  final lines = message.trimRight().split('\n');
  final more = lines.length > 1 ? ' (+${lines.length - 1} lines)' : '';
  ptLogger?.debug('[PlaytorrioDirect] ${lines.first}$more');
}
