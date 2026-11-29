import 'dart:typed_data';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/torrent/lt_ffi_session.dart';

DynamicLibrary _lib() => DynamicLibrary.open(
  '${Directory.current.path}/macos/libs/libtransport_lt_shim.dylib',
);

void main() {
  late List<int> state;

  test('saveState returns bytes after a session with DHT on', () async {
    final session = LtFfiSession(library: _lib());
    addTearDown(session.dispose);
    session.applySettings({'enable_dht': '1'});
    state = session.saveState();
    await session.dispose();
    expect(state, isNotEmpty);
  });

  test('a session created with saved state starts', () async {
    final session = LtFfiSession(
      library: _lib(),
      state: Uint8List.fromList(state),
    );
    addTearDown(session.dispose);
    expect(session.error, isEmpty);
    expect(session.setting('enable_dht'), isNotEmpty);
    await session.dispose();
  });

  test('corrupt state: session starts without it and reports why', () async {
    final session = LtFfiSession(
      library: _lib(),
      state: Uint8List.fromList([1, 2, 3, 4]),
    );
    addTearDown(session.dispose);
    expect(session.error, contains('dht state ignored'));
    expect(session.setting('enable_dht'), isNotEmpty);
    await session.dispose();
  });
}
