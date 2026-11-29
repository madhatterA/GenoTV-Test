import 'package:flutter_test/flutter_test.dart';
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
}
