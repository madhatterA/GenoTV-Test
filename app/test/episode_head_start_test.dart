import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/episode_head_start.dart';
import 'package:video_player/play_flow.dart';
import 'package:video_player/source_prefetch.dart';

final class _Provider implements SourceProvider {
  final asked = <String>[];
  @override
  String get id => 'p';
  @override
  String get displayName => 'P';
  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      MediaPage(items: [], hasMore: false);
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      MediaPage(items: [], hasMore: false);
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    asked.add(item.id);
    return const [];
  }

  @override
  Future<void> dispose() async {}
}

MediaItem _ep(int n) =>
    MediaItem(id: 'tmdb:tv:7:s1e$n', title: 'Show', kind: MediaKind.episode);

void main() {
  test('focus across 5 episodes quickly starts one prefetch; the next settled one replaces it', () async {
    final provider = _Provider();
    var cancelled = 0;
    final slot = PrefetchSlot(
      () => [
        PlayProviderEntry(
          id: 'p',
          name: 'P',
          provider: provider,
          cancel: () => cancelled++,
        ),
      ],
    );
    final head = EpisodeHeadStart(
      open: slot.open,
      close: slot.close,
      dwell: const Duration(milliseconds: 60),
    );
    for (var n = 1; n <= 5; n++) {
      head.settle(_ep(n));
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(provider.asked, isEmpty); // nothing yet: focus never stayed
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(provider.asked, [_ep(5).id]);
    expect(cancelled, 0);

    head.settle(_ep(2));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(provider.asked, [_ep(5).id, _ep(2).id]);
    expect(cancelled, 1); // the replaced one was cancelled
    expect(slot.current!.media.id, _ep(2).id);

    head.dispose(); // the page closes
    expect(cancelled, 2);
    expect(slot.current, isNull);
  });

  test('settling again on the open episode starts nothing', () async {
    final provider = _Provider();
    final slot = PrefetchSlot(
      () => [PlayProviderEntry(id: 'p', name: 'P', provider: provider)],
    );
    final head = EpisodeHeadStart(open: slot.open, close: slot.close);
    head.settle(_ep(1), after: Duration.zero);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    head.settle(_ep(1));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(provider.asked, hasLength(1));
    head.dispose();
  });
}
