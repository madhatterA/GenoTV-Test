// Test media for the in-app playback checks comes exclusively from Cloudflare R2.

/// Default public Cloudflare R2 base URL for the test-media bucket.
const defaultR2PublicUrl =
    'https://pub-4d78ad69207b4443a6e9f16ac3a9d381.r2.dev';

/// Public Cloudflare R2 base URL for the test-media bucket, passed at build time
/// with `--dart-define=GENOTV_R2_PUBLIC_URL=...`.
const _r2PublicUrl = String.fromEnvironment(
  'GENOTV_R2_PUBLIC_URL',
  defaultValue: defaultR2PublicUrl,
);

/// Optional base URL override for unit tests; null or empty/whitespace uses the
/// configured R2 URL or [defaultR2PublicUrl].
String? r2PublicUrlOverride;

/// Each clip's file name in the public Cloudflare R2 bucket (folder
/// `test_media/`, the same files as `test_app/test_media/`).
const bucketFiles = <String, String>{
  'h264': '01_h264_1920x804_8bit_aac.mp4',
  'aac': '01_h264_1920x804_8bit_aac.mp4',
  'hevc': '02_hevc10_720p_aac_candidate.mp4',
  'h264_hi10': '03_h264_hi10_320x180_aac.mp4',
  'hdr10': '04_hdr10_4k60_hevc10_aac.mp4',
  'hdr10plus': '05_hdr10plus_4k_hevc10.mp4',
  'hlg': '06_hlg_1080p_hevc10_aac.mp4',
  'dv5': '07_dv5_1080p60_hevc10.mp4',
  'dv81': '08_dv81_1080p60_hevc10.mp4',
  // Remuxed without the iPhone's two metadata tracks, audio and video
  // interleaved (the original makes the player seek every second over HTTP).
  'dv84_iphone': '09b_dv84_4k60_hevc10_iphone13_interleaved.mp4',
  'dv9': '10_dv9_1080p60_avc.mp4',
  'dv10_av1': '11_dv10_4k30_av1.mp4',
  'av1': '12_av1_320x180_10bit.mp4',
  'vp9': '13_vp9p2_240p_10bit.webm',
  'uhd_5994': '14_h264_4k5994_he_aac_candidate.mp4',
  'low_240p': '15_h264_240p25_aac.mp4',
  'seek': '16_h264_1920x804_seek_source_copy.mp4',
  'ac3': '17_mpeg2_1080i_ac3_51.mkv',
  'mpeg2_1080i': '17_mpeg2_1080i_ac3_51.mkv',
  'eac3': '18_hdr10_hevc10_eac3_atmos.mkv',
  'dts': '19_vc1_1080p_dts_hra_51.mkv',
  'dtshd_ma': '20_dts_hd_ma_71.mkv',
  'dtsx': '21_dtsx_71.mkv',
  'truehd_atmos': '22_h264_1080i_truehd_atmos.m2ts',
  'truehd_vc1': '23_vc1_1080p_truehd_51.mkv',
  'mov_mp3': '24_h264_720p_mp3.mov',
  'tos': '25_h264_aac_candidate_1920x800.mov',
  'farsi_srt': '26_farsi_srt.srt',
  'sintel_mkv': '27_h264_1080p_ac3_51_subs.mkv',
  'pgs': '28_h264_pgs_subs.mkv',
  'vobsub': '29_h264_vobsub.mkv',
  'ass': '30_h264_ass_subs.mkv',
  'cea608': '31_h264_cea608_360p.mp4',
  'h264_1080i25': '32_h264_1080i25_mp2.mkv',
  'cutoff_source': '32_h264_1080i25_mp2.mkv',
  'xvid_avi': '33_xvid_800x450_noaudio.avi',
  'player': '37_h264_1080p_2audio_10subs_5min.mkv',
};

final String _configuredR2PublicUrl =
    _r2PublicUrl.trim().isNotEmpty ? _r2PublicUrl.trim() : defaultR2PublicUrl;

String _normalizeR2Base(String raw) {
  var base = raw.trim().replaceFirst(RegExp(r'/+$'), '');
  if (base.endsWith('/test_media')) {
    base = base.substring(0, base.length - '/test_media'.length);
  }
  return base;
}

/// Returns true iff [url] is a credential-free HTTPS Cloudflare R2 public URL
/// (never HTTP, B2, or an unrelated third-party host).
bool isCloudflareR2PublicUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return false;
  if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) return false;
  final host = uri.host.toLowerCase();
  return host.endsWith('.r2.dev') || host.endsWith('.r2.cloudflarestorage.com');
}

/// Resolves the R2 base URL from [baseUrl], [r2PublicUrlOverride], or
/// `GENOTV_R2_PUBLIC_URL`, treating empty/whitespace values as unset so an
/// empty `--dart-define=GENOTV_R2_PUBLIC_URL=` falls back to
/// [defaultR2PublicUrl].
String resolveR2BaseUrl([String? baseUrl]) {
  final raw = baseUrl ?? r2PublicUrlOverride ?? _configuredR2PublicUrl;
  final trimmed = raw.trim();
  return _normalizeR2Base(
    trimmed.isNotEmpty ? trimmed : defaultR2PublicUrl,
  );
}

/// Builds `<base>/test_media/<encoded file>` from [baseUrl] (or
/// [r2PublicUrlOverride], or [_r2PublicUrl], defaulting to
/// [defaultR2PublicUrl] when empty/whitespace). Returns null if the resolved
/// URL is not a valid Cloudflare R2 HTTPS public URL.
String? r2PublicUrlFor(String file, {String? baseUrl}) {
  final base = resolveR2BaseUrl(baseUrl);
  if (!isCloudflareR2PublicUrl(base)) return null;
  final url = '$base/test_media/${Uri.encodeComponent(file)}';
  return isCloudflareR2PublicUrl(url) ? url : null;
}

/// The validated Cloudflare R2 HTTPS address for [key], if this build has a
/// matching clip.
List<String> sourcesOf(String key, {String? r2BaseUrl}) {
  final file = bucketFiles[key];
  if (file == null) return const <String>[];
  final url = r2PublicUrlFor(file, baseUrl: r2BaseUrl);
  if (url == null || !isCloudflareR2PublicUrl(url)) return const <String>[];
  return <String>[url];
}
