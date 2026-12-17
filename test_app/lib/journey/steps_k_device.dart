// Section K: steps that only exist on a TV remote or a phone (the desktop
// journey has no equivalent). Desktop reports them NOT RUN.
import 'element_driver.dart' show ElementDriver;
import 'journey_core.dart';

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'K', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

void _only(JourneyContext c, String kind) {
  if (c.d.kind != kind) throw StepNotRun('$kind only; this run is ${c.d.kind}');
}

const _reviewWidth = int.fromEnvironment('GENOTV_TEST_TV_WIDTH');

StepList stepsK() => [
  if (_reviewWidth != 0)
    _s('K6', 'TV review canvas', 'read the layout width on Home',
        'the width matches the selected review build', (c) async {
      await c.goHome();
      final driver = c.rawDriver;
      if (driver is! ElementDriver) throw StepFail('the UI driver is unavailable');
      final width = driver.logicalWidth(k('home-screen'));
      c.check((width - _reviewWidth).abs() < 0.1,
          'Home uses $width points, expected $_reviewWidth');
      return '${width.round()} points';
    }),
  _s('K1', 'Back button returns one page at a time', 'open a title, press the system Back',
      'detail closes and Home shows; a second Back is not pressed (the app would close)', (c) async {
    if (c.d.kind == 'desktop') throw StepNotRun('tv/phone only; desktop uses Esc (step E7)');
    await c.openHomeTitle();
    c.must(k('detail-page'));
    await c.d.back();
    await c.pause(900);
    c.check(c.d.exists(k('home-screen')) && !c.d.exists(k('detail-page')), 'Back did not return to Home');
    return 'detail -> Home with one Back';
  }),
  _s('K2', 'Back on Home asks before leaving (double press exit)', 'press Back on Home',
      'a confirmation instead of closing', (c) async {
    if (c.d.kind == 'desktop') throw StepNotRun('tv/phone only');
    throw StepNotRun('the app has no exit confirmation: one Back on Home closes it, which would end '
        'the test run (feature gap for the owner, nothing to press safely)');
  }),
  _s('K3', 'Pull down on Home reloads', 'swipe down from the top of Home',
      'a refresh indicator shows and the rows come back', (c) async {
    if (c.isTv || c.d.kind != 'phone') {
      throw StepNotRun(
        c.isTv
            ? 'phone only; TV has no pull-to-refresh'
            : 'phone only; this run is ${c.d.kind}',
      );
    }
    await c.goHome();
    await c.d.scroll(Dir.up, ticks: 4);
    await c.pause(500);
    final seen = await _pull(c);
    await c.waitAny([k('row-0-item-0'), k('hero-focus-play'), k('hero-backdrop-band')], timeout: 20, record: false);
    c.check(seen, 'no refresh indicator appeared after pulling down');
    return 'pull-to-refresh indicator shown; rows back';
  }),
  _s('K5', 'Rotate the phone', 'rotate to landscape and back',
      'layout follows, nothing overflows', (c) async {
    _only(c, 'phone');
    throw StepNotRun('rotation needs the emulator (adb user_rotation); the app cannot rotate itself');
  }),
];

/// Swipes down from the top and reports whether a refresh indicator showed.
Future<bool> _pull(JourneyContext c) async {
  final d = c.rawDriver as dynamic;
  var seen = false;
  final pull = d.pullDown() as Future<void>;
  for (var i = 0; i < 30; i++) {
    seen = seen || (d.hasWidgetType('RefreshProgressIndicator') as bool);
    await c.pause(50);
  }
  await pull;
  return seen || (d.hasWidgetType('RefreshProgressIndicator') as bool);
}
