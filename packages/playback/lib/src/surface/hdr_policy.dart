/// What the native video surface is told about HDR sources.
enum HdrPolicy {
  /// HDR sources go out as HDR when the display can show it.
  auto,

  /// Every source is presented as SDR; mpv tone-maps HDR to SDR.
  forceSdr,

  /// HDR sources are passed through as HDR whenever the display can show it.
  passthrough;

  /// Whether a source with transfer function [gamma] is reported to the
  /// native surface as HDR.
  ///
  /// [decoderDropsTransfer]: the Android Dolby Vision MediaCodec decoder (profile 8.x, e.g. the TCL's
  /// c2.mtk.dvhe) returns frames with the BT.2020 matrix but no transfer, which mpv reports as `bt.1886`
  /// (android-tv r05 P31). A BT.2020 picture with that gamma is then taken as HDR.
  /// ponytail: a genuine SDR file tagged BT.2020 + BT.1886 is also taken as HDR on Android; upgrade to the DV
  /// profile once the bundled libmpv (0.36) exposes `current-tracks/video/dolby-vision-profile`.
  bool reportsHdr(
    String? gamma, {
    String? primaries,
    String? colormatrix,
    bool decoderDropsTransfer = false,
  }) =>
      this != forceSdr &&
      (gamma == 'pq' ||
          gamma == 'hlg' ||
          colormatrix == 'dolbyvision' ||
          (decoderDropsTransfer && primaries == 'bt.2020' && gamma == 'bt.1886'));
}

/// Once a file's params reported HDR it stays HDR until [reset] (the next open). On `mediacodec_embed` mpv
/// reports no HDR params, and that absence is not "SDR": without this the surface flips between `gpu` and
/// `mediacodec_embed` every ~0.5 s and playback never advances (android-tv r06 P38). A policy that never
/// reports HDR (forceSdr) never sets it.
final class HdrLatch {
  ({String? gamma, String? primaries})? _params;

  /// The gamma and primaries of the observation that latched; null until one reported HDR.
  ({String? gamma, String? primaries})? get params => _params;

  bool observe(bool reportsHdr, {String? gamma, String? primaries}) {
    if (reportsHdr) _params ??= (gamma: gamma, primaries: primaries);
    return _params != null;
  }

  void reset() => _params = null;
}
