import 'dart:async';

import 'package:core/core.dart';

import 'content_source_failure.dart';
import 'provider_http.dart';

/// Routes metadata and scores through the same checked server doors.
final class MetadataRoutes {
  MetadataRoutes(this.table, this.http, {this.onFailed});
  final RouteTable table;
  final ProviderHttp http;
  final void Function(String target, String route)? onFailed;

  Future<Object?> getJson(Uri uri) async {
    Object? last;
    final routes = table.routesFor(metaTarget);
    for (final route in routes) {
      final base = Uri.parse(route);
      final suffix = switch (uri.path) {
        final path when path.startsWith('$cataloguePath/') => path.substring(
          cataloguePath.length,
        ),
        final path when path.startsWith('/3/') => path.substring(2),
        _ => null,
      };
      final target = base.replace(
        path: suffix == null ? uri.path : '${base.path}$suffix',
        query: uri.hasQuery ? uri.query : null,
      );
      try {
        final json = await http
            .getJson(target)
            .timeout(const Duration(seconds: 15));
        if (json is! Map) throw const ContentSourceFailure.invalidResponse();
        table.confirm(metaTarget, route);
        return json;
      } on ContentSourceFailure catch (error) {
        if (error.code == 'provider.not_found') rethrow;
        last = error;
        if (error.code == 'provider.unavailable' &&
            error.cause is int &&
            (error.cause as int) < 500) {
          continue;
        }
      } on TimeoutException catch (error) {
        last = error;
      }
      if (onFailed != null) {
        onFailed!(metaTarget, route);
      } else {
        table.markFailed(metaTarget, route);
      }
    }
    throw last ?? const ContentSourceFailure.network();
  }
}
