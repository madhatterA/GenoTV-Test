/// Parsed semantic version with optional prerelease tag and build number.
final class ParsedAppVersion {
  const ParsedAppVersion({
    required this.major,
    required this.minor,
    required this.patch,
    this.prerelease,
    this.buildNumber,
  });

  final int major;
  final int minor;
  final int patch;
  final String? prerelease;
  final int? buildNumber;

  bool get isPrerelease => prerelease != null && prerelease!.isNotEmpty;

  String get coreString => '$major.$minor.$patch';

  @override
  String toString() {
    final pre = isPrerelease ? '-$prerelease' : '';
    final build = buildNumber != null ? '+$buildNumber' : '';
    return '$major.$minor.$patch$pre$build';
  }
}

final RegExp _versionPattern = RegExp(
  r'(?:^|[^0-9A-Za-z])v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+(\d+))?',
);

final RegExp _parenthesizedVersionPattern = RegExp(
  r'\(v?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+\d+)?)\)',
);

/// Parses a version string such as `0.4.5+22`, `v0.4.5-alpha`, or
/// `GenoTV v0.4.5-alpha (0.4.5+22)`. Returns `null` if no version is found.
ParsedAppVersion? parseAppVersion(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final match = _versionPattern.firstMatch(trimmed);
  if (match == null) return null;
  final major = int.tryParse(match.group(1)!);
  final minor = int.tryParse(match.group(2)!);
  final patch = int.tryParse(match.group(3)!);
  if (major == null || minor == null || patch == null) return null;
  final pre = match.group(4);
  final buildStr = match.group(5);
  return ParsedAppVersion(
    major: major,
    minor: minor,
    patch: patch,
    prerelease: (pre == null || pre.isEmpty) ? null : pre,
    buildNumber: buildStr == null ? null : int.tryParse(buildStr),
  );
}

/// Resolves the best remote version using [tagName] and optional release
/// [releaseName] (extracting a `+build` suffix from parentheses when the tag
/// omits one, e.g. `GenoTV v0.4.5-alpha (0.4.5+22)`).
ParsedAppVersion? resolveRemoteVersion({
  required String tagName,
  String? releaseName,
}) {
  final fromTag = parseAppVersion(tagName);
  ParsedAppVersion? fromName;
  if (releaseName != null && releaseName.isNotEmpty) {
    final paren = _parenthesizedVersionPattern.firstMatch(releaseName);
    if (paren != null) {
      fromName = parseAppVersion(paren.group(1)!);
    }
    fromName ??= parseAppVersion(releaseName);
  }
  if (fromTag == null) return fromName;
  if (fromTag.buildNumber != null || fromName == null) return fromTag;
  if (fromName.major == fromTag.major &&
      fromName.minor == fromTag.minor &&
      fromName.patch == fromTag.patch &&
      fromName.buildNumber != null) {
    return ParsedAppVersion(
      major: fromTag.major,
      minor: fromTag.minor,
      patch: fromTag.patch,
      prerelease: fromTag.prerelease,
      buildNumber: fromName.buildNumber,
    );
  }
  return fromTag;
}

/// Compares [remote] against [local] strictly according to the GenoTV
/// auto-update rules:
/// 1. `(remote.major, remote.minor, remote.patch) > (local.major, local.minor, local.patch)`
/// 2. Core equal AND local is prerelease while remote has no prerelease suffix
/// 3. Core and prerelease status equal AND both have build numbers with `remote.build > local.build`
bool isParsedVersionNewer(ParsedAppVersion local, ParsedAppVersion remote) {
  if (remote.major != local.major) return remote.major > local.major;
  if (remote.minor != local.minor) return remote.minor > local.minor;
  if (remote.patch != local.patch) return remote.patch > local.patch;

  if (local.isPrerelease && !remote.isPrerelease) return true;
  if (local.isPrerelease != remote.isPrerelease) return false;

  if (remote.buildNumber != null && local.buildNumber != null) {
    return remote.buildNumber! > local.buildNumber!;
  }
  return false;
}

/// Returns `true` iff the remote release represented by [remoteTag] (and
/// optional [remoteName]) is strictly newer than [localVersion].
bool isRemoteVersionNewer({
  required String localVersion,
  required String remoteTag,
  String? remoteName,
}) {
  final local = parseAppVersion(localVersion);
  final remote = resolveRemoteVersion(
    tagName: remoteTag,
    releaseName: remoteName,
  );
  if (local == null || remote == null) return false;
  return isParsedVersionNewer(local, remote);
}

/// Extracts a version string from a downloaded installer filename, e.g.
/// `GenoTV-v0.4.6-macos.dmg` -> `v0.4.6`.
String? extractVersionFromAssetName(String assetName) {
  final match = RegExp(
    r'^GenoTV-(.+?)-(?:macos\.dmg|windows-setup\.exe|android-phone\.apk|android-tv-64\.apk|android-tv-32\.apk)(?:\.part)?$',
  ).firstMatch(assetName);
  return match?.group(1);
}
