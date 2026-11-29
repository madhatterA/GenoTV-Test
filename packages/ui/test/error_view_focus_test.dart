import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

void main() {
  // Retry must take focus even when another node already holds it, and
  // Select must trigger it.
  testWidgets('ErrorView focuses Retry and Select retries', (tester) async {
    var retried = 0;
    final other = FocusNode();
    addTearDown(other.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: true),
        home: Column(
          children: [
            Focus(focusNode: other, autofocus: true, child: const Text('x')),
            Expanded(
              child: ErrorView(
                failure: const CancelledFailure(),
                onRetry: () => retried++,
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(other.hasFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(retried, 1);
  });
}
