import 'dart:async';

import 'package:contracts/contracts.dart' hide StreamSource;
import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:http/http.dart' as http;
import 'package:core/core.dart';

import '../content_source_failure.dart';
import '../stream_values.dart';
import 'models/stream_model.dart';
import '../routed_http_client.dart';
import 'pt_runtime.dart';
import 'sites/a111477.dart';
import 'sites/bcine.dart';
import 'sites/cinejoy.dart';
import 'sites/cinesrc.dart';
import 'sites/cinesu.dart';
import 'sites/downloadeverything.dart';
import 'sites/dulo.dart';
import 'sites/flaxmovies.dart';
import 'sites/flystream.dart';
import 'sites/fourkhdhub.dart';
import 'sites/frame.dart';
import 'sites/fsharetv.dart';
import 'sites/fsonic.dart';
import 'sites/fsonline.dart';
import 'sites/hexa.dart';
import 'sites/hindmoviez.dart';
import 'sites/kisskh.dart';
import 'sites/lmscript.dart';
import 'sites/lookmovie.dart';
import 'sites/mapple.dart';
import 'sites/megasource.dart';
import 'sites/meowtv.dart';
import 'sites/movienight.dart';
import 'sites/movy.dart';
import 'sites/multiembed.dart';
import 'sites/nova.dart';
import 'sites/peestream.dart';
import 'sites/purstream.dart';
import 'sites/rivestream.dart';
import 'sites/vadapav.dart';
import 'sites/vidapi.dart';
import 'sites/vidcore.dart';
import 'sites/videasy.dart';
import 'sites/vidfast.dart';
import 'sites/vidgod.dart';
import 'sites/vidlink.dart';
import 'sites/vidrock.dart';
import 'sites/vidsrc.dart';
import 'sites/vidup.dart';
import 'sites/vidvault.dart';
import 'sites/vidzee.dart';
import 'sites/vixsrc.dart';
import 'sites/vuflix.dart';
import 'sites/xdownloader.dart';
import 'sites/xpass.dart';
import 'sites/zxcstream.dart';
import 'stream_scraper.dart';

/// PlayTorrio V3's built-in direct (HTTP) scrapers, copied from upstream
/// (GPL-3.0, owner 2026-10-10), run through its own ScraperManager.
class PlaytorrioDirectProvider implements SourceProvider {
  PlaytorrioDirectProvider({
    required this.logger,
    Map<String, String>? siteAddresses,
  }) : siteAddresses = siteAddresses ?? _siteAddresses {
    ptLogger = logger;
    // Same scrapers, same order as PlayTorrio's _registerBuiltInScrapers,
    // minus Knaben/TorrentGalaxy (torrents; the Torrents provider has them).
    for (final scraper in <StreamScraper>[
      A111477Scraper(),
      VadapavScraper(),
      FourKHDHubScraper(),
      XDownloaderScraper(),
      VideasyScraper(),
      VidSrcScraper(),
      MultiEmbedScraper(),
      VidCoreScraper(),
      FlyStreamScraper(),
      MovieNightScraper(),
      DownloadEverythingScraper(),
      MovyScraper(),
      VuflixScraper(),
      RiveStreamScraper(),
      CinejoyScraper(),
      DuloScraper(),
      VidUpScraper(),
      FlaxMoviesScraper(),
      VidGodScraper(),
      VidFastScraper(),
      PeeStreamScraper(),
      LookMovieScraper(),
      HexaScraper(),
      BcineScraper(),
      MappleScraper(),
      NovaScraper(),
      MegaSourceScraper(),
      PurstreamScraper(),
      VidApiScraper(),
      VidRockScraper(),
      VidVaultScraper(),
      VidZeeScraper(),
      CineSrcScraper(),
      CineSuScraper(),
      FrameScraper(),
      FshareTvScraper(),
      FSonicScraper(),
      FSOnlineScraper(),
      KissKhScraper(),
      LMScriptScraper(),
      MeowTvScraper(),
      VidLinkScraper(),
      VixSrcScraper(),
      XPassScraper(),
      ZxcStreamScraper(),
      HindMoviezScraper(),
    ]) {
      ScraperManager.instance.registerScraper(scraper);
    }
  }

  final AppLogger logger;

  /// The address probed for each site, by scraper `providerId`.
  final Map<String, String> siteAddresses;

  /// One small request to each site, 3 at a time, direct. A site that gives no
  /// answer at all (no connection, no reply in 5 s) is left out of the next
  /// [resolve]; any HTTP answer, even an error page, keeps it in (the site
  /// may still serve the calls its scraper makes). Uses its own table: these
  /// are not provider routes and must not steer the router.
  Future<void> probeSites() async {
    final table = RouteTable();
    final manager = ScraperManager.instance;
    final ids = [
      for (final s in manager.scrapers)
        if (siteAddresses.containsKey(s.providerId)) s.providerId,
    ];
    await RouteRunner(table, concurrency: 3, logger: logger).run([
      for (final id in ids)
        RouteCheck(
          target: id,
          route: 'direct',
          url: Uri.parse(siteAddresses[id]!),
          rule: (_) => true,
          headers: const {'User-Agent': 'Mozilla/5.0'},
        ),
    ]);
    manager.deadSites = {
      for (final id in ids)
        if (table.stateOf(id, 'direct').result == RouteResult.noAnswer) id,
    };
    logger.info(
      'playtorrio sites: ${manager.deadSites.length} of ${ids.length} not answering, skipped',
    );
  }

  /// Fraction of sites that have answered for the running resolve, 0..1.
  ValueListenable<double> get progress => _progress;
  final ValueNotifier<double> _progress = ValueNotifier<double>(0);
  Completer<void>? _cancelled;

  final StreamController<SourceSpec> _arrivals =
      StreamController<SourceSpec>.broadcast();

  /// Every link as its site reports it, while [resolve] is still running
  /// (the stream-link check starts on these, not after the last site).
  Stream<SourceSpec> get arrivals => _arrivals.stream;

  /// Stops every running scraper; the pending [resolve] fails with
  /// `provider.unavailable` (nobody is waiting for it any more).
  void cancel() {
    ScraperManager.instance.cancelActiveScrapes();
    if (_cancelled?.isCompleted == false) _cancelled!.complete();
  }

  @override
  String get id => 'playtorrio_direct';
  @override
  String get displayName => 'Playtorrio Direct';
  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      MediaPage(items: [], total: 0, hasMore: false);
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      MediaPage(items: [], total: 0, hasMore: false);

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    final isEpisode = item.kind == MediaKind.episode;
    if (isEpisode &&
        (item.seasonNumber == null || item.episodeNumber == null)) {
      throw const ContentSourceFailure.notFound('Choose an episode first.');
    }
    _progress.value = 0;
    final cancelled = _cancelled = Completer<void>();
    // Every scraper builds its http.Client inside the scrape, so this one
    // zone gives all of them the direct-first / backup-proxy routing.
    final scrape = http.runWithClient(
      () => ScraperManager.instance
          .scrapeAll(
            type: isEpisode ? 'series' : 'movie',
            title: item.title,
            year: item.year,
            season: item.seasonNumber,
            episode: item.episodeNumber,
            imdbId: item.imdbId,
            onProgress: (done, total) => _progress.value = done / total,
          )
          .map((source) {
            if (_spec(source) case final spec? when _arrivals.hasListener) {
              _arrivals.add(spec);
            }
            return source;
          })
          .toList(),
      RoutedHttpClient.new,
    );
    final sources = await Future.any(<Future<List<StreamSource>?>>[
      scrape,
      cancelled.future.then((_) => null),
    ]);
    if (sources == null) {
      logger.info('Resolve $id ${item.id}: cancelled');
      throw const ContentSourceFailure.unavailable('cancelled');
    }
    final specs = orderStreams(sources.map(_spec).whereType<SourceSpec>());
    if (specs.isEmpty) {
      logger.warn('Resolve $id ${item.id}: provider.not_found');
      throw const ContentSourceFailure.notFound();
    }
    logger.info('Resolved $id ${item.id}: ${specs.length} streams');
    return specs;
  }

  SourceSpec? _spec(StreamSource source) {
    if (!source.isHttpDirect) return null;
    final title = source.title ?? source.name ?? '';
    // PlayTorrio marks warnings (e.g. 111477's rate-limit notice) as fake
    // sources whose title starts with ⛔; they are not streams.
    if (title.startsWith('⛔')) return null;
    final uri = Uri.tryParse(source.url!);
    if (uri == null || !uri.scheme.startsWith('http')) return null;
    final file = uri.pathSegments.lastOrNull ?? '';
    final isFile = RegExp(
      r'\.(mp4|mkv|avi|webm|mov)$',
      caseSensitive: false,
    ).hasMatch(file);
    return SourceSpec(
      kind: uri.path.toLowerCase().endsWith('.m3u8')
          ? SourceKind.hlsUrl
          : SourceKind.httpUrl,
      uri: uri,
      headers: source.headers ?? const {},
      quality:
          parseQuality(source.quality) ??
          parseQuality(title) ??
          parseQuality(source.description),
      expectedBytes: source.sizeBytes?.round(),
      // Direct files show their own name; HLS links have none, so the
      // stream's title stands in for it.
      fileHint: isFile ? Uri.decodeComponent(file) : title,
      // `Site:` line: the play-source row shows it as the stream's name.
      label: [
        'Site: ${source.providerName ?? source.providerId ?? ''}',
        title,
      ].where((x) => x.isNotEmpty).join('\n'),
    );
  }

  @override
  Future<void> dispose() async => ScraperManager.instance.cancelActiveScrapes();
}

/// The address each site's scraper calls first (one place to keep them).
const _siteAddresses = <String, String>{
  'a111477': 'https://a.111477.xyz',
  'vadapav': 'https://stremio.vadapav.mov',
  'fourkhdhub': 'https://4khdhub.one',
  'xdownloader': 'https://www.films365.org',
  'videasy': 'https://api.speedracelight.com',
  'vidsrc': 'https://data.vidsrcme.ru',
  'multiembed': 'https://www.2embed.cc',
  'vidcore': 'https://www.vidcore.org',
  'flystream': 'https://flystream.net',
  'movienight': 'https://movienig.ht',
  'downloadeverything': 'https://downloadeverythingfromeverywhere.com',
  'movy': 'https://api.wecollege.net',
  'vuflix': 'https://vuflix.co',
  'rivestream': 'https://scrapper.rivestream.app',
  'cinejoy': 'https://api.shegu.st',
  'dulo': 'https://dulo.gd',
  'vidup': 'https://vidup.to',
  'flaxmovies': 'https://flaxmovies.xyz',
  'vidgod': 'https://vidgod.space',
  'vidfast': 'https://vidfast.vc',
  'peestream': 'https://providers.peestream.in',
  'lookmovie': 'https://www.lookmovie2.to',
  'hexa': 'https://hexa.su',
  'bcine': 'https://1embed.cc',
  'mapple': 'https://mapple.club',
  'nova': 'https://nova-streamz.vercel.app',
  'megasource': 'https://megasource.wasmer.app',
  'purstream': 'https://purstream.club',
  'vidapi': 'https://streamdata.vaplayer.ru',
  'vidrock': 'https://vidrock.ru',
  'vidvault': 'https://vidvault.ru',
  'vidzee': 'https://core.vidzee.wtf',
  'cinesrc': 'https://cinesrc.st',
  'cinesu': 'https://cine.su',
  'frame': 'https://api.peestream.in',
  'fsharetv': 'https://fsharetv.cc',
  'fsonic': 'https://www.fsonic.net',
  'fsonline': 'https://www3.fsonline.app',
  'kisskh': 'https://kisskh.do',
  'lmscript': 'https://lmscript.xyz',
  'meowtv': 'https://api.meowtv.ru',
  'vidlink': 'https://vidlink.pro',
  'vixsrc': 'https://vixsrc.to',
  'xpass': 'https://play.xpass.top',
  'zxcstream': 'https://player.zxcstream.xyz',
  'hindmoviez': 'https://hindmovie.icu',
};
