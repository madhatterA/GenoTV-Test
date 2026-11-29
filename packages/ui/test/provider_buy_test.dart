import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

const _urls = <String, String>{
  'source-a': 'https://source-a.example/pricing',
  'source-b': 'https://source-b.example/account/register/',
  'source-c': 'https://source-c.example',
};

Widget _app(Widget home, {Locale? locale}) => MaterialApp(
  locale: locale,
  supportedLocales: const [Locale('en'), Locale('fa')],
  localizationsDelegates: AppStrings.localizationsDelegates,
  theme: AppTheme.dark(tv: false),
  home: home,
);

Widget _settings(bool signedIn, List<Uri> bought, {Locale? locale}) => _app(
  ProvidersScreen(
    load: () async => [
      for (final e in _urls.entries)
        UiProviderAccount(
          id: e.key,
          name: e.key,
          login: UiProviderLogin.credentials,
          buyUrl: Uri.parse(e.value),
          loggedIn: signedIn,
        ),
    ],
    onCredentials: (_, _, _) async => null,
    onStartQr: (_) async => throw UnimplementedError(),
    onPollQr: (_, _) async => false,
    onLogout: (_) async {},
    onBuy: (url) async => bought.add(url),
  ),
  locale: locale,
);

List<UiProviderOption> _options({required bool signedOut}) => [
  for (final id in _urls.keys)
    UiProviderOption(
      id: id,
      name: id,
      state: UiProviderState.failed,
      message: 'Log in to this provider first.',
      needsLogin: signedOut,
    ),
];

Widget _playFlow(bool signedOut, List<String> bought, {Locale? locale}) => _app(
  PlaySourceScreen(
    title: 'T',
    providers: _options(signedOut: signedOut),
    streams: const UiStreamListNone(),
    onProviderSelected: (_) {},
    onStreamSelected: (_) {},
    onBack: () {},
    onLogin: () => bought.add('login'),
  ),
  locale: locale,
);

void main() {
  void bigView(WidgetTester t) {
    t.view.physicalSize = const Size(1280, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
  }

  testWidgets('settings: signed out shows Buy and opens each provider URL', (
    tester,
  ) async {
    bigView(tester);
    final bought = <Uri>[];
    await tester.pumpWidget(_settings(false, bought));
    await tester.pumpAndSettle();
    for (final e in _urls.entries) {
      final key = find.byKey(ValueKey('provider-buy-${e.key}'));
      await tester.ensureVisible(key);
      await tester.tap(key);
      await tester.pumpAndSettle();
      expect(bought.last, Uri.parse(e.value));
    }
    expect(bought, hasLength(3));
    expect(find.text('Buy'), findsNWidgets(3));
  });

  testWidgets('settings: signed in shows no Buy', (tester) async {
    bigView(tester);
    await tester.pumpWidget(_settings(true, <Uri>[]));
    await tester.pumpAndSettle();
    for (final id in _urls.keys) {
      expect(find.byKey(ValueKey('provider-buy-$id')), findsNothing);
    }
  });

  testWidgets('settings: Farsi label is «خرید اشتراک»', (tester) async {
    bigView(tester);
    await tester.pumpWidget(
      _settings(false, <Uri>[], locale: const Locale('fa')),
    );
    await tester.pumpAndSettle();
    expect(find.text('خرید اشتراک'), findsNWidgets(3));
  });

  testWidgets('play flow: sign-in-needed row shows Login, not Buy', (
    tester,
  ) async {
    bigView(tester);
    final taps = <String>[];
    await tester.pumpWidget(_playFlow(true, taps));
    await tester.pumpAndSettle();
    expect(find.text('Buy'), findsNothing);
    expect(find.text('Log in'), findsNWidgets(3));
    for (final id in _urls.keys) {
      await tester.tap(find.byKey(ValueKey('provider-login-$id')));
    }
    expect(taps, ['login', 'login', 'login']);
  });

  testWidgets('play flow: no sign-in failure means no Login', (tester) async {
    bigView(tester);
    await tester.pumpWidget(_playFlow(false, <String>[]));
    await tester.pumpAndSettle();
    expect(find.text('Log in'), findsNothing);
  });

  testWidgets('play flow: Farsi label on the row', (tester) async {
    bigView(tester);
    await tester.pumpWidget(
      _playFlow(true, <String>[], locale: const Locale('fa')),
    );
    await tester.pumpAndSettle();
    expect(find.text('ورود'), findsNWidgets(3));
  });

  testWidgets('failed panel: sign-in needed shows Login and no app.unexpected', (
    tester,
  ) async {
    bigView(tester);
    final taps = <String>[];
    await tester.pumpWidget(
      _app(
        PlaySourceScreen(
          title: 'T',
          providers: _options(signedOut: true),
          selectedProviderId: 'source-b',
          streams: const UiStreamListFailed(
            'Log in to this provider first.',
            needsLogin: true,
          ),
          onProviderSelected: (_) {},
          onStreamSelected: (_) {},
          onBack: () {},
          onLogin: () => taps.add('login'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Unable to continue'), findsNothing);
    expect(find.textContaining('app.unexpected'), findsNothing);
    expect(find.text('Show code'), findsNothing);
    expect(find.text('Log in to this provider first.'), findsWidgets);
    await tester.tap(find.widgetWithText(AppButton, 'Log in'));
    expect(taps, ['login']);
  });
}
