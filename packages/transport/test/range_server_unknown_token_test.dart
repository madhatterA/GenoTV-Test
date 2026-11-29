import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/server/fake_sparse_source.dart';
import 'package:transport/src/server/range_server.dart';

void main() {
  test('a request for a token closed moments ago is debug, a never-known token is a warning', () async {
    final logger = MemoryLogger();
    final server = await RangeServer.start(logger: logger);
    addTearDown(server.close);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final uri = server.register(FakeSparseSource(List.filled(1024, 1)), filename: 'a.mkv');
    server.unregister(uri);
    Future<int> get(Uri u) async => (await (await client.getUrl(u)).close()).statusCode;
    expect(await get(uri), HttpStatus.notFound);
    expect(logger.records.where((r) => r.message.contains('Unknown transport stream token')), isEmpty);
    expect(logger.records.where((r) => r.message.contains('Late request')).single.level, LogLevel.debug);
    final stranger = uri.replace(path: '/s/neverissuedtoken/a.mkv');
    expect(await get(stranger), HttpStatus.notFound);
    expect(
      logger.records.where((r) => r.message.contains('Unknown transport stream token')).single.level,
      LogLevel.warn,
    );
  });
}
