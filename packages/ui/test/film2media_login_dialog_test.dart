import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/l10n_gen/app_strings.dart';
import 'package:ui/src/settings/providers_screen.dart';
import 'package:ui/src/theme/app_theme.dart';

void main() {
  testWidgets('Film2Media settings collects a human CAPTCHA and refreshes it', (
    tester,
  ) async {
    var started = 0;
    var submissions = 0;
    var submitted = false;
    final png = Uint8List.fromList(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: Scaffold(
          body: ProvidersScreen(
            load: () async => const [
              UiProviderAccount(
                id: 'film2media',
                name: 'Film2Media',
                login: UiProviderLogin.captcha,
              ),
            ],
            onCredentials: (_, _, _) async => null,
            onStartCaptcha: (_) async {
              started++;
              return png;
            },
            onSubmitCaptcha: (_, user, password, captcha) async {
              submissions++;
              submitted =
                  user == 'viewer' &&
                  password == 'secret' &&
                  captcha == 'human answer';
              return submitted ? null : 'Incorrect fields';
            },
            onStartQr: (_) async => throw UnimplementedError(),
            onPollQr: (_, _) async => false,
            onLogout: (_) async {},
            onBuy: (_) async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('provider-login-film2media')));
    await tester.pumpAndSettle();

    expect(started, 1);
    expect(find.byType(Image), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('film2media-user')),
      'viewer',
    );
    await tester.enterText(
      find.byKey(const ValueKey('film2media-password')),
      'secret',
    );
    await tester.enterText(
      find.byKey(const ValueKey('film2media-captcha')),
      'wrong answer',
    );
    await tester.tap(find.byKey(const ValueKey('film2media-submit')));
    await tester.pumpAndSettle();
    expect(submissions, 1);
    expect(started, 2);
    expect(find.text('Incorrect fields'), findsOneWidget);
    expect(find.text('wrong answer'), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('film2media-captcha')),
      'human answer',
    );
    await tester.tap(find.byKey(const ValueKey('film2media-submit')));
    await tester.pumpAndSettle();
    expect(submitted, isTrue);
    expect(submissions, 2);
    expect(find.byKey(const ValueKey('film2media-submit')), findsNothing);
  });

  testWidgets('ValaMovie settings reuses the human CAPTCHA login dialog', (
    tester,
  ) async {
    var submitted = false;
    final png = Uint8List.fromList(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: Scaffold(
          body: ProvidersScreen(
            load: () async => const [
              UiProviderAccount(
                id: 'valamovie',
                name: 'ValaMovie',
                login: UiProviderLogin.captcha,
              ),
            ],
            onCredentials: (_, _, _) async => null,
            onStartCaptcha: (id) async {
              expect(id, 'valamovie');
              return png;
            },
            onSubmitCaptcha: (id, user, password, captcha) async {
              expect(id, 'valamovie');
              submitted =
                  user == 'viewer' && password == 'secret' && captcha == '9876';
              return null;
            },
            onStartQr: (_) async => throw UnimplementedError(),
            onPollQr: (_, _) async => false,
            onLogout: (_) async {},
            onBuy: (_) async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('provider-login-valamovie')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('valamovie-user')),
      'viewer',
    );
    await tester.enterText(
      find.byKey(const ValueKey('valamovie-password')),
      'secret',
    );
    await tester.enterText(
      find.byKey(const ValueKey('valamovie-captcha')),
      '9876',
    );
    await tester.tap(find.byKey(const ValueKey('valamovie-submit')));
    await tester.pumpAndSettle();
    expect(submitted, isTrue);
    expect(find.byKey(const ValueKey('valamovie-submit')), findsNothing);
  });
}
