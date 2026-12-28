import 'route_table.dart';

const metaTarget = 'meta';
const imgTarget = 'img';
const imageRouteAttemptTimeout = Duration(seconds: 12);
const trendingRefreshInterval = Duration(hours: 12);
const cataloguePath = '/api/catalogue';
const builtInMetaRoute = 'https://meta.genotv.net$cataloguePath';
const directMetaRoute = 'https://direct.genotv.net$cataloguePath';
const imageRoutes = <String>['https://img.genotv.net'];

/// Returns `true` when [host] is a GenoTV / Cloudflare / Direct endpoint that
/// must use HTTP/1.1 `Connection: close` (`persistentConnection = false`) to
/// avoid Iran-ISP per-flow byte-cap stalls (`research/iran-network.md`).
bool isGenoCloseConnectionHost(String host) {
  final lower = host.toLowerCase();
  return lower == 'genotv.net' || lower.endsWith('.genotv.net');
}

Uri tmdbImage(String path, String size) =>
    Uri.parse('https://img.genotv.net/t/p/$size$path');

Uri imageRouteUri(String route, String path) {
  return Uri.parse(route).replace(path: path, query: null);
}

List<String> metadataRoutes(Uri? override) {
  final custom = override != null ? metadataApi(override).toString() : null;
  final isBuiltIn =
      custom == null ||
      custom == builtInMetaRoute ||
      custom == directMetaRoute ||
      override?.host == 'meta.genotv.net' ||
      override?.host == 'direct.genotv.net';
  return [
    if (!isBuiltIn && custom != null) custom,
    builtInMetaRoute,
    directMetaRoute,
  ];
}

Uri metadataApi(Uri base) {
  final path = base.path.replaceAll(RegExp(r'/+$'), '');
  return base.replace(
    path: path.isEmpty || path == '/3' ? cataloguePath : path,
  );
}

/// Known working routes precede untested and failed routes.
List<String> orderedRoutes(
  RouteTable table,
  String target,
  List<String> defaults,
) => table.has(target) ? table.routesFor(target) : defaults;
