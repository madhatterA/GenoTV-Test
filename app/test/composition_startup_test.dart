import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/composition.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('create() completes with a 2,000-file picture folder without listing it', () async {
    final root = Directory.systemTemp.createTempSync('startup_pictures_');
    addTearDown(() => root.deleteSync(recursive: true));
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (call) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), null));
    messenger.setMockMethodCallHandler(
      const MethodChannel('platform_services'),
      (call) async => call.method.startsWith('display.')
          ? {
              'supported': true,
              'choices': {'': 'Default'},
              'selected': '',
            }
          : null,
    );

    // The folder the app will use, filled before it starts: 2,000 small pictures and two sparse 120 MB files,
    // which together pass the 200 MB limit. A trim at start-up (the old behaviour) would delete the oldest.
    final cache = await AppPaths(logger: MemoryLogger()).cache;
    final folder = Directory('${cache.path}/artwork')..createSync(recursive: true);
    for (var i = 0; i < 2000; i++) {
      File('${folder.path}/small$i').writeAsBytesSync([1, 2, 3]);
    }
    for (final name in ['big-old', 'big-new']) {
      final f = File('${folder.path}/$name')..createSync();
      final raf = f.openSync(mode: FileMode.write)..truncateSync(120 * 1024 * 1024);
      raf.closeSync();
    }
    File('${folder.path}/big-old').setLastModifiedSync(DateTime(2020));

    final composition = await AppComposition.create();
    addTearDown(composition.dispose);

    expect(folder.listSync(), hasLength(2002), reason: 'nothing was trimmed before the first frame');
    // No route check ran in create(): every route is still untested and routes.json was not written.
    final table = composition.routeChecker.table;
    expect(table.targets, containsAll(['meta', 'img']));
    for (final target in table.targets) {
      for (final route in table.routesFor(target)) {
        expect(table.stateOf(target, route).result, RouteResult.untested);
      }
    }
    final support = await AppPaths(logger: MemoryLogger()).support;
    expect(File('${support.path}/routes.json').existsSync(), isFalse);
  });
}
