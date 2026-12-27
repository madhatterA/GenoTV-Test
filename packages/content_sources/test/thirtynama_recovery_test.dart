import 'dart:async';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

const _movie = MediaItem(
  id: 'fixture',
  kind: MediaKind.movie,
  title: 'Movie',
  imdbId: 'tt100',
);
const _success = {
  'success': true,
  'result': {
    'download': [
      {'dl': 'https://example.invalid/title.mp4'},
    ],
  },
};
const _approved = {
  'success': true,
  'result': {'usertoken': 'FAKE_SESSION'},
};

class _Fake extends ProviderHttp {
  final poll = Completer<Object?>();
  int polls = 0;
  Object? stream = {'success': false};
  Object? download = _success;
  String? session;
  final List<(String path, bool idempotent)> calls = [];
  Completer<void>? streamGate;
  Completer<void>? downloadGate;
  final Completer<void> streamEntered = Completer<void>();
  final Completer<void> downloadEntered = Completer<void>();

  @override
  Future<Object?> postForm(
    Uri uri,
    Map<String, String> form, {
    Map<String, String> headers = const {},
    List<String>? setCookies,
    bool redactLastPathSegment = false,
    bool idempotent = false,
    RequestCancelToken? cancel,
  }) async {
    calls.add((uri.path, idempotent));
    if (uri.path.contains('/qrcode/')) {
      return {
        'result': {'code': 'FAKE_QR'},
      };
    }
    if (uri.path.contains('/qrlogin/')) {
      polls++;
      return poll.future;
    }
    session = headers['c-token'];
    if (uri.path.contains('/full_search/')) {
      return {
        'success': true,
        'result': {
          'title': {
            'posts': [
              {'id': '1', 'imdb_id': 'tt100'},
            ],
          },
        },
      };
    }
    if (uri.path.contains('/stream/')) {
      if (!streamEntered.isCompleted) streamEntered.complete();
      if (streamGate != null) await streamGate!.future;
      final result = stream;
      if (result is ContentSourceFailure) throw result;
      return result;
    }
    if (uri.path.contains('/download/')) {
      if (!downloadEntered.isCompleted) downloadEntered.complete();
      if (downloadGate != null) await downloadGate!.future;
      final result = download;
      if (result is ContentSourceFailure) throw result;
      return result;
    }
    return const {'success': false};
  }
}

void main() {
  late _Fake fake;
  late ThirtyNamaProvider provider;
  late MemoryLogger logger;
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('login-fixture-');
    addTearDown(() => dir.delete(recursive: true));
    fake = _Fake();
    logger = MemoryLogger();
    provider = ThirtyNamaProvider(
      http: fake,
      logger: logger,
      sessionFile: File('${dir.path}/session.json'),
    );
    addTearDown(provider.dispose);
  });
  test(
    'one slow poll saves once and immediate partial resolve sees new session',
    () async {
      final login = await provider.startQrLogin();
      final a = provider.pollQrLogin(login.code);
      final b = provider.pollQrLogin(login.code);
      fake.poll.complete(_approved);
      expect(await Future.wait([a, b]), [true, true]);
      expect(fake.polls, 1);
      expect(await provider.resolve(_movie), hasLength(1));
      expect(fake.session, 'FAKE_SESSION');
      expect(logger.records.join(), isNot(contains('FAKE_')));
    },
  );
  test('sign-out wins over a late approval', () async {
    final login = await provider.startQrLogin();
    final pending = provider.pollQrLogin(login.code);
    await provider.signOut();
    fake.poll.complete(_approved);
    expect(await pending, isFalse);
    expect(await provider.signedIn, isFalse);
  });
  test('cancelled or replaced poll cannot save an old response', () async {
    final login = await provider.startQrLogin();
    final pending = provider.pollQrLogin(login.code);
    await provider.startQrLogin();
    fake.poll.complete(_approved);
    expect(await pending, isFalse);
    expect(await provider.signedIn, isFalse);
  });
  test('failed QR POST never reveals the code', () async {
    final local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => local.close(force: true));
    local.listen((r) async {
      if (r.uri.path.contains('/qrcode/')) {
        r.response.write('{"result":{"code":"FAKE_QR"}}');
      } else {
        r.response.statusCode = 401;
      }
      await r.response.close();
    });
    ProviderHttp.requestLog = logger;
    addTearDown(() => ProviderHttp.requestLog = null);
    final target = ThirtyNamaProvider(
      http: ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null)),
      logger: logger,
      actionUrl: Uri.parse('http://127.0.0.1:${local.port}/action'),
      sessionFile: provider.sessionFile,
    );
    addTearDown(target.dispose);
    final login = await target.startQrLogin();
    await expectLater(
      target.pollQrLogin(login.code),
      throwsA(isA<ContentSourceFailure>()),
    );
    expect(logger.records, isNotEmpty);
    expect(logger.records.join().contains(login.code), isFalse);
  });
  test(
    'resolver distinguishes denied, invalid and transient outcomes',
    () async {
      Future<void> fails(String code) => expectLater(
        provider.resolve(_movie),
        throwsA(
          isA<ContentSourceFailure>().having((e) => e.code, 'code', code),
        ),
      );
      await fails('provider.auth_required');
      await writeSession(provider.sessionFile, {
        'access_token': 'FAKE_SESSION',
      });
      fake.download = {'success': false};
      await fails('provider.unavailable');
      fake.stream = {'success': false, 'code': 'subscription_required'};
      await fails('provider.subscription_required');
      fake.stream = {'success': false, 'code': 'invalid_token'};
      await fails('provider.auth_required');
      fake.stream = const ContentSourceFailure.network();
      await fails('provider.network');
      expect(await provider.signedIn, isTrue);
      fake.download = _success;
      expect(await provider.resolve(_movie), hasLength(1));
      fake.stream = const ContentSourceFailure.authRequired('denied', 403);
      fake.download = {'success': false};
      await fails('provider.access_blocked');
    },
  );

  test(
    '30nama marks read-only POSTs idempotent, runs stream+download concurrently, and emits early partial batch',
    () async {
      await writeSession(provider.sessionFile, {'access_token': 'FAKE_SESSION'});
      fake.stream = {
        'success': true,
        'result': {
          'file': {
            'source': [
              {'auto': 'https://cdn.example/master.m3u8', 'label': '1080p'},
            ],
          },
        },
      };
      fake.download = _success;
      fake.streamGate = Completer<void>();
      fake.downloadGate = Completer<void>();

      final partials = <List<SourceSpec>>[];
      final pending = provider.resolveIncremental(
        _movie,
        onPartial: partials.add,
      );

      // Both stream and download POSTs enter concurrently before either finishes.
      await Future.wait([
        fake.streamEntered.future,
        fake.downloadEntered.future,
      ]).timeout(const Duration(seconds: 2));

      // Complete stream first: HLS partial emits before download completes.
      fake.streamGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(partials, hasLength(1));
      expect(partials.single.single.kind, SourceKind.hlsUrl);

      // Complete download: full merged result includes both HLS and HTTP.
      fake.downloadGate!.complete();
      final all = await pending;
      expect(all, hasLength(2));
      expect(partials, hasLength(2));

      // Verify idempotent flags: all read-only lookups true; QR login stays false.
      expect(
        fake.calls.where((c) => c.$1.contains('/full_search/')).single.$2,
        isTrue,
      );
      expect(
        fake.calls.where((c) => c.$1.contains('/stream/')).single.$2,
        isTrue,
      );
      expect(
        fake.calls.where((c) => c.$1.contains('/download/')).single.$2,
        isTrue,
      );
      await provider.startQrLogin();
      expect(
        fake.calls.where((c) => c.$1.contains('/qrcode/')).single.$2,
        isFalse,
      );
    },
  );
}
