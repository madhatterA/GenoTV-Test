// The user's saved state (settings and likes) around a journey run: taken at
// the start, put back at the end, and also at the next start when a run was
// aborted before it could put it back.
import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

class StateSnapshot {
  StateSnapshot(this.store, this.favourites, this.file);
  final SettingsStore store;
  final FavouritesRepository favourites;
  final File file;

  Future<void> restoreIfLeftOver() async {
    if (await file.exists()) await restore();
  }

  Future<void> take() async {
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode({
        // app.language lives outside settingDefs; a failed Farsi step must not leak it.
        'settings': {for (final def in [...settingDefs, appLanguageSetting]) def.id: store.read(def.id)},
        'favourites': await favourites.all(),
      }),
    );
  }

  Future<void> restore() async {
    final saved = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    final settings = (saved['settings'] as Map<String, dynamic>);
    for (final MapEntry(:key, :value) in settings.entries) {
      if (value == null) {
        if (store.read(key) != null) await store.delete(key);
      } else if (store.read(key) != value) {
        await store.write(key, value as String);
      }
    }
    final wanted = (saved['favourites'] as List<dynamic>)
        .cast<String>()
        .toSet();
    final current = (await favourites.all()).toSet();
    for (final id in wanted.difference(current)) {
      await favourites.setFavourite(id, true);
    }
    for (final id in current.difference(wanted)) {
      await favourites.setFavourite(id, false);
    }
    await file.delete();
  }
}
