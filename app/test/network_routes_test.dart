import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/route_checker.dart';

void main() {
  test('the page data: names, labels, results and the route in use', () {
    final when = DateTime.utc(2026, 11, 15, 9);
    final table = RouteTable(now: () => when)
      ..define(metaTarget, ['https://p.example', 'https://q.example'])
      ..define('hostinnegar.com', ['direct', 'proxy'])
      ..define('windowsdiba.info', ['direct', 'proxy'])
      ..define('other.example', ['direct', 'proxy'])
      ..record(metaTarget, 'https://p.example', RouteResult.blocked)
      ..record(metaTarget, 'https://q.example', RouteResult.working, ms: 90)
      ..record('hostinnegar.com', 'direct', RouteResult.working, ms: 40);

    final targets = networkRoutes(
      table,
      {'source-a': {'hostinnegar.com', 'windowsdiba.info'}},
      {'source-a': 'Source A'},
    );
    final byId = {for (final t in targets) t.id: t};

    final meta = byId[metaTarget]!;
    expect([for (final r in meta.rows) r.label], ['q.example', 'p.example']);
    expect(meta.rows.first.inUse, isTrue);
    expect(meta.rows.first.ms, 90);
    expect(meta.rows.last.result, UiRouteResult.blocked);
    expect(meta.rows.last.inUse, isFalse);

    expect(byId['hostinnegar.com']!.name, 'Source A · hostinnegar.com');
    expect(byId['windowsdiba.info']!.name, 'Source A · windowsdiba.info');
    expect(byId['other.example']!.name, 'other.example');
    expect(byId['other.example']!.rows.first.result, UiRouteResult.untested);
    expect(byId['hostinnegar.com']!.rows.first.checkedAt, when);
  });

  test('nothing is in use when every route of a target is blocked', () {
    final table = RouteTable()
      ..define('h', ['direct', 'proxy'])
      ..record('h', 'direct', RouteResult.blocked)
      ..record('h', 'proxy', RouteResult.noAnswer);
    final rows = networkRoutes(table, {}, {}).single.rows;
    expect(rows.where((r) => r.inUse), isEmpty);
  });
}
