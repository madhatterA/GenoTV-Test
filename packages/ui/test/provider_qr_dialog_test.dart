import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

Widget _app({
  required Future<UiQrLogin> Function(String) start,
  required Future<bool> Function(String, UiQrLogin) poll,
  Future<void> Function(String)? copy,
  Future<void> Function(Uri)? onBuy,
  bool buyAsQr = false,
}) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: false),
  home: Scaffold(
    body: ProvidersScreen(
      load: () async => const <UiProviderAccount>[
        UiProviderAccount(
          id: 'source-a',
          name: 'Source A',
          login: UiProviderLogin.qr,
        ),
      ],
      onCredentials: (_, _, _) async => null,
      onStartQr: start,
      onPollQr: poll,
      onLogout: (_) async {},
      onBuy: onBuy ?? (_) async {},
      copyLink: copy,
      buyAsQr: buyAsQr,
    ),
  ),
);

final class _Failure extends ProviderFailure {
  const _Failure(String message) : super(code: 'provider.auth_required', message: message);
}

void main() {
  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('provider-login-source-a')));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 600));
  }

  final login = UiQrLogin(
    code: 'tok',
    url: Uri.parse('https://source-a.example/qr/abc'),
    expiresIn: const Duration(seconds: 5),
    pollEvery: const Duration(seconds: 1),
  );

  testWidgets('QR shown, polled at its own pace, closes when approved', (tester) async {
    var polls = 0;
    await tester.pumpWidget(
      _app(start: (_) async => login, poll: (_, _) async => ++polls >= 2),
    );
    await open(tester);
    expect(find.byKey(const ValueKey('provider-qr')), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const ValueKey('provider-qr')), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(polls, 2);
    expect(find.byKey(const ValueKey('provider-qr')), findsNothing);
  });

  testWidgets('expires after its own limit and offers a new code', (tester) async {
    final short = UiQrLogin(
      code: 'tok',
      url: login.url,
      expiresIn: const Duration(milliseconds: 1),
      pollEvery: const Duration(seconds: 1),
    );
    await tester.pumpWidget(_app(start: (_) async => short, poll: (_, _) async => false));
    await open(tester);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(seconds: 1));
    final s = lookupAppStrings(const Locale('en'));
    expect(find.text(s.providers_codeExpired), findsOneWidget);
    expect(find.text(s.providers_newCode), findsOneWidget);
  });

  testWidgets('a provider failure shows its own message, not the code', (tester) async {
    await tester.pumpWidget(
      _app(
        start: (_) async => login,
        poll: (_, _) async => throw const _Failure('Source A blocked by Cloudflare on this network.'),
      ),
    );
    await open(tester);
    // Three failed polls in a row end the dialog.
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('Source A blocked by Cloudflare on this network.'), findsOneWidget);
    expect(find.textContaining('provider.auth_required'), findsNothing);
  });

  testWidgets('Copy link and Open in browser call their callbacks; tvOS hides Open', (tester) async {
    String? copied;
    Uri? opened;
    await tester.pumpWidget(
      _app(
        start: (_) async => login,
        poll: (_, _) async => false,
        copy: (text) async => copied = text,
        onBuy: (url) async => opened = url,
      ),
    );
    await open(tester);
    await tester.tap(find.byKey(const ValueKey('qr-copy-link')));
    await tester.pump();
    expect(copied, 'https://source-a.example/qr/abc');
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text(lookupAppStrings(const Locale('en')).providers_linkCopied), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('qr-open-link')));
    await tester.pump();
    expect(opened, login.url);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));

    await tester.pumpWidget(
      _app(start: (_) async => login, poll: (_, _) async => false, buyAsQr: true),
    );
    await open(tester);
    expect(find.byKey(const ValueKey('qr-copy-link')), findsOneWidget);
    expect(find.byKey(const ValueKey('qr-open-link')), findsNothing);
  });

  testWidgets('a provider sign-in failure stops polling at once', (tester) async {
    var polls = 0;
    await tester.pumpWidget(
      _app(
        start: (_) async => login,
        poll: (_, _) async {
          polls++;
          throw const _Failure('Source A sign-in failed: no session.');
        },
      ),
    );
    await open(tester);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 3));
    expect(polls, 1);
    expect(find.text('Source A sign-in failed: no session.'), findsOneWidget);
  });
}
