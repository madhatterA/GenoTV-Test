import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/torrent/piece_mapper.dart';
import 'package:transport/src/torrent/piece_scheduler.dart';
import 'package:transport/src/torrent/torrent_sparse_source.dart';

void main() {
  int boundary(int head, int budgetEnd, Set<int> have) => requestBoundary(
        headPiece: head,
        budgetEnd: budgetEnd,
        have: have.contains,
        windowPieces: 33,
      );

  test('a file that fits is asked for one window at a time, not whole', () {
    expect(boundary(0, 1024, {}), 33);
  });

  test('the window slides from the first missing piece as pieces arrive', () {
    expect(boundary(0, 1024, {for (var p = 0; p < 33; p++) p}), 66);
    expect(boundary(0, 1024, {0, 1, 2, 40}), 36);
  });

  test('never past the budget', () {
    expect(boundary(0, 20, {}), 20);
    expect(boundary(1000, 1024, {}), 1024);
  });

  test('after a seek the window starts at the new head', () {
    expect(boundary(600, 1024, {for (var p = 0; p < 33; p++) p}), 633);
  });

  group('S52 / F6d: container header priority vs speculative tail demotion', () {
    test(
      'keeps leading pieces 0..2 at priority 7 (0, 50, 100 ms) and demotes speculative tail pieces to priority 6 (>= 1500 ms)',
      () {
        const pieceLength = 1024 * 1024; // 1 MiB
        const fileLength = 50 * 1024 * 1024; // 50 MiB (pieces 0..49)
        final mapper = PieceMapper(
          pieceLength: pieceLength,
          fileOffsetInTorrent: 0,
          fileLength: fileLength,
        );
        final ops = PieceScheduler.planContainerHeaders(
          mapper: mapper,
          available: RangeSet.empty(),
        );
        // Leading pieces 0..2 at priority 7; speculative tail pieces 48..49 at priority 6.
        expect(ops.map((o) => o.piece).toList(), [0, 1, 2, 48, 49]);
        final headOps = ops.where((o) => o.piece <= 2).toList();
        final tailOps = ops.where((o) => o.piece >= 48).toList();
        expect(headOps.every((o) => o.priority == 7), isTrue);
        expect(headOps.map((o) => o.deadlineMs).toList(), [0, 50, 100]);
        expect(tailOps.every((o) => o.priority == 6), isTrue);
        expect(
          tailOps.every((o) => o.deadlineMs != null && o.deadlineMs! >= 1500),
          isTrue,
        );
      },
    );

    test('skips already-available pieces and deduplicates small files keeping head priority 7', () {
      const pieceLength = 1024 * 1024;
      const fileLength = 3 * 1024 * 1024; // 3 MiB: pieces 0, 1, 2 all in leading 0..2
      final mapper = PieceMapper(
        pieceLength: pieceLength,
        fileOffsetInTorrent: 0,
        fileLength: fileLength,
      );
      final available = RangeSet.empty().add(
        const ByteRange(0, pieceLength - 1),
      );
      final ops = PieceScheduler.planContainerHeaders(
        mapper: mapper,
        available: available,
      );
      expect(ops.map((o) => o.piece).toList(), [1, 2]);
      expect(ops.every((o) => o.priority == 7), isTrue);
      expect(ops.map((o) => o.deadlineMs).toList(), [0, 50]);
    });

    test(
      'PieceScheduler.plan at playHead=0 keeps pieces 0..2 strictly above speculative tail and promotes tail to priority 7 only on EOF read',
      () {
        const pieceLength = 1024 * 1024;
        const fileLength = 100 * 1024 * 1024; // 100 MiB (pieces 0..99)
        final mapper = PieceMapper(
          pieceLength: pieceLength,
          fileOffsetInTorrent: 0,
          fileLength: fileLength,
        );
        final scheduler = PieceScheduler();
        final initial = scheduler.plan(
          playHead: 0,
          mapper: mapper,
          available: RangeSet.empty(),
          prioritizeContainerTail: true,
        );
        final headOps = initial.operations.where((o) => o.piece <= 2).toList();
        expect(headOps.map((o) => o.piece).toList(), [0, 1, 2]);
        expect(headOps.every((o) => o.priority == 7), isTrue);
        expect(headOps.map((o) => o.deadlineMs).toList(), [0, 50, 100]);

        final tailOps = initial.operations.where((o) => o.piece >= 98).toList();
        expect(tailOps.map((o) => o.piece), containsAll([98, 99]));
        expect(tailOps.every((o) => o.priority == 6), isTrue);
        expect(
          tailOps.every((o) => o.deadlineMs != null && o.deadlineMs! >= 1500),
          isTrue,
        );

        // When mpv actually reads near EOF, tail pieces are promoted to priority 7.
        final eofSchedule = scheduler.plan(
          playHead: fileLength - 4096,
          mapper: mapper,
          available: RangeSet.empty(),
        );
        final promotedPriorities = <int, int>{};
        eofSchedule.apply(
          clear: () {},
          prioritize: (piece, priority) => promotedPriorities[piece] = priority,
          deadline: (_, _) {},
          demandedPieces: [99],
        );
        expect(promotedPriorities[99], 7);
      },
    );
  });
}
