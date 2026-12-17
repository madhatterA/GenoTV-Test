import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

void main() {
  test('all TV screens scale uniformly to a 1280x720 canvas', () {
    expect(TvScale.designWidth, 1280);
    expect(TvScale.factorFor(960), closeTo(0.75, 0.0001));
    expect(TvScale.factorFor(1280), 1.0);
    expect(TvScale.factorFor(1920), closeTo(1.5, 0.0001));
    expect(TvScale.factorFor(3840), closeTo(3.0, 0.0001));
  });

  testWidgets(
    '1920x1080 TV: child sees 1280x720, 1.5x density, and noScaling textScaler',
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late MediaQueryData seen;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: MediaQueryData.fromView(
              tester.view,
            ).copyWith(textScaler: const TextScaler.linear(1.5)),
            child: TvScale(
              child: Builder(
                builder: (c) {
                  seen = MediaQuery.of(c);
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        ),
      );
      expect(seen.size, const Size(1280, 720));
      expect(seen.devicePixelRatio, closeTo(1.5, 0.0001));
      expect(seen.textScaler, TextScaler.noScaling);
    },
  );

  testWidgets(
    '960x540 Android TV @ DPR 2: child sees 1280x720, 1.5x density, noScaling',
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      late MediaQueryData seen;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: MediaQueryData.fromView(
              tester.view,
            ).copyWith(textScaler: const TextScaler.linear(1.3)),
            child: TvScale(
              child: Builder(
                builder: (c) {
                  seen = MediaQuery.of(c);
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        ),
      );
      expect(seen.size, const Size(1280, 720));
      expect(seen.devicePixelRatio, closeTo(1.5, 0.0001));
      expect(seen.textScaler, TextScaler.noScaling);
    },
  );

  testWidgets('1280x720 TV still clamps textScaler to TextScaler.noScaling', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late MediaQueryData seen;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: MediaQueryData.fromView(
            tester.view,
          ).copyWith(textScaler: const TextScaler.linear(1.4)),
          child: TvScale(
            child: Builder(
              builder: (c) {
                seen = MediaQuery.of(c);
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      ),
    );
    expect(seen.size, const Size(1280, 720));
    expect(seen.devicePixelRatio, 1);
    expect(seen.textScaler, TextScaler.noScaling);
  });

  testWidgets('review builds expose each proposed TV canvas width', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(960, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final width in [960.0, 1120.0, 1280.0]) {
      late MediaQueryData seen;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: MediaQueryData.fromView(tester.view),
            child: TvScale(
              reviewWidth: width,
              child: Builder(
                builder: (context) {
                  seen = MediaQuery.of(context);
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        ),
      );
      expect(seen.size.width, closeTo(width, 0.01));
      expect(seen.size.aspectRatio, closeTo(16 / 9, 0.0001));
    }
  });

  test('P11 3-tier proportional Rivulet token matrix (Phone / Desktop / TV)', () {
    final phoneType = RivuletTypeStyles.forFormFactor(
      RivuletColors.dark(),
      FormFactor.phone,
    );
    final desktopType = RivuletTypeStyles.forFormFactor(
      RivuletColors.dark(),
      FormFactor.desktop,
    );
    final tvType = RivuletTokens.dark(tv: true).typeStyles;

    expect(
      [
        phoneType.display.fontSize,
        phoneType.title.fontSize,
        phoneType.headline.fontSize,
        phoneType.body.fontSize,
        phoneType.label.fontSize,
        phoneType.caption.fontSize,
      ],
      [30, 22, 18, 15, 14, 13],
    );
    expect(
      [
        desktopType.display.fontSize,
        desktopType.title.fontSize,
        desktopType.headline.fontSize,
        desktopType.body.fontSize,
        desktopType.label.fontSize,
        desktopType.caption.fontSize,
      ],
      [34, 24, 19, 16, 15, 14],
    );
    expect(
      [
        tvType.display.fontSize,
        tvType.title.fontSize,
        tvType.headline.fontSize,
        tvType.body.fontSize,
        tvType.label.fontSize,
        tvType.caption.fontSize,
        tvType.panelRow.fontSize,
      ],
      [34, 24, 19, 16, 15, 14, 18],
    );

    expect(
      [
        RivuletControlSize.s.height(FormFactor.phone),
        RivuletControlSize.m.height(FormFactor.phone),
        RivuletControlSize.l.height(FormFactor.phone),
        RivuletControlSize.xl.height(FormFactor.phone),
      ],
      [36, 48, 56, 64],
    );
    expect(
      [
        RivuletControlSize.s.height(FormFactor.desktop),
        RivuletControlSize.m.height(FormFactor.desktop),
        RivuletControlSize.l.height(FormFactor.desktop),
        RivuletControlSize.xl.height(FormFactor.desktop),
      ],
      [32, 40, 48, 56],
    );
    expect(
      [
        RivuletControlSize.s.height(FormFactor.tv),
        RivuletControlSize.m.height(FormFactor.tv),
        RivuletControlSize.l.height(FormFactor.tv),
        RivuletControlSize.xl.height(FormFactor.tv),
      ],
      [32, 40, 48, 56],
    );

    expect(RivuletSpacing.gutter(FormFactor.phone), 16);
    expect(RivuletSpacing.gutter(FormFactor.desktop), 32);
    expect(RivuletSpacing.gutter(FormFactor.tv), 40);
    expect(RivuletSpacing.tvSafeY, 24);

    final phoneSizes = RivuletSizes.of(
      FormFactor.phone,
      const Size(390, 844),
    );
    final desktopSizes = RivuletSizes.of(
      FormFactor.desktop,
      const Size(1440, 900),
    );
    final tvSizes = RivuletSizes.of(FormFactor.tv, const Size(1280, 720));

    expect(phoneSizes.posterWidth, 112);
    expect(phoneSizes.continueCardWidth, 232);
    expect(phoneSizes.settingsRowMinHeight, 52);

    expect(desktopSizes.menuPanelWidth, 260);
    expect(desktopSizes.settingsRowMinHeight, 48);

    expect(tvSizes.posterWidth, 156);
    expect(tvSizes.continueCardWidth, 288);
    expect(tvSizes.menuPanelWidth, 280);
    expect(tvSizes.settingsRowMinHeight, 48);
  });
}
