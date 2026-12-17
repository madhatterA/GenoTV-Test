import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'route_checker.dart';
import 'storage_mirror.dart';
import 'log_export.dart';
import 'system_chrome_reset.dart';

import 'package:content_sources/content_sources.dart';
import 'package:cast/dart_cast.dart' show CastService, CastDevice;
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:persistence/persistence.dart';
import 'package:platform_services/platform_services.dart';
import 'package:playback/playback.dart';
import 'package:transport/transport.dart';
import 'package:ui/ui.dart' hide PlatformCapabilities;
import 'package:ui/ui.dart' as ui show PlatformCapabilities;

import 'cast_bridge.dart';
import 'audio_device_keep_alive.dart';
import 'catalogue_views.dart';
import 'provider_accounts.dart';
import 'subtitle_online.dart';
import 'downloads_view.dart';
import 'source_cache.dart';
import 'stream_cache_key.dart';
import 'source_prefetch.dart';
import 'platform_policy.dart';
import 'play_link.dart';
import 'play_flow.dart';
import 'player_settings.dart';
import 'android_log_sink.dart';
import 'transport_options.dart';
import 'playback_insight.dart';
import 'playback_session.dart';
import 'engine_cache_lease.dart';
import 'frame_stall_log.dart';
import 'tv_input_log.dart';
import 'ui_bindings.dart';

/// The single Part 07 composition root. Playback is created per session by
/// [createPlaybackController], never at app startup.
/// tvOS has no document picker (no file_selector implementation); the import entry is replaced by a message.
/// Apple TV: Menu leaves the app at Home and the remote has a touch surface.
final bool isAppleTv = Platform.operatingSystem == 'tvos';
final bool _canPickFiles = Platform.operatingSystem != 'tvos';

const _onlyProviders = String.fromEnvironment('GENOTV_PROVIDERS');

/// [all] limited to the ids in the comma list [flag]; an empty flag keeps all.
List<PlayProviderEntry> onlyProviders(
  List<PlayProviderEntry> all,
  String flag,
) {
  if (flag.isEmpty) return all;
  final ids = flag.split(',').map((id) => id.trim()).toSet();
  return all.where((entry) => ids.contains(entry.id)).toList();
}

final class AppComposition {
  // Shadow comparisons must never exhaust the real reservation pool.
  static final _playbackLedger = PlaybackLedger();
  static final playbackGrants = PlaybackLedger();

  AppComposition._({
    required this.logger,
    required this.logDirectory,
    required this.paths,
    required this.settings,
    required this.settingsStore,
    required this.domains,
    required this.capabilities,
    required this.isTv,
    required this.displayModes,
    required this.audio,
    required this.lifecycle,
    required this.window,
    required this.brightness,
    required this.mediaSession,
    required this._createStreamSource,
    required this.linkResolver,
    required this.progressRepository,
    required this.favouritesRepository,
    required this.streamLibrary,
    required this.providerHttp,
    required this.tmdbCatalogue,
    required this.movieJavanStreams,
    required this.thirtyNama,
    required this.digiMoviez,
    required this.cCloud,
    required this.cCloudTitles,
    required this.playtorrioDirect,
    required this.torrents,
    required this.closeDatabase,
    this.crashLog,
  }) {
    playbackGrants.addPressureListener(_prefetch.onMemoryPressure);
    _memoryObserver;
  }

  final AppLogger logger;

  /// Folder holding the rotating `app.log` files.
  final String logDirectory;
  final CrashLog? crashLog;
  final AppPaths paths;
  final AppSettings settings;
  final JsonSettingsStore settingsStore;
  final DomainSettings domains;
  final PlatformCapabilitiesService capabilities;
  final bool isTv;

  /// TV layout switch: the platform probe's `isTv` diagnostic, on every OS.
  static bool isTvFrom(Map<String, String> diagnostics) =>
      diagnostics['isTv'] == 'true';
  final DisplayModeServiceImpl displayModes;
  final AudioOutputServiceImpl audio;
  final PlaybackLifecycleService lifecycle;
  final WindowService window;
  final BrightnessService brightness;
  final MediaSessionService mediaSession;
  final StreamSourceImpl Function() _createStreamSource;
  StreamSourceImpl? _streamSource;
  StreamSourceImpl get streamSource => _streamSource ??= _createStreamSource();
  final LinkResolver linkResolver;
  late final RecentLinks recentLinks = RecentLinks(settingsStore);
  final ProgressRepository progressRepository;

  /// Tells Home that playback saved a position, so it re-reads its library rows.
  final LibraryChanges libraryChanges = LibraryChanges();
  final FavouritesRepository favouritesRepository;
  final StreamLibraryRepository streamLibrary;
  final ProviderHttp providerHttp;
  final FallbackTmdbCatalogue tmdbCatalogue;
  final ThirtyNamaProvider thirtyNama;
  final DigiMoviezProvider digiMoviez;
  final CCloudProvider cCloud;
  final CCloudProvider cCloudTitles;
  final PlaytorrioDirectProvider playtorrioDirect;
  final TorrentSearchProvider torrents;
  final Future<void> Function() closeDatabase;

  /// Provider list for the play flow, in display order (test builds can
  /// limit it with `--dart-define=GENOTV_PROVIDERS=id,id`).
  List<PlayProviderEntry> get playProviders =>
      onlyProviders(<PlayProviderEntry>[
        PlayProviderEntry(
          id: 'moviejavan',
          name: 'MovieJavan',
          provider: _byProtocol(_matched(movieJavanStreams, catalogue: true)),
          checkLinks: 3,
        ),
        PlayProviderEntry(
          id: 'film2media',
          name: 'Film2Media',
          provider: _byProtocol(film2mediaStreams),
        ),
        PlayProviderEntry(
          id: 'thirtynama',
          name: '30nama',
          provider: _byProtocol(_matched(thirtyNama)),
        ),
        PlayProviderEntry(
          id: 'digimoviez',
          name: 'DigiMoviez',
          provider: _byProtocol(_matched(digiMoviez)),
        ),
        PlayProviderEntry(
          id: 'ccloud',
          name: 'CCloud',
          reachable: _reachable('ccloud'),
          provider: _byProtocol(_matched(cCloud, catalogue: true)),
          checkLinks: 1,
        ),
        PlayProviderEntry(
          id: 'playtorrio_direct',
          name: 'Playtorrio Direct',
          provider: _byProtocol(playtorrioDirect),
          progress: playtorrioDirect.progress,
          cancel: playtorrioDirect.cancel,
          checkLinks: 3,
          arrivals: playtorrioDirect.arrivals,
        ),
        PlayProviderEntry(
          id: 'torrents',
          name: 'Torrents',
          provider: _byProtocol(torrents),
        ),
      ], _onlyProviders);

  /// Part 06 p04: titles from the other Iranian catalogue play here too when
  /// the same title can be found (best effort; see [CrossMatchProvider]).
  SourceProvider _matched(SourceProvider inner, {bool catalogue = false}) =>
      CrossMatchProvider(
        inner: inner,
        cache: File(_crossMatchFile),
        catalogue: catalogue,
        imdbOf: _imdbOf,
      );

  String _crossMatchFile = '';

  /// IMDb id of a MovieJavan / CCloud title, from MovieJavan's own record.
  Future<String?> _imdbOf(MediaItem item) async {
    var ref = item.id;
    if (!ref.startsWith('moviejavan:')) {
      final found = matchTitle(
        item,
        (await movieJavanStreams.search(item.title)).items,
      );
      if (found == null) return null;
      ref = found.item.id;
    }
    final text = (await movieJavanStreams.detailOf(ref))['imdbid']?.toString();
    return text == null || !text.startsWith('tt') ? null : text;
  }

  SourceProvider _byProtocol(SourceProvider inner) =>
      ProtocolOrderedProvider(switch (_sourceCache) {
        final cache? => CachedSourceProvider(inner, cache),
        null => inner,
      }, () => settings.values.read<String>(settingById('streaming.protocol')));

  /// Saved stream lists (7 days, or until Refresh); set once in [create].
  SourceCache? _sourceCache;

  late final RouteTable _routeTable;

  /// Fires when a route result changes.
  final ValueNotifier<int> _routeChanges = ValueNotifier<int>(0);
  late final Map<String, List<RouteCheck> Function()> _providerChecks;

  /// The play sheet marks a provider unreachable when every host it uses is
  /// known blocked (see [providerReachable]).
  bool Function() _reachable(String id) =>
      () => providerReachable(_routeTable, _providerChecks[id]!());

  /// Route results (routes.json) and the checks that keep them current; set once in [create].
  late final RouteChecker routeChecker;

  /// Saved TMDB / OMDb / title answers; set once in [create].
  JsonDiskCache? _savedAnswers;

  /// Settings → Storage: what the three saved-data stores hold, and Clear.
  Future<SavedDataSizes> _savedSizes() async => (
    pictures: await RoutedNetworkImage.diskBytes(),
    answers: await _savedAnswers!.bytes(),
    streamLists: await _sourceCache!.bytes(),
  );

  Future<int> _clearSaved() async =>
      await RoutedNetworkImage.clearDisk() +
      await _savedAnswers!.clear() +
      await _sourceCache!.clear();

  bool _disposed = false;
  bool _idleScheduled = false;
  Future<void> Function()? _idleWork;
  Future<void>? _idleReady;
  CastService? _idleCast;
  StreamSubscription<List<CastDevice>>? _idleCastDiscovery;
  (Object, StackTrace)? _castDiscoveryFailure;
  late final Future<void> _displayReady = _followDisplays();
  late final Film2MediaAccount film2media = Film2MediaAccount(
    http: providerHttp,
    domain: () => domains.provider('film2media'),
  );

  late final Film2MediaProvider film2mediaStreams = Film2MediaProvider(
    account: film2media,
  );

  late final MovieJavanAccount movieJavan = MovieJavanAccount(
    http: providerHttp,
    logger: logger,
  );
  late final SubtitleAccounts subtitleAccounts = SubtitleAccounts(
    http: providerHttp,
    logger: logger,
  );
  late final OnlineSubtitles onlineSubtitles = OnlineSubtitles(
    search: SubtitleSearch(
      accounts: subtitleAccounts,
      http: providerHttp,
      logger: logger,
    ),
    accounts: subtitleAccounts,
    choices: File('${sessionDirectory!.path}/.subtitle-choices.json'),
    logger: logger,
  );
  final MovieJavanProvider movieJavanStreams;
  late final Future<void> providerRestoration = restoreProviderAccounts(
    thirtyNama: thirtyNama,
    digiMoviez: digiMoviez,
    movieJavan: movieJavan,
  );

  void startAfterFirstFrame() {
    if (_idleScheduled) return;
    _idleScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _idleReady = Future(() async {
        if (_disposed) return;
        unawaited(RoutedNetworkImage.pruneDiskCache());
        for (final weight in [
          FontWeight.w400,
          FontWeight.w500,
          FontWeight.w600,
          FontWeight.w700,
        ]) {
          final painter = TextPainter(
            text: TextSpan(
              text: 'ابپتثجچحخدذرزژسشصضطظعغفقکگلمنوهی ۰۱۲۳۴۵۶۷۸۹',
              style: TextStyle(
                fontFamily: 'Vazirmatn',
                package: 'ui',
                fontWeight: weight,
              ),
            ),
            textDirection: TextDirection.rtl,
          );
          try {
            painter.layout();
          } finally {
            painter.dispose();
          }
        }
        // Observe warm-up failures without consuming the Future awaited by UI.
        unawaited(
          providerRestoration.catchError((Object error, StackTrace stack) {
            logger.error('provider restore failed', error: error, stack: stack);
          }),
        );
        streamSource;
        _idleCast = createCastService();
        _idleCastDiscovery = _idleCast!.startDiscovery().listen(
          (_) {},
          onError: (Object error, StackTrace stack) {
            _castDiscoveryFailure = (error, stack);
            logger.error('cast discovery failed', error: error, stack: stack);
          },
        );
        await _idleWork?.call();
      });
      unawaited(
        _idleReady!.catchError((Object error, StackTrace stack) {
          logger.error('startup idle work failed', error: error, stack: stack);
        }),
      );
    });
  }

  CastService _takeCastService() {
    final service = _idleCast ?? createCastService();
    _idleCast = null;
    return service;
  }

  static Future<AppComposition> create({
    // Test-only overrides (ch04-p03's integration test injects loopback
    // fixture servers/files instead of the real TMDB/30nama/DigiMoviez
    // endpoints); production callers never pass these.
    CrashLog? crashLog,
    Uri? omdbBaseUrl,
    Uri? tmdbBaseUrl,
    Uri? movieJavanHost,
    Uri? ccloudRoot,
    Uri? thirtyNamaSearchUrl,
    Uri? thirtyNamaActionUrl,
    File? thirtyNamaSessionFile,
    Uri? digiMoviezSiteRoot,
    Uri? digiMoviezApiRoot,
    File? digiMoviezSessionFile,
    LogSink? extraLogSink,
  }) async {
    final fileLog = RotatingFileLogSink();
    RotatingFileLogSink? debugLog;
    final logger = ConsoleLogger(
      // Debug records always reach the sinks: the file sink keeps them only while Verbose logging is on (or
      // in a debug-log build), so the switch works in release builds too.
      minimumLevel: LogLevel.debug,
      sink: (record) {
        if (record.level != LogLevel.debug ||
            genotvDebugLog ||
            !const bool.fromEnvironment('dart.vm.product')) {
          ConsoleLogger.developerSink(record);
        }
        writeAndroidLog(record);
        extraLogSink?.call(record);
        fileLog.write(record);
        debugLog?.write(record);
      },
    );
    final paths = AppPaths(logger: logger);
    // The five folder lookups are independent: ask them together.
    final (support, logs, cacheDir, mediaCache, torrentState) = await (
      paths.support,
      paths.logs,
      paths.cache,
      paths.mediaCache,
      paths.torrentState,
    ).wait;
    final platformChannel = MethodPlatformChannel();
    final mirror = Platform.operatingSystem == 'tvos'
        ? StorageMirror(channel: platformChannel, logger: logger)
        : null;
    // Sessions always live in the app-support folder: HOME is unset on Android and read-only on tvOS.
    sessionDirectory = support;
    await migrateHomeSessions(support);
    await mirror?.restoreFiles(support);
    final dbExisted = File('${support.path}${Platform.pathSeparator}app.db')
        .existsSync();
    final settingsStore = JsonSettingsStore(
      file: File('${support.path}${Platform.pathSeparator}settings.json'),
      logger: logger,
    );
    await settingsStore.load();
    final settings = AppSettings(settingsStore);
    verboseLoggingRuntime = settings.verboseLogging;
    // User-editable domains (phase 14): Title API list and per-provider domain.
    final domains = DomainSettings(
      settingsStore,
      // RC4 (ROUTE_CHECK_PLAN 2.6): our database is the only built-in TMDB
      // route; the `tmdb` and `proxy` entries are gone, and with them the
      // user's own TMDB key.
      titleDefaults: {
        'meta': builtInMetaApi,
        'moviejavan': Uri.parse('http://cdntmp.dnstmp10.q5eapp.ir'),
        'ccloud': Uri.parse('https://server-hi-speed-iran.info'),
      },
    );

    backupProxyOverride = domains.proxy();
    domains.addListener(() => backupProxyOverride = domains.proxy());

    // The platform probe needs neither the database nor the repositories: open the database meanwhile.
    final capabilities = PlatformCapabilitiesService(
      channel: platformChannel,
      logger: logger,
      passthroughDeviceId: Platform.isWindows
          ? () => settings.values.read<String>(
              settingById('audio.passthroughDevice'),
            )
          : null,
      outputDeviceId: Platform.isWindows
          ? () =>
                settings.values.read<String>(settingById('audio.outputDevice'))
          : null,
    );
    final (database, capabilityReport) = await (
      openDatabase(paths: paths),
      capabilities.probe(),
    ).wait;
    if (mirror != null) {
      if (!dbExisted) await mirror.restoreDb(database);
      mirror.start(support, database);
    }
    final transportState = createTransportStateRepository(database, logger);
    final progressRepository = createProgressRepository(database, logger);
    final favouritesRepository = createFavouritesRepository(database, logger);
    final streamLibrary = createStreamLibraryRepository(database, logger);
    // Native code detects TV once (Android, tvOS); the existing report carries
    // the signal without adding a shared contract (decisions.md Android TV ruling).
    final isTv = isTvFrom(capabilityReport.diagnostics);
    // Decoded-picture memory cap: 120 MB on desktop, 60 MB on phone and TV,
    // 40 MB on TV boxes with 2 GiB of memory or less. Never raised afterwards (ch01 p06).
    PaintingBinding.instance.imageCache.maximumSizeBytes =
        (isTv && _smallRam(logger)
            ? 40
            : isTv || Platform.isAndroid || Platform.isIOS
            ? 60
            : 120) *
        1024 *
        1024;
    final artworkCache = Directory(
      '${cacheDir.path}${Platform.pathSeparator}artwork',
    )..createSync(recursive: true);
    // Only sets the folder: trimming it walks every saved picture, so it runs after the first frame.
    // Per device (CLIENT_CACHE_PLAN section 2): 500 MB desktop, 150 MB phone, 100 MB TV,
    // never more than 2% of the free space.
    final phone = !isTv && (Platform.isAndroid || Platform.isIOS);
    RoutedNetworkImage.useDiskCache(
      artworkCache,
      logger: logger,
      maxBytes: _limitedByFreeSpace(
        (isTv
                ? 100
                : phone
                ? 150
                : 500) *
            1024 *
            1024,
        artworkCache,
        logger,
      ),
    );
    final displayModes = DisplayModeServiceImpl(channel: platformChannel);
    late final AudioOutputServiceImpl audio;
    audio = AudioOutputServiceImpl(
      channel: platformChannel,
      planOverrides: () => audioPlanOverridesFor(
        settings.values,
        maxChannels: audio.maxOutputChannels,
      ),
      outputDeviceId: () =>
          settings.values.read<String>(settingById('audio.outputDevice')),
      passthroughDevice: Platform.isWindows
          ? () => settings.values.read<String>(
              settingById('audio.passthroughDevice'),
            )
          : null,
      exclusiveAudio: Platform.isWindows
          ? () => settings.values.read<bool>(settingById('audio.exclusiveMode'))
          : null,
    );
    final lifecycle = PlaybackLifecycleService(channel: platformChannel);
    final window = WindowService(channel: platformChannel);
    final brightness = BrightnessService(channel: platformChannel);
    final mediaSession = MediaSessionService(channel: platformChannel);
    StreamSourceImpl createStreamSource() => StreamSourceImpl(
      logger: logger,
      cacheDir: mediaCache,
      resumeDir: torrentState,
      playbackGrants: playbackGrants,
      residentBytes: PlaybackMemory.currentResidentBytes,
      state: transportState,
    );
    // Route results: provider calls walk it, the checker (below) keeps it current.
    final routeTable = RouteTable(logger: logger)..define(imgTarget, imgRoutes);
    RouteChecker? checker;
    RoutedNetworkImage.useRoutes(
      routeTable,
      onFailed: (target, route) {
        final current = checker;
        if (current == null) {
          routeTable.markFailed(target, route);
        } else {
          current.routeFailed(target, route);
        }
      },
    );
    final providerHttp = ProviderHttp(
      null,
      BackupRouter(
        table: routeTable,
        onRouteFailed: (target, route) => switch (checker) {
          final c? => c.routeFailed(target, route),
          null => routeTable.markFailed(target, route),
        },
      ),
    );
    final metadataHttp = ProviderHttp(
      null,
      BackupRouter(proxyUriOf: (_) => null),
    );
    final metadataRoutesClient = MetadataRoutes(
      routeTable,
      metadataHttp,
      onFailed: (target, route) {
        final current = checker;
        if (current == null) {
          routeTable.markFailed(target, route);
        } else {
          current.routeFailed(target, route);
        }
      },
    );
    TmdbHelper.metadataGet = metadataRoutesClient.getJson;
    final movieJavanStreams = MovieJavanProvider(
      http: providerHttp,
      logger: logger,
      host: movieJavanHost,
      domain: () => domains.provider('moviejavan'),
    );
    String? ccloudApiKey;
    try {
      ccloudApiKey = await readSessionToken(
        defaultSessionFile(SubtitleAccounts.ccloud),
        'token',
      );
    } on ContentSourceFailure {
      // CCloud stays unavailable until the user enters a runtime key.
    }
    final cCloud = CCloudProvider(
      apiKey: ccloudApiKey,
      http: providerHttp,
      logger: logger,
      roots: ccloudRoot == null ? null : [ccloudRoot],
      domain: () => domains.provider('ccloud'),
    );
    // The title catalogue uses its own instances so a service's Title API
    // domain and its Provider domain never share a value.
    final movieJavanTitles = MovieJavanProvider(
      http: providerHttp,
      logger: logger,
      host: movieJavanHost,
      domain: () => domains.titleOverride('moviejavan'),
    );
    final cCloudTitles = CCloudProvider(
      apiKey: ccloudApiKey,
      http: providerHttp,
      logger: logger,
      roots: ccloudRoot == null ? null : [ccloudRoot],
      domain: () => domains.titleOverride('ccloud'),
    );
    // TMDB first; MovieJavan then CCloud when it (and the proxy) cannot be
    // reached (Part 06 limited mode).
    final savedAnswers = JsonDiskCache(
      Directory('${cacheDir.path}${Platform.pathSeparator}catalogue-v1'),
      logger,
      maxBytes: _limitedByFreeSpace(
        (isTv || phone ? 20 : 50) * 1024 * 1024,
        cacheDir,
        logger,
      ),
    );
    final tmdbCatalogue = FallbackTmdbCatalogue(
      tmdb: TmdbCatalogue(
        client: TmdbClient(
          http: providerHttp,
          baseUrl: builtInMetaApi,
          fetchJson: metadataRoutesClient.getJson,
          logger: logger,
          // Saved answers (CLIENT_CACHE_PLAN.md C2): 20 MB on phone and TV, 50 MB on desktop.
          disk: savedAnswers,
        ),
        omdb: OmdbRatings(
          http: providerHttp,
          logger: logger,
          baseUrl:
              omdbBaseUrl ?? builtInMetaApi.resolve('$cataloguePath/omdb/'),
          fetchJson: omdbBaseUrl == null ? metadataRoutesClient.getJson : null,
          disk: savedAnswers,
        ),
      ),
      externalRouteChecks: true,
      firstPartyOnly: true,
      javan: movieJavanTitles,
      others: [cCloudTitles],
      logger: logger,
    );
    void reorderTitleSources() {
      tmdbCatalogue.fallback.reorder([
        for (final id in domains.titleOrder)
          if (id == metaTarget) tmdbCatalogue.id else id,
      ]);
    }

    reorderTitleSources();
    domains.addListener(() {
      reorderTitleSources();
      routeTable.define(
        metaTarget,
        metadataRoutes(tmdbBaseUrl ?? domains.titleOverride('meta')),
      );
      tmdbCatalogue.fallback.databaseReachable(
        routeTable.reachable(metaTarget),
      );
      checker?.runNow();
    });
    final thirtyNama = ThirtyNamaProvider(
      http: providerHttp,
      logger: logger,
      sessionFile: thirtyNamaSessionFile,
      searchUrl: thirtyNamaSearchUrl,
      actionUrl: thirtyNamaActionUrl,
      domain: () => domains.provider('thirtynama'),
    );
    final digiMoviez = DigiMoviezProvider(
      http: providerHttp,
      logger: logger,
      sessionFile: digiMoviezSessionFile,
      siteRoot: digiMoviezSiteRoot,
      apiRoot: digiMoviezApiRoot,
      domain: () => domains.provider('digimoviez'),
    );
    final playtorrioDirect = PlaytorrioDirectProvider(logger: logger);
    final torrents = TorrentSearchProvider(
      searches: [
        KnabenSearch(http: providerHttp).search,
        TorrentGalaxySearch(http: providerHttp, logger: logger).search,
      ],
      logger: logger,
    );
    final app = AppComposition._(
      logger: logger,
      logDirectory: logs.path,
      crashLog: crashLog,
      paths: paths,
      settings: settings,
      settingsStore: settingsStore,
      domains: domains,
      capabilities: capabilities,
      isTv: isTv,
      displayModes: displayModes,
      audio: audio,
      lifecycle: lifecycle,
      window: window,
      brightness: brightness,
      mediaSession: mediaSession,
      createStreamSource: createStreamSource,
      linkResolver: LinkResolver(
        torrentDir: Directory(
          '${support.path}${Platform.pathSeparator}link-torrents',
        ),
      ),
      progressRepository: progressRepository,
      favouritesRepository: favouritesRepository,
      streamLibrary: streamLibrary,
      providerHttp: providerHttp,
      tmdbCatalogue: tmdbCatalogue,
      movieJavanStreams: movieJavanStreams,
      thirtyNama: thirtyNama,
      digiMoviez: digiMoviez,
      cCloud: cCloud,
      cCloudTitles: cCloudTitles,
      playtorrioDirect: playtorrioDirect,
      torrents: torrents,
      closeDatabase: () async {
        // Transport queues its final resume before this persistence barrier.
        await transportState.dispose();
        await progressRepository.dispose();
        await mirror?.stop(support, database);
        metadataHttp.close();
        await database.close();
      },
    );

    moviePageHooks = (open: app._movieOpened, close: app._movieClosed);
    // TMDB titles are saved in the bounded disk store (a pruned one costs one
    // request); CCloud / MovieJavan ones stay in settings, they are fallback
    // content and must not be pruned.
    rememberTitle = (item, {poster, backdrop}) {
      final snapshot = {
        'title': item.title,
        'kind': item.kind.name,
        'artwork': (poster ?? item.artwork)?.toString(),
        'backdrop': backdrop?.toString(),
        'year': item.year,
        'tmdbId': item.tmdbId,
      };
      if (item.id.startsWith('tmdb:')) {
        unawaited(savedAnswers.write('title/${item.id}', snapshot));
        return;
      }
      unawaited(
        settingsStore
            .write('title.snapshot.${item.id}', jsonEncode(snapshot))
            .catchError(
              (Object e, StackTrace s) => logger.warn(
                'saving title snapshot failed',
                error: e,
                stack: s,
              ),
            ),
      );
    };
    titleSnapshotOf = (id) async {
      Map<String, dynamic>? m;
      DateTime? savedAt;
      if (id.startsWith('tmdb:')) {
        final saved = await savedAnswers.read('title/$id');
        if (saved == null || saved.json is! Map) return null;
        m = (saved.json as Map).cast<String, dynamic>();
        savedAt = saved.savedAt;
      } else {
        final raw = settingsStore.read('title.snapshot.$id');
        if (raw == null) return null;
        m = jsonDecode(raw) as Map<String, dynamic>;
      }
      Uri? uri(String key) =>
          m![key] == null ? null : Uri.tryParse(m[key] as String);
      return (
        item: MediaItem(
          id: id,
          title: m['title'] as String,
          kind: MediaKind.values.byName(m['kind'] as String),
          artwork: uri('artwork'),
          year: m['year'] as int?,
          tmdbId: m['tmdbId'] as int?,
        ),
        backdrop: uri('backdrop'),
        savedAt: savedAt,
      );
    };
    persianPlotOf = (details) => persianPlot(
      tmdbFa: () async => details.item.tmdbId == null
          ? null
          : tmdbCatalogue.client.overviewFa(
              details.item.tmdbId!,
              isTv: details.item.kind != MediaKind.movie,
            ),
      movieJavan: () => app.movieJavanStreams.persianPlot(details.item),
      cCloud: () => cCloud.persianPlot(details.item),
      english: details.overview,
    );
    app._crossMatchFile =
        '${support.path}${Platform.pathSeparator}cross-match.json';
    app._savedAnswers = savedAnswers;
    app._routeTable = routeTable;
    routeTable.addListener(() => app._routeChanges.value++);
    // Source checks: CCloud only (Playtorrio Direct has its stream check and
    // site probe). Read again on every run: a typed domain changes the addresses.
    app._providerChecks = {'ccloud': cCloud.routeChecks};
    Future<List<RouteCheck>> currentChecks() async {
      final meta = domains.titleOverride('meta');
      routeTable.define(metaTarget, metadataRoutes(tmdbBaseUrl ?? meta));
      final providers = [
        for (final checks in app._providerChecks.values) ...checks(),
        ...await app.subtitleAccounts.routeChecks(),
      ];
      // The router's own default (direct, then proxy) for every host checked.
      for (final target in {for (final c in providers) c.target}) {
        if (!routeTable.has(target)) {
          routeTable.define(target, const ['direct', 'proxy', 'directProxy']);
        }
      }
      return [...routeChecks(metaOverride: meta), ...providers];
    }

    routeTable.define(
      metaTarget,
      metadataRoutes(tmdbBaseUrl ?? domains.titleOverride('meta')),
    );
    app.routeChecker = checker = RouteChecker(
      table: routeTable,
      file: File('${support.path}${Platform.pathSeparator}routes.json'),
      logger: logger,
      checks: currentChecks,
      afterRun: playtorrioDirect.probeSites,
    );
    await app.routeChecker.load();
    void followMetadataRoutes() => tmdbCatalogue.fallback.databaseReachable(
      routeTable.reachable(metaTarget),
    );
    routeTable.addListener(followMetadataRoutes);
    followMetadataRoutes();
    app._sourceCache = SourceCache(
      Directory('${support.path}${Platform.pathSeparator}source-cache'),
      logger,
    );
    app._idleWork = () async {
      fileLog.attach(logs, verbose: () => settings.verboseLogging);
      final logStore = LogStore(logs);
      Future<void> trimLogs() async {
        try {
          await logStore.trim();
        } on Object catch (e, st) {
          logger.warn('log trim failed', error: e, stack: st);
        }
      }

      unawaited(trimLogs());
      app.routeChecker.start();
      Timer.periodic(const Duration(minutes: 10), (_) => unawaited(trimLogs()));
      raiseOpenFileLimit(logger);
      if (genotvDebugLog) {
        final android = await androidDebugInfo();
        debugLog = debugFileLogSink(
          android?.logs ?? logs,
          device: android?.device ?? Platform.operatingSystemVersion,
        );
      }
      await app._sourceCache!.prune().catchError(
        (Object error, StackTrace stack) => logger.warn(
          'source cache prune failed',
          error: error,
          stack: stack,
        ),
      );
    };
    return app.._followFullscreen();
  }

  StreamSubscription<SettingDef>? _fullscreenSubscription;

  /// Whether the window is fullscreen (the Fullscreen mode setting), live.
  late final ValueNotifier<bool> _fullscreenOn = ValueNotifier<bool>(
    fullscreenOf(settings.values),
  );

  void _setFullscreen(bool on) => unawaited(
    settings.values
        .write(
          settingById('display.fullscreenMode'),
          on ? 'Fullscreen' : 'Windowed',
        )
        .catchError(
          (Object error, StackTrace stack) => logger.error(
            'saving fullscreen mode failed',
            error: error,
            stack: stack,
          ),
        ),
  );

  /// Phone screen brightness for the player's left-half swipe; other
  /// platforms get no scope, so the swipe is not attached.
  Widget _withBrightness(Widget child) {
    if (isTv || !(Platform.isAndroid || Platform.isIOS)) return child;
    void report(Object error, StackTrace stack) =>
        logger.error('screen brightness failed', error: error, stack: stack);
    return BrightnessScope(
      current: () => brightness.current().catchError((Object e, StackTrace s) {
        report(e, s);
        return null;
      }),
      set: (level) => unawaited(brightness.set(level).catchError(report)),
      restore: () => unawaited(brightness.restore().catchError(report)),
      child: child,
    );
  }

  /// The player's last volume lives in the settings store, not in Settings.
  void _saveVolume(double volume) => unawaited(
    settingsStore
        .write('player.volume', volume.toStringAsFixed(2))
        .catchError(
          (Object error, StackTrace stack) =>
              logger.error('saving volume failed', error: error, stack: stack),
        ),
  );

  /// The Fullscreen mode setting drives the window: the saved value at start,
  /// then every change (live).
  void _followFullscreen() {
    if (!hasDesktopWindow(Platform.operatingSystem)) return;
    final def = settingById('display.fullscreenMode');
    void apply() => unawaited(
      window
          .setFullscreen(fullscreenOf(settings.values))
          .catchError(
            (Object error, StackTrace stack) => logger.error(
              'setting fullscreen failed',
              error: error,
              stack: stack,
            ),
          ),
    );
    if (fullscreenOf(settings.values)) apply();
    _fullscreenSubscription = settings.values.changes
        .where((changed) => changed.id == def.id)
        .listen((_) {
          _fullscreenOn.value = fullscreenOf(settings.values);
          apply();
        });
  }

  late final displayScreens = DisplayScreenService(channel: lifecycle.channel);
  StreamSubscription<DisplayScreens>? _displaySubscription;

  Future<void> _followDisplays() async {
    if (!Platform.isIOS && !Platform.isWindows && !Platform.isMacOS) return;
    final def = settingById('display.monitor');
    Future<void> save(DisplayScreens screens) async {
      if (settings.values.read<String>(def) != screens.selected) {
        await settings.values.write(def, screens.selected);
      }
    }

    await save(await displayScreens.select(settings.values.read<String>(def)));
    _displaySubscription = displayScreens.changes.listen(
      (screens) {
        // A saved screen that vanished falls back to the native selection.
        final saved = settings.values.read<String>(def);
        if (saved.isEmpty || screens.choices.containsKey(saved)) return;
        unawaited(
          save(screens).catchError(
            (Object error, StackTrace stack) => logger.error(
              'saving screen fallback failed',
              error: error,
              stack: stack,
            ),
          ),
        );
      },
      onError: (Object error, StackTrace stack) => logger.error(
        'screen notification failed',
        error: error,
        stack: stack,
      ),
    );
  }

  late final _audioDeviceKeepAlive = AudioDeviceKeepAlive(
    settings: settings.values,
    hdrPolicy: () => hdrPolicyOf(settings.values),
    create: (policy) => createPlaybackControllerForLogger(
      logger,
      hdrPolicy: policy,
      cacheOwner: () => EngineCacheLease(playbackGrants, totalRam: _machineRam(logger)),
    ),
    logger: logger,
    ledger: playbackGrants,
  );

  late final PlaybackMemory _memoryObserver = PlaybackMemory(
    onPressureLevel: (level) {
      playbackGrants.reportPressure(level);
      _playbackLedger.reportPressure(level);
    },
    onLifecycle: (_) {},
  );

  PlaybackController createPlaybackController() =>
      _audioDeviceKeepAlive.acquire();

  /// The episode after the current one in [episodes] (the list the detail
  /// screen loaded), resolved on the provider the viewer picked: the stream
  /// of the same quality, else the first. Null at the last episode.
  static Future<NextEpisode?> Function(MediaItem, SourceSpec) nextEpisodeFrom(
    List<MediaItem> episodes,
    PlayProviderEntry entry, {
    void Function(MediaItem, SourceSpec, String, String)? record,
  }) => (current, source) async {
    final index = episodes.indexWhere((e) => e.id == current.id);
    final provider = entry.provider;
    if (index < 0 || index + 1 >= episodes.length || provider == null) {
      return null;
    }
    final next = episodes[index + 1];
    final streams = await provider.resolve(next);
    if (streams.isEmpty) return null;
    final chosen =
        streams.where((s) => s.quality == source.quality).firstOrNull ??
        streams.first;
    final keyed = withStreamCacheKey(chosen, entry.id, next);
    record?.call(next, keyed, entry.id, entry.name);
    return (media: next, source: keyed);
  };

  final PlaybackInsight insight = PlaybackInsight();

  PlaybackSession createPlaybackSession({
    required MediaItem media,
    required SourceSpec source,
    Future<NextEpisode?> Function(MediaItem, SourceSpec)? nextSource,
  }) {
    final display = displayMatchingOf(settings.values);
    final policy = PlatformPolicy(
      capabilities: capabilities,
      displayModes: displayModes,
      audio: audio,
      events: lifecycle.events,
      mediaCommands: mediaSession.commands,
      acquireKeepAwake: () async {
        final lease = await lifecycle.acquireKeepAwake();
        return lease.release;
      },
      clearMediaSession: mediaSession.clear,
      diagnostics: DiagnosticsCollector(
        os: Platform.operatingSystem,
        appVersion: '1.0.0',
      ),
      displayModeMatchingEnabled: display.enabled,
      displayOptions: display.options,
      // Automatic (Part 08): negotiate passthrough wherever the platform
      // reports support.
      passthroughEnabled: true,
    );
    return PlaybackSession(
      playbackLedger: _playbackLedger,
      media: media,
      source: source,
      streamSource: streamSource,
      progress: progressRepository,
      onProgressSaved: libraryChanges.announce,
      controllerFactory: createPlaybackController,
      releaseController: _audioDeviceKeepAlive.release,
      isReusedController: _audioDeviceKeepAlive.isReused,
      policy: policy,
      settings: settings,
      // Android has no system font provider: only the bundled font draws.
      // Android and tvOS have no system font provider: the bundled font is the default.
      subtitleFont: Platform.isAndroid || Platform.operatingSystem == 'tvos'
          ? 'Vazirmatn'
          : 'DejaVu Sans',
      nextSource: nextSource,
      logger: logger,
      insight: insight,
    );
  }

  /// Apple TV only: swipes stop moving focus; the player scrubs with them.
  late final SiriRemote? siriRemote = isAppleTv
      ? (SiriRemote()
          ..start().catchError((Object error, StackTrace stack) {
            logger.error(
              'siri remote setup failed',
              error: error,
              stack: stack,
            );
          }))
      : null;

  void _logRemoteInput() {
    final remote = siriRemote;
    InputTiming.logger = logger;
    if (genotvDebugLog) {
      ProviderHttp.requestLog = logger;
      logTvInput(logger, remote);
      logFramesAndLifecycle(logger);
    }
  }

  Widget _tvScaled(Widget child) => isTv
      ? TvScale(reviewWidth: TvScale.configuredReviewWidth, child: child)
      : child;

  /// [extraDestinations] are appended to the sidebar; the release app passes
  /// none (the GenoTV Test app adds its Test page here).
  Widget buildApp({
    List<AppDestination> extraDestinations = const [],
    String logoAsset = 'assets/official_logo.png',
  }) {
    _logRemoteInput();
    return StreamBuilder<SettingDef>(
      stream: settings.values.changes.where(
        (d) => d.id == appLanguageSetting.id,
      ),
      builder: (_, _) => _app(extraDestinations, logoAsset),
    );
  }

  Widget _app(List<AppDestination> extraDestinations, String logoAsset) =>
      MaterialApp(
        onGenerateTitle: (context) => AppStrings.of(context).app_title,
        debugShowCheckedModeBanner: false,
        navigatorObservers: <NavigatorObserver>[InputTimingObserver()],
        locale: localeForLanguage(settings.language),
        supportedLocales: AppStrings.supportedLocales,
        localizationsDelegates: AppStrings.localizationsDelegates,
        builder: (_, child) => TouchLog(
          child: keepLayoutLtr(
            // Windows draws video in a native window seen through a colour-keyed hole in the
            // Flutter view, so anything translucent over the video would blend with the key
            // colour: overlays there use their solid player-chrome colours.
            // Android (Skia GL on Mali) BackdropFilter blur grew GPU memory to 1.2-1.9 GB and the system killed the app on a 4 GB phone (loop r05-r08); solid panels instead.
            _tvScaled(
              UiAccessibility(
                reduceTransparency: Platform.isWindows || Platform.isAndroid,
                child: BackdropGroup(
                  child: AdaptiveBehavior(
                    capabilities: isTv
                        ? ui.PlatformCapabilities.directionalPad(
                            remoteTouches: siriRemote?.touches,
                          )
                        : const ui.PlatformCapabilities(),
                    child: FavouritesScope(
                      repository: favouritesRepository,
                      // One-time hints: "seen" flags live in the settings store under
                      // `hint.<id>`, not in the Settings screen.
                      child: PlayScope(
                        play: (context, item) =>
                            unawaited(_openPlayFlow(context, item)),
                        child: HintsScope(
                          seen: (id) =>
                              settingsStore.read('hint.$id') == 'true',
                          markSeen: (id) => unawaited(
                            settingsStore
                                .write('hint.$id', 'true')
                                .catchError(
                                  (Object error, StackTrace stack) =>
                                      logger.error(
                                        'saving hint flag failed',
                                        error: error,
                                        stack: stack,
                                      ),
                                ),
                          ),
                          child: PlayerPrefsScope(
                            volume: () =>
                                double.tryParse(
                                  settingsStore.read('player.volume') ?? '',
                                ) ??
                                1,
                            saveVolume: _saveVolume,
                            fullscreen: _fullscreenOn,
                            setFullscreen: _setFullscreen,
                            child: _withBrightness(
                              NavigatorBackShortcuts(child: child!),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        theme: AppTheme.dark(tv: isTv),
        themeMode: ThemeMode.dark,
        home: AppShell(
          logoAsset: logoAsset,
          appVersion: genotvAppVersion,
          activeId: 'home',
          exitOnRootBack: isAppleTv,
          destinations: <AppDestination>[
            ...tmdbDestinations(
              catalogue: tmdbCatalogue,
              favourites: favouritesRepository,
              progress: progressRepository,
              libraryChanged: libraryChanges,
              onItemTap: _openDetail,
              logger: logger,
            ),
            AppDestination(
              id: 'play-link',
              label: lookupAppStrings(const Locale('en')).common_playLink,
              labelOf: (s) => s.common_playLink,
              icon: PhosphorIconsRegular.link,
              activeIcon: PhosphorIconsFill.link,
              builder: (context) => PlayLinkPage(
                recents: recentLinks,
                onPlay: (link) => _playLink(context, link),
                pickTorrent: _canPickFiles
                    ? () => pickTorrentFile(
                        label: AppStrings.of(context).play_torrent,
                      )
                    : null,
              ),
            ),
            AppDestination(
              id: 'downloads',
              label: lookupAppStrings(const Locale('en')).common_downloads,
              labelOf: (s) => s.common_downloads,
              icon: PhosphorIconsRegular.downloadSimple,
              activeIcon: PhosphorIconsFill.downloadSimple,
              builder: (context) => DownloadsPage(
                load: () => loadDownloads(
                  library: streamLibrary,
                  streamSource: streamSource,
                  logger: logger,
                ),
                onPlay: (item) => unawaited(_playDownload(context, item)),
                onDelete: (item) => deleteDownload(
                  item: item,
                  library: streamLibrary,
                  streamSource: streamSource,
                  playingMessage: AppStrings.of(context).downloads_playingNow,
                ),
                onDeleteAll: () => deleteAllDownloads(
                  library: streamLibrary,
                  streamSource: streamSource,
                  playingMessage: AppStrings.of(context).downloads_playingNow,
                ),
                onKeep: (item) => _keepStored(context, item),
                onStop: (item) => streamSource.stopKeeping(item.sourceKey),
              ),
            ),
            AppDestination(
              id: 'settings',
              label: lookupAppStrings(const Locale('en')).common_settings,
              labelOf: (s) => s.common_settings,
              icon: PhosphorIconsRegular.gear,
              activeIcon: PhosphorIconsFill.gear,
              builder: (_) => SettingsDestination(
                settings: settings,
                probe: capabilities.probe,
                audioDevices: audio.devices,
                displayScreens:
                    Platform.isIOS || Platform.isWindows || Platform.isMacOS
                    ? displayScreens
                    : null,
                clearCache: streamSource.clearCache,
                cacheUsedBytes: streamSource.cacheUsedBytes,
                savedSizes: _savedSizes,
                clearSaved: _clearSaved,
                providersPage: (_) => _providersPage(),
                titleApiPage: (_) => titleApiPage(domains),
                networkRoutesPage: (_) => _networkRoutesPage(),
                insight: insight,
                logger: logger,
                logDirectory: logDirectory,
                readLogTail: () =>
                    LogStore(Directory(logDirectory)).tail(lines: 500),
                onExportLogs: (info) async => logPlaceName(
                  await saveLogs(
                    LogStore(Directory(logDirectory)),
                    info,
                    version: genotvAppVersion,
                  ),
                ),
                appVersion: genotvAppVersion,
                onClearLogs: () => LogStore(Directory(logDirectory)).clear(),
                logSizeBytes: () =>
                    LogStore(Directory(logDirectory)).totalBytes(),
                crashLog: crashLog,
              ),
            ),
            ...extraDestinations,
          ],
        ),
      );

  Widget _networkRoutesPage() => NetworkRoutesScreen(
    changes: _routeChanges,
    onTestAgain: routeChecker.runNow,
    load: () => networkRoutes(
      _routeTable,
      {
        for (final entry in _providerChecks.entries)
          entry.key: entry.value().map((c) => c.target).toSet(),
      },
      {for (final p in playProviders) p.id: p.name},
    ),
  );

  Widget _providersPage() => providersPage(
    thirtyNama: thirtyNama,
    digiMoviez: digiMoviez,
    movieJavan: movieJavan,
    film2media: film2media,
    subtitles: subtitleAccounts,
    cCloud: cCloud,
    cCloudTitles: cCloudTitles,
    restored: providerRestoration,
    logger: logger,
    domains: domains,
  );

  /// The open movie page's prefetch, or the settled episode of a series page
  /// (one at a time: a newer one replaces it, closing that page stops it).
  late final PrefetchSlot _prefetch = PrefetchSlot(
    () => playProviders,
    shouldSuppress: () => playbackGrants.underPressure,
  );

  void _movieOpened(MediaItem movie) => _prefetch.open(movie);

  void _movieClosed(MediaItem movie) => _prefetch.close(movie);

  /// Plays the exact stream of a Downloads row: the same provider is asked again and the stream with the
  /// row's cache key is opened, so the bytes on disk are reused and the rest keeps downloading. The player
  /// resumes from the saved position. A stream the provider no longer offers says so and offers the title.
  Future<void> _playDownload(BuildContext context, DownloadItem item) async {
    final strings = AppStrings.of(context);
    final entry = playProviders
        .where((e) => e.id == item.providerId)
        .firstOrNull;
    try {
      final provider = entry?.provider;
      final found = provider == null
          ? null
          : await resolveDownloadStream(
              item: item,
              provider: provider,
              mediaOf: _downloadMedia,
            );
      if (!context.mounted) return;
      if (found == null) {
        showAppToast(
          context,
          PhosphorIconsRegular.info,
          strings.downloads_notOffered,
          actionLabel: strings.downloads_openTitle,
          onAction: () => unawaited(_openDetail(context, downloadTitle(item))),
        );
        return;
      }
      _recordStream(found.media, found.spec, entry!.id, entry.name);
      await _openPlayer(
        context,
        PlayerRoute(found.media, found.spec, providerName: entry.name),
        onChangeSource: () {},
      );
    } on Object catch (error, stack) {
      logger.warn(
        'Playing stored stream ${item.cacheKey} failed',
        error: error,
        stack: stack,
      );
      if (!context.mounted) return;
      showAppToast(
        context,
        PhosphorIconsRegular.info,
        error is ProviderFailure
            ? error.message
            : strings.play_providerUnavailable,
      );
    }
  }

  /// The title (a movie, or the episode of a series row) as the providers expect it, with its ids.
  Future<MediaItem> _downloadMedia(DownloadItem item) async {
    final details = await tmdbCatalogue.details(downloadTitle(item));
    if (details.item.kind == MediaKind.movie) return details.item;
    final episodes = await tmdbCatalogue.episodes(details.item, item.season!);
    return episodes.firstWhere((e) => e.episodeNumber == item.episode);
  }

  /// Long-press / button "Keep downloading" on a partly stored stream: opens it again (no player), keeps it
  /// downloading and lets go of the open. Returns the reason when it cannot.
  Future<String?> _keepStored(BuildContext context, DownloadItem item) async {
    final strings = AppStrings.of(context);
    final entry = playProviders
        .where((e) => e.id == item.providerId)
        .firstOrNull;
    final provider = entry?.provider;
    if (provider == null) return strings.downloads_notOffered;
    final found = await resolveDownloadStream(
      item: item,
      provider: provider,
      mediaOf: _downloadMedia,
    );
    if (found == null) return strings.downloads_notOffered;
    final handle = await streamSource.open(found.spec);
    try {
      return await streamSource.keepDownloading(found.spec)
          ? null
          : strings.downloads_tooBig;
    } finally {
      // The kept download holds its own reference to the open stream.
      await handle.dispose();
    }
  }

  /// The last title page opened and when: a double tap or double click on a
  /// poster calls [_openDetail] twice and would stack the same page twice.
  (String, DateTime)? _lastDetailOpen;

  Future<void> _openDetail(BuildContext context, MediaItem item) async {
    final now = DateTime.now();
    final last = _lastDetailOpen;
    _lastDetailOpen = (item.id, now);
    if (last != null &&
        last.$1 == item.id &&
        now.difference(last.$2) < const Duration(milliseconds: 800)) {
      logger.debug('ignored a repeat open of detail ${item.id}');
      return;
    }
    await openTmdbDetail(
      context,
      catalogue: tmdbCatalogue,
      item: item,
      onPlayMovie: _openPlayFlow,
      onPlayEpisode: _openPlayFlow,
      progress: progressRepository,
    );
  }

  /// Plays a pasted or imported link and records it in Recent. Returns the
  /// message to show under the input when the link is not playable.
  Future<String?> _playLink(BuildContext context, String link) async {
    final ({SourceSpec spec, String? title}) prepared;
    try {
      prepared = await prepareLink(
        link,
        resolver: linkResolver,
        strings: AppStrings.of(context),
        recents: recentLinks,
        logger: logger,
      );
    } on PlayLinkFailure catch (failure) {
      logger.warn(
        'play link failed: ${failure.message}',
        error: failure.cause,
        stack: failure.stack,
      );
      return failure.message;
    }
    if (!context.mounted) return null;
    unawaited(
      _openPlayer(
        context,
        PlayerRoute(
          MediaItem(
            id: 'link:$link',
            title: prepared.title ?? link,
            kind: MediaKind.other,
          ),
          prepared.spec,
        ),
      ),
    );
    return null;
  }

  /// Remembers a chosen stream for the Downloads page (its bytes are listed while they are on disk).
  void _recordStream(
    MediaItem media,
    SourceSpec spec,
    String providerId,
    String providerName,
  ) {
    final key = deriveSourceKey(spec);
    unawaited(
      streamLibrary.upsert(
        StreamLibraryEntry(
          cacheKey: spec.cacheKey ?? key,
          mediaId: media.id,
          title: media.title,
          season: media.seasonNumber ?? spec.seasonNumber,
          episode: media.episodeNumber ?? spec.episodeNumber,
          artworkUrl: media.artwork?.toString(),
          providerId: providerId,
          providerName: providerName,
          streamLabel: spec.quality ?? spec.label ?? spec.fileHint,
          sourceKey: key,
          updatedAt: DateTime.now().toUtc(),
        ),
      ),
    );
  }

  /// Pushes the play-flow screen (provider list -> stream list), then on a
  /// chosen [SourceSpec] pops it and opens the player with [media] passed
  /// directly (no provider lookup — see [PlayerRoute]'s doc comment).
  bool _sourcePickerOpen = false;

  Future<void> _openPlayFlow(
    BuildContext context,
    MediaItem media, [
    List<MediaItem> episodes = const <MediaItem>[],
  ]) async {
    if (_sourcePickerOpen) return;
    _sourcePickerOpen = true;
    try {
      // The link typed in "Insert link…"; it plays as [media], so progress is
      // saved against the title.
      SourceSpec? linkSpec;
      InputTiming.flowBegin('sources'); // the Play press
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => InputTiming.flowMark('sources', 'sheet'),
      );
      final initialProviderId = settingsStore.read('last_provider_id');
      Widget buildFlow(BuildContext flowContext) => PlayFlowRoute(
        media: media,
        providers: playProviders,
        initialProviderId: initialProviderId,
        autoSelectFirstReady: true,
        routes: _routeChanges,
        prefetch: _prefetch.current,
        forgetSaved: _sourceCache?.forget,
        savedHealth: _sourceCache?.readHealth,
        saveHealth: _sourceCache?.writeHealth,
        logger: logger,
        onLogin: () =>
            Navigator.of(flowContext)
                .push(AppPageRoute<void>(builder: (_) => _providersPage())),
        onBack: () => Navigator.of(flowContext).pop(),
        onStreamSelected: (picked, entry) {
          InputTiming.flowBegin('play');
          final spec = withStreamCacheKey(picked, entry.id, media);
          _recordStream(media, spec, entry.id, entry.name);
          unawaited(
            settingsStore
                .write('last_provider_id', entry.id)
                .catchError(
                  (Object error, StackTrace stack) => logger.warn(
                    'saving last provider failed',
                    error: error,
                    stack: stack,
                  ),
                ),
          );
          // The source list stays underneath the player: Back from an error or the loading screen returns to it
          // (list and scroll position intact) so another stream can be picked.
          unawaited(
            _openPlayer(
              context,
              PlayerRoute(media, spec, providerName: entry.name),
              nextSource: nextEpisodeFrom(
                episodes,
                entry,
                record: _recordStream,
              ),
              // The player closes itself; the list it came from is already beneath it.
              onChangeSource: () {},
            ),
          );
        },
        pickTorrent: _canPickFiles
            ? () => pickTorrentFile(label: AppStrings.of(context).play_torrent)
            : null,
        onPlayLink: (link) async {
          try {
            linkSpec = (await prepareLink(
              link,
              resolver: linkResolver,
              strings: AppStrings.of(context),
              recents: recentLinks,
              logger: logger,
              title: media.title,
            )).spec;
          } on PlayLinkFailure catch (failure) {
            logger.warn(
              'play link failed: ${failure.message}',
              error: failure.cause,
              stack: failure.stack,
            );
            return failure.message;
          }
          return null;
        },
        onLinkAccepted: () {
          unawaited(_openPlayer(context, PlayerRoute(media, linkSpec!)));
        },
      );
      if (AdaptiveBehavior.of(context).formFactor == FormFactor.phone) {
        await showAppSheet<void>(context, buildFlow);
      } else {
        await Navigator.of(context, rootNavigator: true).push<void>(
          AppPageRoute<void>(fullscreenDialog: true, builder: buildFlow),
        );
      }
    } finally {
      _sourcePickerOpen = false;
    }
  }

  /// Opens the player as a full-screen dialog on the root Navigator, above
  /// the shell — the same placement the old named `player` route gave it.
  Future<void> _openPlayer(
    BuildContext context,
    PlayerRoute route, {
    Future<NextEpisode?> Function(MediaItem, SourceSpec)? nextSource,
    VoidCallback? onChangeSource,
  }) async {
    await _idleReady;
    await _displayReady;
    final discoveryFailure = _castDiscoveryFailure;
    if (discoveryFailure != null) {
      Error.throwWithStackTrace(discoveryFailure.$1, discoveryFailure.$2);
    }
    await _idleCastDiscovery?.cancel();
    _idleCastDiscovery = null;
    if (!context.mounted) return;
    await Navigator.of(context, rootNavigator: true).push<void>(
      AppPageRoute<void>(
        fullscreenDialog: true,
        // The route's own context: the page that opened the player may be gone by the time
        // playback starts (cast setup reads strings then).
        builder: (routeContext) => ComposedPlayerRoute(
          route: route,
          onChangeSource: onChangeSource,
          createSession: (media, source) => createPlaybackSession(
            media: media,
            source: source,
            nextSource: nextSource,
          ),
          createVideoSurface: createVideoSurface,
          logger: logger,
          defaultSubtitleScale: subtitleSizes[settings.defaultSubtitleSize]!,
          mediaSession: mediaSession,
          onlineSubtitles: onlineSubtitles,
          createCast: (session) => CastBridge(
            failedToCast: AppStrings.of(routeContext).cast_failedToCast,
            service: _takeCastService(),
            controller: session.controller!,
            url: session.handle!.playbackUri,
            title: session.media.title,
            logger: logger.scoped('cast'),
            createAirPlay: platformAirPlay,
          ),
        ),
      ),
    );
    await resetSystemChrome();
  }

  Future<void> dispose() async {
    _disposed = true;
    playbackGrants.removePressureListener(_prefetch.onMemoryPressure);
    _memoryObserver.dispose();
    routeChecker.dispose();
    _routeChanges.dispose();
    await _audioDeviceKeepAlive.dispose();
    await _fullscreenSubscription?.cancel();
    await _displaySubscription?.cancel();
    await _idleCastDiscovery?.cancel();
    await _idleCast?.dispose();
    await _streamSource?.dispose();
    await mediaSession.dispose();
    await lifecycle.dispose();
    audio.dispose();
    await capabilities.dispose();
    await displayModes.dispose();
    await thirtyNama.dispose();
    await digiMoviez.dispose();
    await cCloud.dispose();
    await playtorrioDirect.dispose();
    await torrents.dispose();
    await tmdbCatalogue.dispose();
    providerHttp.close();
    await settingsStore.dispose();
    await closeDatabase();
  }
}

PlaybackController createPlaybackControllerForLogger(
  AppLogger logger, {
  HdrPolicy hdrPolicy = HdrPolicy.auto,
  int directCacheBytes = defaultDirectCacheBytes,
  EngineCacheOwner Function()? cacheOwner,
}) => createPlaybackController(
  logger: logger,
  hdrPolicy: hdrPolicy,
  directCacheBytes: directCacheBytes,
  cacheOwner: cacheOwner,
);

/// True for a machine with 2 GiB of memory or less. A failed read counts as
/// not small and is logged.
bool _smallRam(AppLogger logger) {
  try {
    return FsNative().totalRamBytes() <= 2 * 1024 * 1024 * 1024;
  } on Object catch (error, stack) {
    logger.warn(
      'total RAM unknown: picture memory cap stays',
      error: error,
      stack: stack,
    );
    return false;
  }
}

/// [tableBytes] or 2% of the free space on [dir]'s volume, whichever is less.
/// A failed free-space query keeps the table value and is logged.
int _limitedByFreeSpace(int tableBytes, Directory dir, AppLogger logger) {
  try {
    final twoPercent = FsNative().freeBytes(dir.path) ~/ 50;
    return twoPercent < tableBytes ? twoPercent : tableBytes;
  } on Object catch (error, stack) {
    logger.warn(
      'free space of ${dir.path} unknown: cache limit stays $tableBytes',
      error: error,
      stack: stack,
    );
    return tableBytes;
  }
}

int? _machineRam(AppLogger logger) {
  try {
    return FsNative().totalRamBytes();
  } on Object catch (error, stack) {
    logger.warn('Playback memory measurement unavailable', error: error, stack: stack);
    return null;
  }
}
