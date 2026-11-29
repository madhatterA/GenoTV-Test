import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'harness/native_fixture.dart';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/storage_policy.dart';
import 'package:transport/src/torrent/lt_ffi_session.dart';
import 'package:transport/transport.dart';

const _mib = 1024 * 1024;
const _gib = 1024 * _mib;

class _Fs extends FsNative {
  _Fs(this.free, this.ram);
  final int free;
  final int ram;
  @override
  int freeBytes(String path) => free;
  @override
  int totalRamBytes() => ram;
}

Uint8List _bytes(int start, int count) {
  final out = Uint8List(count);
  for (var i = 0; i < count; i++) {
    final at = start + i;
    out[i] = (at * 31 + (at >> 8)) & 0xff;
  }
  return out;
}

Future<String> _magnet(Directory work, int total) async {
  final media = File('${work.path}/seed/clip.bin')..createSync(recursive: true);
  final raf = media.openSync(mode: FileMode.write);
  for (var at = 0; at < total; at += _mib) {
    raf.writeFromSync(_bytes(at, _mib));
  }
  raf.closeSync();
  final seeder = await startNativeFixture(['test/harness/torrent_seeder.py', media.path]);
  final magnet = Completer<String>();
  seeder.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
    if (line.startsWith('magnet=') && !magnet.isCompleted) magnet.complete(line.substring(7));
  });
  unawaited(seeder.stderr.drain<void>());
  return magnet.future.timeout(const Duration(seconds: 30));
}

Future<Uint8List> _read(Uri uri, int from, int to) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(uri);
    req.headers.set('range', 'bytes=$from-$to');
    final res = await req.close();
    final out = BytesBuilder();
    await for (final chunk in res) {
      out.add(chunk);
    }
    return out.takeBytes();
  } finally {
    client.close(force: true);
  }
}

/// Minimal bencode reader: ints, byte strings (as Uint8List), lists, dicts.
Object _bdecode(Uint8List d, [List<int>? at]) {
  final pos = at ?? [0];
  final c = d[pos[0]];
  if (c == 0x69) {
    final end = d.indexOf(0x65, pos[0]);
    final v = int.parse(ascii.decode(d.sublist(pos[0] + 1, end)));
    pos[0] = end + 1;
    return v;
  }
  if (c == 0x6c || c == 0x64) {
    pos[0]++;
    final items = <Object>[];
    while (d[pos[0]] != 0x65) {
      items.add(_bdecode(d, pos));
    }
    pos[0]++;
    if (c == 0x6c) return items;
    return <String, Object>{
      for (var i = 0; i < items.length; i += 2) ascii.decode(items[i] as Uint8List): items[i + 1],
    };
  }
  final colon = d.indexOf(0x3a, pos[0]);
  final length = int.parse(ascii.decode(d.sublist(pos[0], colon)));
  pos[0] = colon + 1 + length;
  return Uint8List.sublistView(d, colon + 1, colon + 1 + length);
}

Map<String, Object> _resumeDict(Uint8List data) => _bdecode(data) as Map<String, Object>;

void main() {
  late Directory work;
  late MemoryLogger logger;
  setUp(() async {
    work = await Directory.systemTemp.createTemp('ram-torrent-');
    addTearDown(() => work.delete(recursive: true));
    logger = MemoryLogger();
  });

  group('sizes', () {
    test('B_ram: 10% of RAM, 64-512 MiB, halved at 2 GiB or less', () {
      expect(ramBudgetBytes(1 * _gib), 64 * _mib);
      expect(ramBudgetBytes(2 * _gib) ~/ _mib, 102);
      expect(ramBudgetBytes(4 * _gib) ~/ _mib, 409);
      expect(ramBudgetBytes(16 * _gib), 512 * _mib);
      expect(ramBudgetBytes(64 * _gib), 512 * _mib);
    });

    test('ring: B_ram, at least eight whole pieces', () {
      expect(torrentRingBytes(102 * _mib, 16 * _mib), 128 * _mib);
      expect(torrentRingBytes(102 * _mib, 1 * _mib), 102 * _mib);
      expect(torrentRingBytes(512 * _mib, 4 * _mib), 512 * _mib);
      expect(torrentRingBytes(512 * _mib, 128 * _mib), 1024 * _mib);
    });
  });

  group('storage mode', () {
    Future<StreamSourceImpl> opened(int free, {int ram = 640 * _mib}) async {
      final s = StreamSourceImpl(
        logger: logger,
        cacheDir: Directory('${work.path}/cache'),
        fs: _Fs(free, ram),
        measureDiskSpeed: false,
      );
      addTearDown(s.dispose);
      return s;
    }

    Future<StreamHandle> open(StreamSourceImpl s, String magnet, {TransportOptions options = const TransportOptions()}) =>
        s.open(SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(magnet)), options: options).timeout(const Duration(seconds: 60));

    bool logged(String text) => logger.records.any((r) => r.message.contains(text));

    test('too little disk, Minimal, or a full disk: the torrent plays from memory with zero disk bytes', () async {
      final magnet = await _magnet(work, 8 * _mib);
      for (final (free, options) in <(int, TransportOptions)>[
        (400 * _mib, const TransportOptions()),
        (1 * _gib, const TransportOptions()),
        (100 * _gib, const TransportOptions(cacheLimitBytes: 0)),
      ]) {
        logger = MemoryLogger();
        final s = await opened(free);
        final handle = await open(s, magnet, options: options);
        expect(logged('storage=ram'), isTrue, reason: 'free=$free');
        expect(await _read(handle.playbackUri, 0, 4095), _bytes(0, 4096));
        await handle.dispose();
        await s.dispose();
        final payload = Directory('${work.path}/cache').existsSync()
            ? Directory('${work.path}/cache').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('clip.bin'))
            : <File>[];
        expect(payload, isEmpty, reason: 'free=$free');
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('plenty of disk: the torrent uses the disk window, not memory', () async {
      final magnet = await _magnet(work, 8 * _mib);
      final s = await opened(100 * _gib);
      final handle = await open(s, magnet);
      expect(logged('storage=ram'), isFalse);
      expect(logged('mode=fullFile') || logged('mode=window'), isTrue);
      await handle.dispose();
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a torrent in memory is not counted in the disk cache budget', () async {
      final magnet = await _magnet(work, 8 * _mib);
      final s = await opened(1 * _gib);
      final handle = await open(s, magnet);
      expect(await _read(handle.playbackUri, 0, 4 * _mib - 1), _bytes(0, 4 * _mib));
      expect(await s.cacheUsedBytes(), lessThan(1 * _mib));
      await handle.dispose();
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  test('in-memory torrent: bytes match, nothing on disk, far seeks drop and re-download, memory stays under 2 x ring', () async {
    const total = 200 * _mib;
    final magnet = await _magnet(work, total);
    final cache = Directory('${work.path}/cache');
    final s = StreamSourceImpl(
      logger: logger,
      cacheDir: cache,
      fs: _Fs(1 * _gib, 640 * _mib),
      measureDiskSpeed: false,
    );
    addTearDown(s.dispose);
    final handle = await s
        .open(SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(magnet)))
        .timeout(const Duration(seconds: 60));
    final lt = s.nativeTorrentSession!;
    final hash = lt.infoHashOf(Uint8List.fromList(utf8.encode(magnet)), magnet: true);
    final ring = torrentRingBytes(ramBudgetBytes(640 * _mib), 1 * _mib);
    var peak = 0;
    void sample() {
      final held = lt.ramBytes(hash);
      if (held > peak) peak = held;
      expect(held, lessThanOrEqualTo(2 * ring));
    }

    Future<void> readAt(int from, int count) async {
      final got = await _read(handle.playbackUri, from, from + count - 1).timeout(const Duration(seconds: 60));
      expect(got.length, count);
      expect(got, _bytes(from, count), reason: 'bytes at $from');
      sample();
    }

    await readAt(0, 20 * _mib);
    await handle.seekHint(150 * _mib);
    await readAt(150 * _mib, 20 * _mib);
    // Back into the region that was dropped while playing at 150 MiB.
    await handle.seekHint(0);
    await readAt(0, 8 * _mib);
    await handle.seekHint(120 * _mib);
    await readAt(120 * _mib, 8 * _mib);
    expect(peak, greaterThan(0));
    final disk = cache.existsSync()
        ? cache.listSync(recursive: true).whereType<File>().where((f) => f.path.contains('clip.bin')).toList()
        : <File>[];
    expect(disk, isEmpty, reason: 'no payload file in the cache directory');
    await handle.dispose();
    expect(lt.ramBytes(hash), -1, reason: 'released on close');
  }, timeout: const Timeout(Duration(minutes: 4)));

  test('resume data of an in-memory torrent claims no pieces', () async {
    final magnet = await _magnet(work, 16 * _mib);
    final session = LtFfiSession();
    addTearDown(session.dispose);
    final save = Directory('${work.path}/lt')..createSync();
    final hash = session.infoHashOf(Uint8List.fromList(utf8.encode(magnet)), magnet: true);
    session.ramRegister(hash, 64 * _mib);
    final torrent = session.addMagnet(magnet, savePath: save.path);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (!torrent.metadataReady && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(torrent.metadataReady, isTrue, reason: session.error);
    while (DateTime.now().isBefore(deadline) && torrent.pieceBitfield().where((b) => b != 0).length < 4) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(torrent.pieceBitfield().where((b) => b != 0).length, greaterThanOrEqualTo(4), reason: 'pieces downloaded in memory');
    final resume = torrent.saveResume();
    final dict = _resumeDict(resume);
    final pieces = dict['pieces'] as Uint8List?;
    // libtorrent leaves the key out when no piece is claimed.
    expect((pieces ?? Uint8List(0)).every((b) => b == 0), isTrue, reason: 'no have bit in the resume pieces bitfield');
    final unfinished = dict['unfinished'] as List<Object>?;
    expect(unfinished ?? const [], isEmpty);
    // A disk-mode open of that resume data finds no piece it would have to read from the file.
    final second = LtFfiSession();
    addTearDown(second.dispose);
    final again = second.loadResume(resume, savePath: save.path, payloadPaused: true);
    expect(again.metadataReady, isTrue);
    expect(again.pieceBitfield().where((b) => b != 0), isEmpty);
    expect(save.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('clip.bin')), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('stored resume data that claims pieces is stripped when the torrent opens in memory', () async {
    final magnet = await _magnet(work, 16 * _mib);
    final diskSession = LtFfiSession();
    addTearDown(diskSession.dispose);
    final save = Directory('${work.path}/lt-disk')..createSync();
    final onDisk = diskSession.addMagnet(magnet, savePath: save.path);
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (DateTime.now().isBefore(deadline) &&
        (!onDisk.metadataReady || onDisk.pieceBitfield().where((b) => b != 0).length < 16)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final resume = onDisk.saveResume();
    final claimed = (_resumeDict(resume)['pieces'] as Uint8List?) ?? Uint8List(0);
    expect(claimed.any((b) => b != 0), isTrue, reason: 'the disk-mode resume data claims pieces');
    final second = LtFfiSession();
    addTearDown(second.dispose);
    final hash = second.infoHashOf(resume);
    second.ramRegister(hash, 64 * _mib);
    final inMemory = second.loadResume(resume, savePath: '${work.path}/lt-mem', payloadPaused: true);
    expect(inMemory.metadataReady, isTrue);
    expect(inMemory.pieceBitfield().where((b) => b != 0), isEmpty);
    expect(second.ramBytes(hash), 0);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
