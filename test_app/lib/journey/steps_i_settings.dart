// Section I: Settings (every section, switch, dropdown) and Farsi pass.
import 'dart:ui' show Locale;

import 'package:core/core.dart' show SettingKind, appLanguageSetting, settingById;
import 'package:ui/ui.dart' show lookupAppStrings;

import 'element_driver.dart' show TouchDriver;
import 'journey_core.dart';
import 'steps_b_sidebar.dart';

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'I', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

Future<void> _openSettings(JourneyContext c) async {
  await c.goHome();
  await openDestination(c, 'settings');
  await c.waitAny([k('settings-search'), k('settings-root-scroll')], timeout: 6, record: false);
  await c.pause(400);
}

/// Exercises one settings page: every toggle flipped and restored, every
/// choice row opened, another value picked and the original put back.
Future<String> exerciseSettingsSection(JourneyContext c, String section) async {
  final rows = c.d
      .keysWithPrefix('setting-')
      .where((e) => e != 'setting-app.language' && e != 'setting-safety.pinHash')
      .toList();
  final lines = <String>[];
  final problems = <String>[];
  final driver = c.rawDriver;
  final settingsList = k('detail-$section');
  final initialOffset =
      driver is TouchDriver ? driver.scrollOffset(settingsList) : null;
  for (final row in rows) {
    final id = row.substring('setting-'.length);
    if (driver is TouchDriver && !c.d.exists(k(row))) {
      // These rows were present when this section opened. Restore that
      // position instead of swiping both ways after a choice or rebuild.
      if (initialOffset != null) driver.restoreScroll(settingsList, initialOffset);
      await c.pause(200);
    } else if (driver is! TouchDriver) {
      for (var i = 0; i < 6 && !c.d.exists(k(row)); i++) {
        await c.d.scroll(Dir.down, ticks: 2);
        await c.pause(200);
      }
      for (var i = 0; i < 12 && !c.d.exists(k(row)); i++) {
        await c.d.scroll(Dir.up, ticks: 2);
        await c.pause(200);
      }
    }
    if (!c.d.exists(k(row))) {
      problems.add('$id disappeared from $section');
      continue;
    }
    final original = c.settingsStore.read(id);
    if (c.d.isToggle(row)) {
      final v = c.d.toggleValue(row);
      await c.d.activate(k(row));
      await c.pause(300);
      if (c.d.toggleValue(row) == v) problems.add('$id switch did not flip');
      await c.d.activate(k(row));
      await c.pause(300);
      if (c.d.toggleValue(row) != v) problems.add('$id switch not restored');
      lines.add('$id switch');
    } else if (settingById(id).kind == SettingKind.number) {
      // A stepper: "-" drops the value by one step, "+" brings it back.
      final def = settingById(id);
      final en = lookupAppStrings(const Locale('en'));
      final box = c.d.rectOf(k(row));
      Target? button(String action, String label) {
        final direct = k('stepper-$id-$action');
        if (c.d.exists(direct)) return direct;
        for (final key in c.d.keysWithPrefix('')) {
          if (!key.endsWith('-$label')) continue;
          final r = c.d.rectOf(k(key));
          if (box != null && r != null && box.contains(r.center)) return k(key);
        }
        return null;
      }

      double stored() => double.tryParse(c.settingsStore.read(id) ?? def.defaultValue) ?? 0;
      final before = stored();
      final down = button('decrease', en.settings_decrease);
      final up = button('increase', en.settings_increase);
      if (down == null || up == null) {
        problems.add('$id has no -/+ buttons');
        continue;
      }
      final goesDown = before - def.step! >= def.min!;
      await c.d.activate(goesDown ? down : up);
      await c.pause(300);
      if ((stored() - before).abs() < 1e-9) problems.add('$id did not change');
      await c.d.activate(goesDown ? up : down);
      await c.pause(300);
      if ((stored() - before).abs() > 1e-9) problems.add('$id not restored');
      lines.add('$id stepper');
    } else {
      await c.d.activate(k(row));
      await c.pause(450);
      final opts = c.d.keysWithPrefix('choice-option-');
      if (opts.isEmpty) {
        if (c.d.exists(k('detail-$section'))) {
          // Never blindly pop detail-$section when no picker opened: doing so
          // leaves the section and drops all sibling rows.
          problems.add('$id opened no picker');
          continue;
        }
        await c.d.back();
        await c.pause(300);
        if (!c.d.exists(k(row)) && !c.d.exists(k('settings-root-scroll'))) await c.d.back();
        if (c.settingsStore.read(id) != original) problems.add('$id changed by opening the row');
        lines.add('$id opens something');
        continue;
      }
      final origKey = original == null ? null : 'choice-option-$original';
      final other = opts.firstWhere((o) => o != origKey, orElse: () => opts.first);
      await c.d.activate(k(other));
      await c.pause(400);
      if (origKey != null) {
        await c.d.activate(k(row));
        await c.pause(400);
        if (c.d.exists(k(origKey))) {
          await c.d.activate(k(origKey));
        } else {
          await c.d.back();
        }
        await c.pause(300);
      }
      if (c.settingsStore.read(id) != original) {
        // Put the stored value back directly so the user's settings stay intact.
        if (original == null) {
          await c.settingsStore.delete(id);
        } else {
          await c.settingsStore.write(id, original);
        }
        // An unset (default) value has no UI way back: picking an option stores it.
        if (original != null) problems.add('$id: value not restored through the UI (restored directly)');
      }
      lines.add('$id dropdown (${opts.length} options)');
    }
  }
  if (problems.isNotEmpty) throw StepFail('$section: ${problems.join('; ')}');
  return '$section: ${lines.length} rows: ${lines.join(', ')}';
}

StepList stepsI() => [
  _s('I1', 'Settings root and search', 'open Settings, search "subtitle", clear',
      'sections listed; search filters', (c) async {
    await _openSettings(c);
    final sections = c.d.keysWithPrefix('section-');
    c.check(sections.length >= 4, 'only ${sections.length} sections');
    final names = sections.map((s) => s.substring(8)).join(', ');
    if (c.d.exists(k('settings-search'))) {
      await c.d.typeInto(k('settings-search'), 'subtitle');
      await c.pause(700);
      final hits = c.d.keysWithPrefix('setting-').length;
      await c.d.typeInto(k('settings-search'), '');
      await c.pause(500);
      c.check(hits > 0 || c.d.exists(k('settings-search-none')), 'search showed nothing at all');
      return 'sections: $names; "subtitle" -> $hits rows';
    }
    return 'sections: $names';
  }),
  _s('I2', 'Every section: switches and dropdowns', 'open each section, flip/restore every row',
      'each row reacts; originals restored', (c) async {
    await _openSettings(c);
    final sections = c.d.keysWithPrefix('section-').where((s) => s != 'section-providers' && s != 'section-titleapi').toList();
    final out = <String>[];
    final fails = <String>[];
    for (final sec in sections) {
      await _openSettings(c);
      await c.d.activate(k(sec));
      await c.pause(700);
      final rows = c.d.keysWithPrefix('setting-').length;
      if (rows == 0) fails.add('$sec shows no settings');
      try {
        out.add(await exerciseSettingsSection(c, sec.substring(8)));
      } on StepFail catch (e) {
        fails.add(e.message);
      }
      await c.d.back();
      await c.pause(400);
    }
    if (fails.isNotEmpty) throw StepFail(fails.join(' | '));
    return out.join(' || ');
  }),
  _s('I3b', 'Title API page', 'open Title API', 'list of entries', (c) async {
    await _openSettings(c);
    await c.d.activate(k('section-titleapi'));
    await c.waitFor(k('title-api-list'), timeout: 6, record: false);
    final entries = c.d.keysWithPrefix('title-api-').length;
    c.check(entries > 0, 'no title-api entries');
    await c.d.back();
    return '$entries title-api keys';
  }),
  _s('I6', 'TMDB credits', 'open Settings and check the credits',
      'the TMDB logo and notice are present', (c) async {
    await _openSettings(c);
    await c.waitFor(k('tmdb-credit'), timeout: 8, record: false);
    c.must(k('tmdb-credit-logo'));
    await c.goHome();
    return 'logo and notice shown in Settings';
  }),
  _s('I5', 'Farsi pass', 'switch language to Farsi, visit Home/Search/detail/Settings, switch back',
      'layout stays LTR by design (ESCALATIONS phase-17): sidebar stays left; no English UI labels', (c) async {
    await _openSettings(c);
    final original = c.app.settingsStore.read('app.language');
    final issues = <String>[];
    try {
      await c.d.activate(k('setting-app.language'));
      await c.pause(500);
      final fa = c.d.keysWithPrefix('choice-option-').where((o) => o.contains('fa')).toList();
      if (fa.isEmpty) throw StepFail('no Farsi option (${c.d.keysWithPrefix('choice-option-')})');
      await c.d.activate(k(fa.first));
      await c.pause(1200);
      final latin = RegExp(r'^[A-Za-z][A-Za-z0-9 ,.&:+\-\x27/]{2,}$');
      List<String> english() => c.d.visibleTexts().where(latin.hasMatch).toSet().toList();
      issues.add('settings English: ${english().take(6).join(' / ')}');
      await c.goHome();
      await c.pause(800);
      final side = c.d.rectOf(k('menu-item-home'));
      if (side != null && side.center.dx > c.d.viewport.width / 2) issues.add('sidebar moved to the RIGHT in Farsi (layout is meant to stay LTR)');
      final chrome = c.d.textsWithin(k('desktop-sidebar')).where((s) => latin.hasMatch(s) && s != 'GenoTV').toList(); // the brand name stays Latin
      if (chrome.isNotEmpty) issues.add('sidebar English: ${chrome.join(' / ')}');
      await openDestination(c, 'search');
      await c.pause(600);
      issues.add('search English: ${english().take(5).join(' / ')}');
      await c.openHomeTitle();
      await c.pause(1500);
      issues.add('detail English labels: ${c.d.textsWithin(k('detail-actions')).where(latin.hasMatch).join(' / ')}');
    } finally {
      try {
        await _openSettings(c);
        if (c.d.exists(k('setting-app.language'))) {
          await c.d.activate(k('setting-app.language'));
          await c.pause(500);
          final en = c.d.keysWithPrefix('choice-option-').where((o) => o.endsWith('en') || o.endsWith('system')).toList();
          if (en.isNotEmpty) await c.d.activate(k(en.first));
          await c.pause(800);
        }
      } finally {
        // Through the live settings: a store-only write leaves the UI in Farsi.
        if (c.app.settingsStore.read('app.language') != original) {
          await c.app.settings.values.write(appLanguageSetting, original ?? appLanguageSetting.defaultValue);
        }
      }
    }
    final bad = issues.where((s) => s.contains('RIGHT') || s.contains('sidebar English')).toList();
    if (bad.isNotEmpty) throw StepFail(bad.join('; '));
    return issues.join(' | ');
  }),
];
