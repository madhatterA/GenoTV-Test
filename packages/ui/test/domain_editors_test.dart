import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

Widget _app(Widget home) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: false),
  home: home,
);

Future<void> _type(WidgetTester tester, String text) async {
  await tester.enterText(
    find.descendant(
      of: find.byKey(const ValueKey('domain-field')),
      matching: find.byType(EditableText),
    ),
    text,
  );
}

void main() {
  testWidgets(
    'Title API and Provider domain editors show, save, reject, reset',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final titleDomains = {'tmdb': 'https://api.themoviedb.org'};
      const defaultProxy = 'https://proxy.genotv.net';
      var proxy = defaultProxy;
      final providerDomains = {'source-a': 'https://source-a.example'};
      bool valid(String? raw) => raw == null || raw.startsWith('http');

      await tester.pumpWidget(
        _app(
          TitleApiScreen(
            load: () => [
              UiTitleApiEntry(
                id: 'tmdb',
                name: 'TMDB',
                domain: titleDomains['tmdb']!,
              ),
            ],
            onReorder: (_, _) async {},
            onReset: () async {},
            proxy: (
              load: () => proxy,
              save: (raw) async {
                if (!valid(raw)) return 'domain.invalid';
                proxy = raw ?? defaultProxy;
                return null;
              },
            ),
            onDomain: (id, raw) async {
              if (!valid(raw)) return 'domain.invalid';
              titleDomains[id] = raw ?? 'https://api.themoviedb.org';
              return null;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('https://api.themoviedb.org'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('title-api-edit-tmdb')));
      await tester.pumpAndSettle();
      await _type(tester, 'ftp://x');
      await tester.tap(find.byKey(const ValueKey('domain-save')));
      await tester.pumpAndSettle();
      expect(
        find.text('Enter an http or https address with a host.'),
        findsOneWidget,
      );
      await _type(tester, 'http://1.2.3.4:8080');
      await tester.tap(find.byKey(const ValueKey('domain-save')));
      await tester.pumpAndSettle();
      expect(find.text('http://1.2.3.4:8080'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('title-api-edit-tmdb')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('domain-default')));
      await tester.pumpAndSettle();
      expect(find.text('https://api.themoviedb.org'), findsOneWidget);

      final proxyEditor = find.byKey(const ValueKey('provider-proxy-domain-edit'));
      await tester.ensureVisible(proxyEditor);
      await tester.tap(proxyEditor);
      await tester.pumpAndSettle();
      await _type(tester, 'https://proxy.example.test');
      await tester.tap(find.byKey(const ValueKey('domain-save')));
      await tester.pumpAndSettle();
      expect(find.text('https://proxy.example.test'), findsOneWidget);
      expect(find.byKey(const ValueKey('title-api-proxy')), findsNothing);
      await tester.tap(proxyEditor);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('domain-default')));
      await tester.pumpAndSettle();
      expect(proxy, defaultProxy);

      await tester.pumpWidget(
        _app(
          ProvidersScreen(
            load: () async => [
              UiProviderAccount(
                id: 'source-a',
                name: 'Source A',
                domain: providerDomains['source-a'],
              ),
              const UiProviderAccount(id: 'torrents', name: 'Torrents'),
            ],
            onCredentials: (_, _, _) async => null,
            onStartQr: (_) async => throw UnimplementedError(),
            onPollQr: (_, _) async => false,
            onLogout: (_) async {},
            onBuy: (_) async {},
            onDomain: (id, raw) async {
              if (!valid(raw)) return 'domain.invalid';
              providerDomains[id] = raw ?? 'https://source-a.example';
              return null;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('source-a.example'), findsNothing);
      expect(find.text('Change Domain'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('provider-domain-edit-torrents')),
        findsNothing,
      );
      await tester.tap(
        find.byKey(const ValueKey('provider-domain-edit-source-a')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('source-a.example'), findsOneWidget);
      await _type(tester, 'https://test.example.ai:8888/path');
      await tester.tap(find.byKey(const ValueKey('domain-save')));
      await tester.pumpAndSettle();
      expect(providerDomains['source-a'], 'https://test.example.ai:8888/path');
    },
  );

  testWidgets('domain button reads «تغییر دامنه» in Farsi', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('fa'),
        supportedLocales: const [Locale('en'), Locale('fa')],
        localizationsDelegates: AppStrings.localizationsDelegates,
        theme: AppTheme.dark(tv: false),
        home: ProvidersScreen(
          load: () async => [
            const UiProviderAccount(
              id: 'source-a',
              name: 'Source A',
              domain: 'https://source-a.example',
            ),
          ],
          onCredentials: (_, _, _) async => null,
          onStartQr: (_) async => throw UnimplementedError(),
          onPollQr: (_, _) async => false,
          onLogout: (_) async {},
          onBuy: (_) async {},
          onDomain: (_, _) async => null,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('تغییر دامنه'), findsOneWidget);
    expect(find.textContaining('server-hi-speed-iran.info'), findsNothing);
  });
}
