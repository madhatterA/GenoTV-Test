import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../theme/rivulet_tokens.dart';

/// Shared decoded monochrome 35mm film grain tile, loaded once per process.
/// Falls back cleanly to grainless dual-plume until async decode finishes.
abstract final class _VelvetGrainCache {
  static const String _assetPath = 'packages/ui/assets/textures/film_grain_256.png';
  static ui.Image? image;
  static Future<ui.Image?>? _pending;

  static Future<ui.Image?> load() {
    if (image != null) return Future<ui.Image?>.value(image);
    return _pending ??= _decode();
  }

  static Future<ui.Image?> _decode() async {
    try {
      final data = await rootBundle.load(_assetPath);
      final codec = await ui.instantiateImageCodec(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      );
      final frame = await codec.getNextFrame();
      codec.dispose();
      image = frame.image;
      return image;
    } catch (_) {
      // Allow a graceful grainless render in isolated environments lacking assets.
      return null;
    }
  }
}

/// Counts the pages inside a shell that paint their own [AmbientBackground].
/// While it is above zero the shell skips its own full-screen glow, which
/// those opaque pages fully cover: the extra full-screen draw per frame cost
/// ~7 ms of raster on the TV's Mali-G52 (Part 08 task 26).
class AmbientCoverage extends InheritedWidget {
  const AmbientCoverage({required this.pages, required super.child, super.key});

  final ValueNotifier<int> pages;

  static ValueNotifier<int>? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AmbientCoverage>()?.pages;

  @override
  bool updateShouldNotify(AmbientCoverage old) => pages != old.pages;
}

/// The Espresso & Antique Brass page background: deep espresso `bgBase` plus feathered
/// dual-plume walnut-cognac/umber glows and baked fine 35mm film grain, rendered once
/// into an offscreen cached image and drawn as a single textured quad.
class AmbientBackground extends StatefulWidget {
  const AmbientBackground({required this.child, this.shell = false, super.key});

  final Widget child;

  /// The shell's own glow: hidden while a page paints one.
  final bool shell;

  @override
  State<AmbientBackground> createState() => _AmbientBackgroundState();
}

class _AmbientBackgroundState extends State<AmbientBackground> {
  ValueNotifier<int>? _pages;

  void _count(int by) {
    final pages = _pages;
    // After the frame: the shell rebuilds, never while a page is building.
    WidgetsBinding.instance.addPostFrameCallback((_) => pages!.value += by);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.shell || _pages != null) return;
    _pages = AmbientCoverage.maybeOf(context);
    if (_pages != null) _count(1);
  }

  @override
  void dispose() {
    if (_pages != null) _count(-1);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = RivuletTokens.of(context).colors;
    final layer = RepaintBoundary(
      child: _GlowLayer(
        base: colors.bgBase,
        glow: colors.ambientGlow,
        glowSecondary: colors.ambientGlowSecondary,
      ),
    );
    return Stack(
      fit: StackFit.passthrough,
      children: <Widget>[
        if (widget.shell)
          Positioned.fill(
            child: ValueListenableBuilder<int>(
              valueListenable: AmbientCoverage.maybeOf(context)!,
              builder: (_, pages, _) =>
                  pages > 0 ? const SizedBox.shrink() : layer,
            ),
          )
        else
          Positioned.fill(child: layer),
        widget.child,
      ],
    );
  }
}

class _GlowLayer extends StatefulWidget {
  const _GlowLayer({
    required this.base,
    required this.glow,
    required this.glowSecondary,
  });

  final Color base;
  final Color glow;
  final Color glowSecondary;

  @override
  State<_GlowLayer> createState() => _GlowLayerState();
}

class _GlowLayerState extends State<_GlowLayer> {
  static const double _downscale = 2;
  static const double _maxWidth = 960;
  static const double _maxHeight = 540;

  ui.Image? _image;
  ui.Image? _bakedGrain;
  Size? _size;
  Color? _base;
  Color? _glow;
  Color? _glowSecondary;

  @override
  void initState() {
    super.initState();
    if (_VelvetGrainCache.image == null) {
      unawaited(
        _VelvetGrainCache.load().then((decoded) {
          if (mounted && decoded != null && _bakedGrain != decoded) {
            setState(() {});
          }
        }),
      );
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  /// Target offscreen dimensions: crisp 2× downscale capped at 960×540 and
  /// quantized to 16 px steps so tiny resize drags do not churn image creation.
  static Size _targetSize(Size logical) {
    final scaleX = _maxWidth / math.max(1, logical.width);
    final scaleY = _maxHeight / math.max(1, logical.height);
    final scale = math.min(1 / _downscale, math.min(scaleX, scaleY));
    int quantize(double v) => math.max(1, ((v * scale) / 16).ceil() * 16);
    return Size(
      quantize(logical.width).toDouble(),
      quantize(logical.height).toDouble(),
    );
  }

  void _render(Size size) {
    final target = _targetSize(size);
    final grain = _VelvetGrainCache.image;
    if (target == _size &&
        widget.base == _base &&
        widget.glow == _glow &&
        widget.glowSecondary == _glowSecondary &&
        identical(grain, _bakedGrain)) {
      return;
    }
    final recorder = ui.PictureRecorder();
    _VelvetGlowPainter(
      base: widget.base,
      glow: widget.glow,
      glowSecondary: widget.glowSecondary,
      grain: grain,
    ).paint(Canvas(recorder), target);
    final picture = recorder.endRecording();
    _image?.dispose();
    _image = picture.toImageSync(target.width.toInt(), target.height.toInt());
    picture.dispose();
    _size = target;
    _base = widget.base;
    _glow = widget.glow;
    _glowSecondary = widget.glowSecondary;
    _bakedGrain = grain;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      if (!size.isFinite || size.isEmpty) return const SizedBox.shrink();
      _render(size);
      return CustomPaint(painter: _GlowImagePainter(_image!, widget.base));
    },
  );
}

class _GlowImagePainter extends CustomPainter {
  const _GlowImagePainter(this.image, this.base);

  final ui.Image image;
  final Color base;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawImageRect(
      image,
      Offset.zero & Size(image.width.toDouble(), image.height.toDouble()),
      Offset.zero & size,
      Paint()
        ..filterQuality = FilterQuality.medium
        ..blendMode = BlendMode.src,
    );
  }

  @override
  bool shouldRepaint(_GlowImagePainter old) =>
      !identical(old.image, image) || old.base != base;
}

class _VelvetGlowPainter extends CustomPainter {
  const _VelvetGlowPainter({
    required this.base,
    required this.glow,
    required this.glowSecondary,
    required this.grain,
  });

  final Color base;
  final Color glow;
  final Color glowSecondary;
  final ui.Image? grain;

  static final Float64List _identityMatrix = Float64List.fromList(<double>[
    1, 0, 0, 0, //
    0, 1, 0, 0, //
    0, 0, 1, 0, //
    0, 0, 0, 1, //
  ]);

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    // 1. Deep obsidian velvet base.
    canvas.drawRect(rect, Paint()..color = base);

    // 2. Primary upper-left roasted walnut-cognac feathered plume.
    final primaryCenter = Offset(size.width * 0.14, size.height * -0.04);
    final primaryRadius = size.width * 0.96;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          colors: <Color>[
            RivuletColors.ambientGlowCore.withValues(alpha: 0.62),
            RivuletColors.ambientGlowMid.withValues(alpha: 0.30),
            glow.withValues(alpha: 0.08),
            glow.withValues(alpha: 0),
          ],
          stops: const <double>[0.0, 0.34, 0.68, 1.0],
        ).createShader(
          Rect.fromCircle(center: primaryCenter, radius: primaryRadius),
        ),
    );

    // 3. Secondary lower-right warm umber bounce plume.
    final midSecondary = Color.lerp(base, glowSecondary, 0.42)!;
    final secondaryCenter = Offset(size.width * 0.92, size.height * 0.96);
    final secondaryRadius = size.width * 0.78;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          colors: <Color>[
            glowSecondary.withValues(alpha: 0.28),
            midSecondary.withValues(alpha: 0.12),
            glowSecondary.withValues(alpha: 0),
          ],
          stops: const <double>[0.0, 0.48, 1.0],
        ).createShader(
          Rect.fromCircle(center: secondaryCenter, radius: secondaryRadius),
        ),
    );

    // 4. Baked repeating 256×256 fine 35mm film grain (eliminates 8-bit banding).
    final tile = grain;
    if (tile != null) {
      canvas.drawRect(
        rect,
        Paint()
          ..shader = ui.ImageShader(
            tile,
            TileMode.repeated,
            TileMode.repeated,
            _identityMatrix,
            filterQuality: FilterQuality.none,
          ),
      );
    }
  }

  @override
  bool shouldRepaint(_VelvetGlowPainter old) =>
      old.base != base ||
      old.glow != glow ||
      old.glowSecondary != glowSecondary ||
      !identical(old.grain, grain);
}

/// Fades [child] (a hero/backdrop image plus its scrims) to fully transparent
/// over its bottom 45 %, so the [AmbientBackground] underneath continues
/// unbroken (DESIGN_SPEC §3.3 ruling): an alpha mask, never an opaque band.
class AmbientFade extends StatelessWidget {
  static const List<double> _fadeSteps = <double>[
    0,
    0,
    .1,
    .2,
    .3,
    .4,
    .5,
    .6,
    .7,
    .8,
    .9,
    1,
  ];
  static double _fadeAt(int i) => i == 0 ? 0 : .35 + .65 * _fadeSteps[i];

  const AmbientFade({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) => ShaderMask(
    blendMode: BlendMode.dstIn,
    shaderCallback: (bounds) => LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      // Smoothstep from opaque (35 %) to clear (100 %): no kink where the
      // fade starts, so no visible edge.
      colors: <Color>[
        for (final t in _fadeSteps)
          Color.fromARGB(255 - (255 * t * t * (3 - 2 * t)).round(), 0, 0, 0),
      ],
      stops: <double>[for (var i = 0; i < _fadeSteps.length; i++) _fadeAt(i)],
    ).createShader(bounds),
    child: child,
  );
}
