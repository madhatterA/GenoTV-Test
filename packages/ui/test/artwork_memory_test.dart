import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

Future<Uint8List> _png(int w, int h) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(
    ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    ui.Paint()..color = const ui.Color(0xFF336699),
  );
  final image = await recorder.endRecording().toImage(w, h);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

Future<ui.Image> _resolve(ImageProvider provider) {
  final done = Completer<ui.Image>();
  final stream = provider.resolve(ImageConfiguration.empty);
  late ImageStreamListener listener;
  listener = ImageStreamListener((info, _) {
    stream.removeListener(listener);
    done.complete(info.image);
  }, onError: done.completeError);
  stream.addListener(listener);
  return done.future;
}

void main() {
  testWidgets('a row of 12 posters decodes at display size, not full size', (
    tester,
  ) async {
    final bytes = (await tester.runAsync(() => _png(1000, 1500)))!;
    final cache = PaintingBinding.instance.imageCache..clear();
    // Test image cache must hold the full-size decodes to measure them.
    cache.maximumSizeBytes = 1 << 30;
    // Distinct provider per poster, as a real row has 12 different posters.
    List<ImageProvider> row() => <ImageProvider>[
      for (var i = 0; i < 12; i++) MemoryImage(Uint8List.fromList(bytes)),
    ];
    Future<int> decodedBytes(ImageProvider Function(ImageProvider) wrap) async {
      cache.clear();
      for (final p in row()) {
        await tester.runAsync(() => _resolve(wrap(p)));
      }
      return cache.currentSizeBytes;
    }

    final before = await decodedBytes((p) => p);
    // 160 logical px wide poster at DPR 2.
    final after = await decodedBytes((p) => ArtworkView.sized(p, 160, 2));
    // ignore: avoid_print
    print('ch01-p06 decoded bytes, 12 posters: before=$before after=$after');
    expect(ArtworkView.decodeWidth(160, 2), 350);
    expect(after, lessThan(before ~/ 8));
    cache.clear();
    cache.maximumSizeBytes = 100 << 20;
  });

  testWidgets('hero pre-load never raises the image-cache limit', (
    tester,
  ) async {
    final bytes = (await tester.runAsync(() => _png(40, 20)))!;
    final cache = PaintingBinding.instance.imageCache..clear();
    const limit =
        20 * 1024 * 1024; // below one 4K picture: the old code raised it
    cache.maximumSizeBytes = limit;
    final items = <MediaItem>[
      for (var i = 0; i < 5; i++)
        MediaItem(
          id: 'h$i',
          title: 'H$i',
          kind: MediaKind.movie,
          artwork: Uri.parse('https://example.invalid/p$i.jpg'),
        ),
    ];
    await setLogicalSize(tester, const Size(1400, 900));
    await tester.pumpWidget(
      ArtworkResolverScope(
        resolver: (url) => MemoryImage(Uint8List.fromList(bytes)),
        child: MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: Scaffold(
            body: HomeScreen(
              viewModel: HomeViewModel(
                rows: <HomeRow>[HomeRow(title: 'Trending', items: items)],
              ),
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(cache.maximumSizeBytes, limit);
    cache.clear();
    cache.maximumSizeBytes = 100 << 20;
  });

  testWidgets('a picture seen once is read from disk, not fetched again', (
    tester,
  ) async {
    HttpOverrides.global = null; // flutter_test stubs HTTP with 400
    final bytes = (await tester.runAsync(() => _png(8, 8)))!;
    final dir = Directory.systemTemp.createTempSync('artwork-disk-');
    HttpServer? server;
    addTearDown(() async {
      RoutedNetworkImage.useDiskCache(null);
      await server?.close(force: true);
      dir.deleteSync(recursive: true);
    });
    var requests = 0;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server!.listen((request) {
        requests++;
        request.response
          ..headers.contentType = ContentType('image', 'png')
          ..add(bytes);
        request.response.close();
      });
      RoutedNetworkImage.useDiskCache(dir);
      final url = 'http://127.0.0.1:${server!.port}/poster.png';
      await _resolve(RoutedNetworkImage(url));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      PaintingBinding.instance.imageCache.clear();
      await _resolve(RoutedNetworkImage(url));
    });
    expect(requests, 1);
  });

  test(
    'useDiskCache only sets the folder; pruneDiskCache trims it, oldest first',
    () async {
      final dir = Directory.systemTemp.createTempSync('artwork-prune-');
      addTearDown(() {
        RoutedNetworkImage.useDiskCache(null);
        dir.deleteSync(recursive: true);
      });
      for (final name in ['old', 'new']) {
        File('${dir.path}/$name').createSync();
        (File('${dir.path}/$name').openSync(
          mode: FileMode.write,
        )..truncateSync(120 * 1024 * 1024)).closeSync();
      }
      File('${dir.path}/old').setLastModifiedSync(DateTime(2020));
      RoutedNetworkImage.useDiskCache(dir);
      expect(dir.listSync(), hasLength(2));
      await RoutedNetworkImage.pruneDiskCache();
      expect(dir.listSync().map((e) => e.path.split('/').last), ['new']);
    },
  );

  Future<HttpServer> serve(Uint8List bytes, void Function() onRequest) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) {
      onRequest();
      request.response
        ..headers.contentType = ContentType('image', 'png')
        ..add(bytes);
      request.response.close();
    });
    return server;
  }

  testWidgets(
    'a TMDB picture reached by two hosts is one file and one request',
    (tester) async {
      HttpOverrides.global = null;
      final bytes = (await tester.runAsync(() => _png(8, 8)))!;
      final dir = Directory.systemTemp.createTempSync('artwork-route-');
      HttpServer? server;
      addTearDown(() async {
        RoutedNetworkImage.useDiskCache(null);
        await server?.close(force: true);
        dir.deleteSync(recursive: true);
      });
      var requests = 0;
      await tester.runAsync(() async {
        server = await serve(bytes, () => requests++);
        RoutedNetworkImage.useDiskCache(dir);
        final port = server!.port;
        await _resolve(
          RoutedNetworkImage('http://127.0.0.1:$port/t/p/w342/abc.png'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        PaintingBinding.instance.imageCache.clear();
        await _resolve(
          RoutedNetworkImage('http://localhost:$port/other/t/p/w342/abc.png'),
        );
      });
      expect(requests, 1);
      expect(dir.listSync().whereType<File>(), hasLength(1));
    },
  );

  testWidgets(
    'the folder limit holds while pictures are written, oldest first',
    (tester) async {
      HttpOverrides.global = null;
      final bytes = (await tester.runAsync(() => _png(16, 16)))!;
      final dir = Directory.systemTemp.createTempSync('artwork-limit-');
      HttpServer? server;
      addTearDown(() async {
        RoutedNetworkImage.useDiskCache(null, maxBytes: 200 * 1024 * 1024);
        await server?.close(force: true);
        dir.deleteSync(recursive: true);
      });
      await tester.runAsync(() async {
        server = await serve(bytes, () {});
        RoutedNetworkImage.useDiskCache(dir, maxBytes: bytes.length * 2 + 10);
        await RoutedNetworkImage.pruneDiskCache(); // size known: empty
        for (final name in ['a', 'b', 'c']) {
          await _resolve(
            RoutedNetworkImage('http://127.0.0.1:${server!.port}/$name.png'),
          );
          await Future<void>.delayed(const Duration(milliseconds: 60));
        }
      });
      final files = dir.listSync().whereType<File>().toList();
      expect(files, hasLength(2));
      expect(
        files.fold<int>(0, (sum, f) => sum + f.lengthSync()),
        lessThanOrEqualTo(bytes.length * 2 + 10),
      );
    },
  );

  test('diskBytes counts the saved pictures; clearDisk deletes them', () async {
    final dir = Directory.systemTemp.createTempSync('artwork-clear-');
    addTearDown(() {
      RoutedNetworkImage.useDiskCache(null);
      dir.deleteSync(recursive: true);
    });
    File('${dir.path}/a').writeAsBytesSync(List.filled(1000, 1));
    File('${dir.path}/b').writeAsBytesSync(List.filled(500, 1));
    RoutedNetworkImage.useDiskCache(dir);
    expect(await RoutedNetworkImage.diskBytes(), 1500);
    expect(await RoutedNetworkImage.clearDisk(), 1500);
    expect(dir.listSync(), isEmpty);
    expect(await RoutedNetworkImage.diskBytes(), 0);
  });
}
