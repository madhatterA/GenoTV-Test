import 'package:ui/src/l10n_gen/app_strings_fa.dart';
import 'package:ui/src/l10n_gen/app_strings_en.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

final class _UnknownFailure extends AppFailure {
  const _UnknownFailure()
    : super(code: 'future.failure.code', message: 'future failure');
}

void main() {
  test('every registered contract code has a distinct specific message', () {
    final failures = <AppFailure>[
      for (final code in knownFailureCodes) _CodeFailure(code),
    ];
    final messages = failures
        .map((failure) => messageForFailure(failure, strings: AppStringsEn()))
        .toList();
    // Local transport failures are part of the composed error surface too.
    expect(failures, hasLength(35));
    expect(messages.toSet(), hasLength(messages.length));
    expect(messages, everyElement(isNot(contains('Something went wrong'))));
  });

  test('every contract failure code has its own message', () {
    const cause = 'x';
    final contractFailures = <AppFailure>[
      const TransportFailure.httpNoRangeSupport(cause: cause),
      const TransportFailure.httpValidatorChanged(),
      const TransportFailure.httpUnreachable(cause: cause),
      const TransportFailure.rangeUnsatisfiable(),
      const TransportFailure.torrentNoMetadata(),
      const TransportFailure.torrentNoPeers(),
      const TransportFailure.torrentStalled(),
      const TransportFailure.torrentFileError(cause: cause),
      const TransportFailure.torrentFileNotFound(),
      const TransportFailure.engineUnavailable(cause: cause),
      const PlaybackFailure.openFailed(cause: cause),
      const PlaybackFailure.decodeFailed(cause: cause),
      const PlaybackFailure.engineCrashed(cause: cause),
      const PlaybackFailure.surfaceUnavailable(cause: cause),
      const PlaybackFailure.sourceUnreachable(cause: cause),
      const PlaybackFailure.unsupportedCodec(codec: 'x'),
      const PlaybackFailure.trackSelectionFailed(trackId: 'x'),
      PlaybackFailure.subtitleLoadFailed(uri: Uri(), cause: cause),
      const PlatformFailure.unsupported(),
      const PlatformFailure.permissionDenied(),
      const PlatformFailure.displaySwitchFailed(cause: cause),
      const PlatformFailure.audioDeviceLost(),
      const PlatformFailure.probeFailed(cause: cause),
      const PersistenceFailure.openFailed(cause: cause),
      const PersistenceFailure.migrationFailed(cause: cause),
      const PersistenceFailure.writeFailed(cause: cause),
      const PersistenceFailure.corrupt(),
    ];
    for (final failure in contractFailures) {
      expect(knownFailureCodes, contains(failure.code));
    }
  });

  test('surface unavailable has its own en and fa message', () {
    const failure = PlaybackFailure.surfaceUnavailable(cause: 'x');
    final en = messageForFailure(failure, strings: AppStringsEn());
    final fa = messageForFailure(failure, strings: AppStringsFa());
    expect(en, contains('video output'));
    expect(fa, isNot(en));
    expect(fa, isNot(contains('playback.surface')));
  });

  test('unknown codes retain the raw code and invoke the warning hook', () {
    String? warned;
    final message = messageForFailure(
      const _UnknownFailure(),
      strings: AppStringsEn(),
      onUnknown: (code, _) => warned = code,
    );
    expect(message, contains('future.failure.code'));
    expect(warned, 'future.failure.code');
  });
}

final class _CodeFailure extends AppFailure {
  _CodeFailure(String code) : super(code: code, message: code);
}
