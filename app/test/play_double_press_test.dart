import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

/// Roadmap 1.5 (bug_history 2026-11-05): Play pressed twice quickly must not
/// open two source lists. The press opens the list the way the app does (a
/// full-screen AppPageRoute, or a sheet on phones); once its first frame is
/// up, a second press lands on the list, not on the Play button.
void main() {
  for (final sheet in [false, true]) {
    testWidgets('second Play press after the first frame opens nothing more (${sheet ? 'sheet' : 'route'})', (tester) async {
      var opened = 0;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  key: const Key('play'),
                  onPressed: () {
                    opened++;
                    Widget list(BuildContext c) =>
                        const Scaffold(body: SizedBox.expand());
                    if (sheet) {
                      showAppSheet<void>(context, list);
                    } else {
                      Navigator.of(context, rootNavigator: true).push<void>(
                        AppPageRoute<void>(fullscreenDialog: true, builder: list),
                      );
                    }
                  },
                  child: const Text('Play'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('play')));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tap(find.byKey(const Key('play')), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(opened, 1);
    });
  }
}
