import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import 'sha256_digest.dart';
import 'update_version.dart';

/// Default GitHub repository hosting official GenoTV releases.
const String defaultUpdateRepoOwner = 'madhatterA';
const String defaultUpdateRepoName = 'GenoTV';

/// Parses standard `sha256sum` output into a map of `assetName -> lowercaseHex`.
Map<String, String> parseSha256Sums(String body) {
  final result = <String, String>{};
  final linePattern = RegExp(r'^([0-9a-fA-F]{64})\s+\*?(.+)$');
  for (final rawLine in body.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final match = linePattern.firstMatch(line);
    if (match == null) continue;
    final hash = match.group(1)!.toLowerCase();
    var fileName = match.group(2)!.trim();
    final slash = fileName.lastIndexOf('/');
    if (slash != -1) fileName = fileName.substring(slash + 1);
    final backslash = fileName.lastIndexOf('\\');
    if (backslash != -1) fileName = fileName.substring(backslash + 1);
    if (fileName.isNotEmpty) {
      result[fileName] = hash;
    }
  }
  return result;
}

/// Normalizes a GitHub asset `digest` field such as `sha256:<64 hex chars>`.
String? normalizeSha256Digest(Object? rawDigest) {
  if (rawDigest is! String) return null;
  var value = rawDigest.trim().toLowerCase();
  if (value.startsWith('sha256:')) {
    value = value.substring('sha256:'.length).trim();
  }
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(value)) return null;
  return value;
}

/// Returns the expected exact filename suffix for [target], or `null` when
/// [target] is unsupported.
String? assetSuffixForTarget(UpdatePlatformTarget target) => switch (target) {
  UpdatePlatformTarget.macos => '-macos.dmg',
  UpdatePlatformTarget.windows => '-windows-setup.exe',
  UpdatePlatformTarget.androidPhone => '-android-phone.apk',
  UpdatePlatformTarget.androidTv64 => '-android-tv-64.apk',
  UpdatePlatformTarget.androidTv32 => '-android-tv-32.apk',
  UpdatePlatformTarget.unsupported => null,
};

/// Selects the matching production release asset for [target] from a GitHub
/// Releases `assets` array. Excludes `GenoTV-Test-*` artifacts and prefers the
/// exact `GenoTV-<tagName><suffix>` match.
Map<String, Object?>? selectAssetForTarget(
  List<Map<String, Object?>> assets,
  UpdatePlatformTarget target, {
  required String tagName,
}) {
  final suffix = assetSuffixForTarget(target);
  if (suffix == null) return null;
  final exactName = 'GenoTV-$tagName$suffix';
  Map<String, Object?>? fallback;
  for (final asset in assets) {
    final name = asset['name'];
    if (name is! String) continue;
    if (name.startsWith('GenoTV-Test-')) continue;
    if (name == exactName) return asset;
    if (name.startsWith('GenoTV-') && name.endsWith(suffix)) {
      fallback ??= asset;
    }
  }
  return fallback;
}

/// Outcome of a single [GitHubReleaseChecker.check] request.
sealed class UpdateCheckResult {
  const UpdateCheckResult();
}

final class UpdateCheckUpToDate extends UpdateCheckResult {
  const UpdateCheckUpToDate();
}

final class UpdateCheckAvailable extends UpdateCheckResult {
  const UpdateCheckAvailable(this.release);
  final UpdateRelease release;
}

final class UpdateCheckError extends UpdateCheckResult {
  const UpdateCheckError(this.message, {this.isRateLimit = false});
  final String message;
  final bool isRateLimit;
}

/// Checks GitHub Releases for the latest stable GenoTV release.
class GitHubReleaseChecker {
  GitHubReleaseChecker({
    this.repoOwner = defaultUpdateRepoOwner,
    this.repoName = defaultUpdateRepoName,
    this._endpoint,
    HttpClient Function()? clientFactory,
    this.timeout = const Duration(seconds: 15),
    AppLogger? logger,
  }) : _clientFactory = clientFactory ?? HttpClient.new,
       _logger = logger?.scoped('update.checker');

  final String repoOwner;
  final String repoName;
  final Uri? _endpoint;
  final HttpClient Function() _clientFactory;
  final Duration timeout;
  final AppLogger? _logger;

  Uri get endpoint =>
      _endpoint ??
      Uri.https(
        'api.github.com',
        '/repos/$repoOwner/$repoName/releases/latest',
      );

  Future<UpdateCheckResult> check({
    required String currentVersion,
    required UpdatePlatformTarget target,
  }) async {
    if (!target.isSupported) return const UpdateCheckUpToDate();
    final client = _clientFactory();
    client.connectionTimeout = timeout;
    try {
      final response = await _getWithRedirects(
        client,
        endpoint,
        userAgent: 'GenoTV/$currentVersion',
        accept: 'application/vnd.github+json',
      );
      if (response.statusCode == 403 || response.statusCode == 429) {
        final remaining = response.headers.value('x-ratelimit-remaining');
        final isRate = response.statusCode == 429 || remaining == '0';
        await response.drain<void>();
        return UpdateCheckError(
          isRate
              ? 'GitHub rate limit reached. Please try again later.'
              : 'Update server refused the request (${response.statusCode}).',
          isRateLimit: isRate,
        );
      }
      if (response.statusCode == 404) {
        await response.drain<void>();
        return const UpdateCheckUpToDate();
      }
      if (response.statusCode != 200) {
        await response.drain<void>();
        return UpdateCheckError(
          'Update check failed (HTTP ${response.statusCode}).',
        );
      }

      final body = await utf8.decoder.bind(response).join();
      final decoded = jsonDecode(body);
      if (decoded is! Map) {
        return const UpdateCheckError('Invalid release metadata response.');
      }
      final json = decoded.map((k, v) => MapEntry('$k', v));

      if (json['draft'] == true || json['prerelease'] == true) {
        return const UpdateCheckUpToDate();
      }
      final tagName = json['tag_name'] is String ? json['tag_name'] as String : '';
      if (tagName.isEmpty) {
        return const UpdateCheckError('Release metadata is missing a tag name.');
      }
      final releaseName = json['name'] is String ? json['name'] as String : tagName;
      final releaseNotes = json['body'] is String ? (json['body'] as String).trim() : '';
      final htmlUrl = json['html_url'] is String ? json['html_url'] as String : '';

      if (!isRemoteVersionNewer(
        localVersion: currentVersion,
        remoteTag: tagName,
        remoteName: releaseName,
      )) {
        return const UpdateCheckUpToDate();
      }

      final rawAssets = json['assets'];
      final assets = <Map<String, Object?>>[
        if (rawAssets is List)
          for (final item in rawAssets)
            if (item is Map) item.map((k, v) => MapEntry('$k', v)),
      ];

      final selected = selectAssetForTarget(assets, target, tagName: tagName);
      if (selected == null) {
        _logger?.info(
          'No matching update asset for ${target.name} in release $tagName',
        );
        return const UpdateCheckUpToDate();
      }

      final assetName = selected['name'] as String;
      final downloadUrl = selected['browser_download_url'];
      if (downloadUrl is! String || downloadUrl.isEmpty) {
        return const UpdateCheckError('Release asset is missing a download URL.');
      }
      final sizeBytes = (selected['size'] as num?)?.toInt() ?? 0;

      String? expectedSha256;
      final checksumAsset = _findChecksumAsset(assets);
      if (checksumAsset != null) {
        final checksumUrl = checksumAsset['browser_download_url'];
        if (checksumUrl is String && checksumUrl.isNotEmpty) {
          expectedSha256 = await _fetchExpectedSha256(
            client,
            Uri.parse(checksumUrl),
            assetName: assetName,
            userAgent: 'GenoTV/$currentVersion',
          );
        }
      }
      expectedSha256 ??= normalizeSha256Digest(selected['digest']);

      final parsed = resolveRemoteVersion(
        tagName: tagName,
        releaseName: releaseName,
      );
      return UpdateCheckAvailable(
        UpdateRelease(
          tagName: tagName,
          version: parsed?.coreString ?? tagName.replaceFirst(RegExp(r'^v'), ''),
          buildNumber: parsed?.buildNumber,
          releaseName: releaseName,
          releaseNotes: releaseNotes,
          htmlUrl: htmlUrl,
          assetName: assetName,
          downloadUrl: downloadUrl,
          assetSizeBytes: sizeBytes,
          expectedSha256: expectedSha256,
        ),
      );
    } on TimeoutException catch (e, stack) {
      _logger?.warn('Update check timed out', error: e, stack: stack);
      return const UpdateCheckError('Update check timed out.');
    } on SocketException catch (e, stack) {
      _logger?.warn('Update check network error', error: e, stack: stack);
      return const UpdateCheckError('Could not reach update server.');
    } on FormatException catch (e, stack) {
      _logger?.warn('Update check JSON parse error', error: e, stack: stack);
      return const UpdateCheckError('Invalid release metadata response.');
    } on Object catch (e, stack) {
      _logger?.warn('Update check failed', error: e, stack: stack);
      return UpdateCheckError('Update check failed: $e');
    } finally {
      client.close(force: false);
    }
  }

  Map<String, Object?>? _findChecksumAsset(List<Map<String, Object?>> assets) {
    for (final asset in assets) {
      if (asset['name'] == 'SHA256SUMS.txt') return asset;
    }
    return null;
  }

  Future<String?> _fetchExpectedSha256(
    HttpClient client,
    Uri url, {
    required String assetName,
    required String userAgent,
  }) async {
    try {
      final response = await _getWithRedirects(
        client,
        url,
        userAgent: userAgent,
        accept: 'text/plain',
      );
      if (response.statusCode != 200) {
        await response.drain<void>();
        return null;
      }
      final body = await utf8.decoder.bind(response).join();
      final sums = parseSha256Sums(body);
      return sums[assetName];
    } on Object catch (e, stack) {
      _logger?.warn(
        'Failed to fetch SHA256SUMS.txt; falling back to asset digest',
        error: e,
        stack: stack,
      );
      return null;
    }
  }
}

/// Cancellation handle passed to [UpdateDownloader.download].
final class UpdateDownloadToken {
  bool _cancelled = false;
  HttpClientRequest? _activeRequest;
  VoidCallback? _onCancel;

  bool get isCancelled => _cancelled;

  void attachRequest(HttpClientRequest request) {
    _activeRequest = request;
    if (_cancelled) {
      request.abort();
    }
  }

  void setCancelCallback(VoidCallback? callback) {
    _onCancel = callback;
    if (_cancelled && callback != null) {
      callback();
    }
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _activeRequest?.abort();
    _onCancel?.call();
  }
}

typedef VoidCallback = void Function();

/// Failure thrown by [UpdateDownloader] on integrity or transfer issues.
final class UpdateFailure extends AppFailure {
  const UpdateFailure.integrityMismatch({
    required this.expected,
    required this.actual,
  }) : super(
         code: 'platform.update.integrity_mismatch',
         message: 'Downloaded update failed integrity verification.',
       );

  const UpdateFailure.transferFailed({
    required super.message,
    super.cause,
    super.stack,
  }) : expected = null,
       actual = null,
       super(code: 'platform.update.transfer_failed');

  const UpdateFailure.cancelled()
    : expected = null,
      actual = null,
      super(
        code: FailureCodes.appCancelled,
        message: 'Update download cancelled.',
      );

  final String? expected;
  final String? actual;
}

Future<HttpClientResponse> _getWithRedirects(
  HttpClient client,
  Uri initialUrl, {
  required String userAgent,
  String? accept,
  int maxRedirects = 5,
  UpdateDownloadToken? token,
}) async {
  var current = initialUrl;
  for (var hop = 0; hop <= maxRedirects; hop++) {
    if (token != null && token.isCancelled) {
      throw const UpdateFailure.cancelled();
    }
    final request = await client.getUrl(current);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    if (accept != null) {
      request.headers.set(HttpHeaders.acceptHeader, accept);
    }
    token?.attachRequest(request);
    final response = await request.close();
    final status = response.statusCode;
    final isRedirect =
        status == HttpStatus.movedPermanently ||
        status == HttpStatus.found ||
        status == HttpStatus.seeOther ||
        status == HttpStatus.temporaryRedirect ||
        status == HttpStatus.permanentRedirect;
    if (isRedirect) {
      final location = response.headers.value(HttpHeaders.locationHeader);
      await response.drain<void>();
      if (location == null || location.isEmpty) {
        throw const UpdateFailure.transferFailed(
          message: 'Redirect response missing Location header.',
        );
      }
      current = current.resolve(location);
      continue;
    }
    return response;
  }
  throw const UpdateFailure.transferFailed(message: 'Too many redirects.');
}

typedef UpdateProgressCallback = void Function(
  int downloadedBytes,
  int totalBytes,
  double? progress,
);

/// Streams a release asset to `<updatesDir>/<assetName>.part`, reports
/// throttled progress, supports cancellation with `.part` cleanup, verifies
/// SHA-256 integrity, and atomically renames into place.
class UpdateDownloader {
  UpdateDownloader({
    HttpClient Function()? clientFactory,
    this.timeout = const Duration(seconds: 30),
    this.progressInterval = const Duration(milliseconds: 100),
    AppLogger? logger,
  }) : _clientFactory = clientFactory ?? HttpClient.new,
       _logger = logger?.scoped('update.downloader');

  final HttpClient Function() _clientFactory;
  final Duration timeout;
  final Duration progressInterval;
  final AppLogger? _logger;

  /// Downloads [release] into [updatesDir] and returns the verified final file path.
  Future<String> download({
    required UpdateRelease release,
    required Directory updatesDir,
    required String currentVersion,
    required UpdateDownloadToken token,
    UpdateProgressCallback? onProgress,
    VoidCallback? onVerifying,
  }) async {
    if (!updatesDir.existsSync()) {
      updatesDir.createSync(recursive: true);
    }
    final finalPath =
        '${updatesDir.path}${Platform.pathSeparator}${release.assetName}';
    final partFile = File('$finalPath.part');
    final finalFile = File(finalPath);
    if (partFile.existsSync()) {
      try {
        partFile.deleteSync();
      } on FileSystemException {
        // Ignore stale partial cleanup failure before rewrite.
      }
    }

    final client = _clientFactory();
    client.connectionTimeout = timeout;
    IOSink? sink;
    StreamSubscription<List<int>>? subscription;

    Future<void> deletePartSafely() async {
      try {
        await sink?.close();
      } on Object {
        // Ignore close errors during abort.
      }
      sink = null;
      if (partFile.existsSync()) {
        try {
          partFile.deleteSync();
        } on FileSystemException {
          // Ignore delete errors during cleanup.
        }
      }
    }

    try {
      final response = await _getWithRedirects(
        client,
        Uri.parse(release.downloadUrl),
        userAgent: 'GenoTV/$currentVersion',
        accept: 'application/octet-stream',
        token: token,
      );
      if (response.statusCode != 200) {
        await response.drain<void>();
        throw UpdateFailure.transferFailed(
          message: 'Download failed (HTTP ${response.statusCode}).',
        );
      }

      final totalBytes = release.assetSizeBytes > 0
          ? release.assetSizeBytes
          : (response.contentLength > 0 ? response.contentLength : 0);
      var downloaded = 0;
      var lastEmit = DateTime.fromMillisecondsSinceEpoch(0);
      var lastPercent = -1;
      final digest = Sha256Digest();
      sink = partFile.openWrite(mode: FileMode.writeOnly);

      final completer = Completer<void>();
      token.setCancelCallback(() {
        if (!completer.isCompleted) {
          unawaited(subscription?.cancel());
          completer.completeError(const UpdateFailure.cancelled());
        }
      });

      onProgress?.call(0, totalBytes, totalBytes > 0 ? 0.0 : null);

      subscription = response.listen(
        (chunk) {
          if (token.isCancelled) return;
          sink?.add(chunk);
          digest.add(chunk);
          downloaded += chunk.length;
          final now = DateTime.now();
          final progress = totalBytes > 0
              ? (downloaded / totalBytes).clamp(0.0, 1.0)
              : null;
          final percent = progress != null ? (progress * 100).floor() : -1;
          if (percent != lastPercent ||
              now.difference(lastEmit) >= progressInterval) {
            lastEmit = now;
            lastPercent = percent;
            onProgress?.call(downloaded, totalBytes, progress);
          }
        },
        onError: (Object error, StackTrace stack) {
          if (!completer.isCompleted) {
            completer.completeError(error, stack);
          }
        },
        onDone: () {
          if (!completer.isCompleted) {
            completer.complete();
          }
        },
        cancelOnError: true,
      );

      await completer.future;
      token.setCancelCallback(null);

      if (token.isCancelled) {
        throw const UpdateFailure.cancelled();
      }

      await sink?.flush();
      await sink?.close();
      sink = null;

      onProgress?.call(
        downloaded,
        totalBytes > 0 ? totalBytes : downloaded,
        1.0,
      );

      onVerifying?.call();

      final expected = release.expectedSha256?.trim().toLowerCase();
      if (expected != null && expected.isNotEmpty) {
        final actual = digest.finalize();
        if (actual != expected) {
          _logger?.failure(
            UpdateFailure.integrityMismatch(expected: expected, actual: actual),
          );
          await deletePartSafely();
          throw UpdateFailure.integrityMismatch(
            expected: expected,
            actual: actual,
          );
        }
      }

      if (finalFile.existsSync()) {
        finalFile.deleteSync();
      }
      await partFile.rename(finalPath);
      return finalPath;
    } on UpdateFailure {
      await deletePartSafely();
      rethrow;
    } on Object catch (e, stack) {
      await deletePartSafely();
      if (token.isCancelled) {
        throw const UpdateFailure.cancelled();
      }
      final failure = UpdateFailure.transferFailed(
        message: 'Download failed: $e',
        cause: e,
        stack: stack,
      );
      _logger?.failure(failure);
      throw failure;
    } finally {
      token.setCancelCallback(null);
      await subscription?.cancel();
      client.close(force: token.isCancelled);
    }
  }
}
