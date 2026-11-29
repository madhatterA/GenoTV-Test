import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a personal key never reaches the log', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) => r.response.detachSocket(writeHeaders: false).then((s) => s.destroy()));
    final log = MemoryLogger();
    final table = RouteTable();
    await RouteRunner(table, logger: log).run([
      RouteCheck(
        target: 't',
        route: 'direct',
        url: Uri.parse('http://127.0.0.1:${server.port}/x?api_key=SECRETKEY'),
        rule: (_) => true,
      ),
    ]);
    expect(table.stateOf('t', 'direct').result, RouteResult.noAnswer);
    expect(log.records.map((r) => r.toString()).join('\n'), isNot(contains('SECRETKEY')));
  });
}
