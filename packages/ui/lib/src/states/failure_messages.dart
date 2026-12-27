import 'package:core/core.dart';

import '../l10n_gen/app_strings.dart';
import '../l10n_gen/app_strings_en.dart';

typedef FailureWarning = void Function(String code, AppFailure failure);

final Map<String, String Function(AppStrings)> _messages =
    <String, String Function(AppStrings)>{
      'transport.http.no_range_support': (s) =>
          s.failure_transportHttpNoRangeSupport,
      'transport.http.validator_changed': (s) =>
          s.failure_transportHttpValidatorChanged,
      'transport.http.unreachable': (s) => s.failure_transportHttpUnreachable,
      'transport.range.unsatisfiable': (s) =>
          s.failure_transportRangeUnsatisfiable,
      'transport.torrent.no_metadata': (s) =>
          s.failure_transportTorrentNoMetadata,
      'transport.torrent.udp_blocked': (s) =>
          s.failure_transportTorrentUdpBlocked,
      'transport.torrent.no_peers': (s) => s.failure_transportTorrentNoPeers,
      'transport.torrent.stalled': (s) => s.failure_transportTorrentStalled,
      'transport.torrent.file_error': (s) =>
          s.failure_transportTorrentFileError,
      'transport.torrent.file_not_found': (s) =>
          s.failure_transportTorrentFileNotFound,
      'transport.engine.unavailable': (s) =>
          s.failure_transportEngineUnavailable,
      'transport.disk.insufficient_space': (s) =>
          s.failure_transportDiskInsufficient,
      'transport.memory.insufficient': (s) =>
          s.failure_transportMemoryInsufficient,
      'transport.local.not_found': (s) => s.failure_transportLocalNotFound,
      'transport.local.not_readable': (s) =>
          s.failure_transportLocalNotReadable,
      'transport.local.empty': (s) => s.failure_transportLocalEmpty,
      'transport.local.unsupported_uri': (s) =>
          s.failure_transportLocalUnsupportedUri,
      'playback.open.failed': (s) => s.failure_playbackOpenFailed,
      'playback.decode.failed': (s) => s.failure_playbackDecodeFailed,
      'playback.engine.crashed': (s) => s.failure_playbackEngineCrashed,
      'playback.surface.unavailable': (s) =>
          s.failure_playbackSurfaceUnavailable,
      'playback.source.unreachable': (s) => s.failure_playbackSourceUnreachable,
      'playback.unsupported.codec': (s) => s.failure_playbackUnsupportedCodec,
      'playback.track.selection_failed': (s) =>
          s.failure_playbackTrackSelectionFailed,
      'playback.subtitle.load_failed': (s) =>
          s.failure_playbackSubtitleLoadFailed,
      'platform.unsupported': (s) => s.failure_platformUnsupported,
      'platform.permission_denied': (s) => s.failure_platformPermissionDenied,
      'platform.display.switch_failed': (s) =>
          s.failure_platformDisplaySwitchFailed,
      'platform.audio.device_lost': (s) => s.failure_platformAudioDeviceLost,
      'platform.probe.failed': (s) => s.failure_platformProbeFailed,
      'storage.open_failed': (s) => s.failure_storageOpenFailed,
      'storage.migration_failed': (s) => s.failure_storageMigrationFailed,
      'storage.write_failed': (s) => s.failure_storageWriteFailed,
      'storage.corrupt': (s) => s.failure_storageCorrupt,
      'app.unexpected': (s) => s.failure_appUnexpected,
      'app.cancelled': (s) => s.failure_appCancelled,
    };

String messageForFailure(
  AppFailure failure, {
  AppStrings? strings,
  FailureWarning? onUnknown,
}) {
  final s = strings ?? AppStringsEn();
  if (_networkCodes.contains(failure.code)) {
    final detail = networkCauseDetail(failure.cause);
    if (detail != null) {
      if (RegExp(r'HTTP status (403|410)\b').hasMatch(detail)) {
        return s.failure_transportHttpExpired;
      }
      if (detail.startsWith('Connection reset') ||
          detail.startsWith('Connection timed out') ||
          detail.startsWith('Timed out:')) {
        return s.failure_transportHttpConnectionLost;
      }
    }
  }
  final message =
      _messages[failure.code] ??
      (failure.code == 'transport.disk.insufficient'
          ? (AppStrings s) => s.failure_transportDiskInsufficient
          : null);
  if (message != null) {
    return message(s);
  }
  onUnknown?.call(failure.code, failure);
  return s.failure_unknown(failure.code);
}

/// Optional technical diagnostic detail kept separate from the primary
/// user-facing message body (shown inside expandable error details / clipboard).
String? technicalDetailForFailure(AppFailure failure) =>
    _networkCodes.contains(failure.code)
        ? networkCauseDetail(failure.cause)
        : null;

Set<String> get knownFailureCodes => _messages.keys.toSet();

const Set<String> _networkCodes = <String>{
  'transport.http.unreachable',
  'playback.source.unreachable',
};

/// The exact reason a connection failed (DNS, refused, timeout, TLS, HTTP status), or null when the cause
/// carries nothing useful. The text is technical on purpose: it is what the user reports back.
String? networkCauseDetail(Object? cause) {
  while (cause is AppFailure) {
    cause = cause.cause;
  }
  if (cause == null) return null;
  final text = cause.toString();
  // By type name: the UI layer must not import dart:io.
  final type = cause.runtimeType.toString();
  if (type == 'HandshakeException' ||
      type == 'TlsException' ||
      type == 'CertificateException') {
    return 'TLS error: ${_osMessage(text)}';
  }
  if (type == 'TimeoutException') return 'Timed out: ${_osMessage(text)}';
  if (type == 'SocketException' || type == '_ConnectionException') {
    return _socketDetail(text);
  }
  if (type == 'HttpException') return 'HTTP error: ${_osMessage(text)}';
  final status = RegExp(r'returned (\d{3})').firstMatch(text);
  if (status != null) {
    return 'HTTP status ${status.group(1)} (${_osMessage(text)})';
  }
  if (text.contains('did not answer')) return 'Timed out: $text';
  return text;
}

String _osMessage(String text) => text.length > 160 ? text.substring(0, 160) : text;

String _socketDetail(String text) {
  final lower = text.toLowerCase();
  final host = RegExp(r"host lookup: '?([^'\s,)]+)").firstMatch(text)?.group(1);
  final target = host == null ? '' : ' ($host)';
  if (lower.contains('failed host lookup') ||
      lower.contains('no address associated') ||
      lower.contains('nodename nor servname')) {
    return 'DNS lookup failed$target: the server name could not be resolved';
  }
  if (lower.contains('connection refused')) {
    return 'Connection refused: nothing is listening on that port';
  }
  if (lower.contains('timed out') || lower.contains('timeout')) {
    return 'Connection timed out';
  }
  if (lower.contains('connection reset')) return 'Connection reset by the server';
  if (lower.contains('network is unreachable')) return 'Network is unreachable';
  return 'Network error: ${_osMessage(text)}';
}
