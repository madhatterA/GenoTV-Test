import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Streaming pure-Dart SHA-256 implementation (no external package dependency).
///
/// Initial hash values and round constants are derived directly from the
/// fractional parts of the square roots and cube roots of the first primes.
final class Sha256Digest {
  Sha256Digest() {
    reset();
  }

  static final List<int> _initialHash = _computeInitialHash();
  static final List<int> _roundConstants = _computeRoundConstants();

  static List<int> _firstPrimes(int count) {
    final primes = <int>[];
    var candidate = 2;
    while (primes.length < count) {
      var isPrime = true;
      for (final p in primes) {
        if (p * p > candidate) break;
        if (candidate % p == 0) {
          isPrime = false;
          break;
        }
      }
      if (isPrime) primes.add(candidate);
      candidate++;
    }
    return primes;
  }

  static int _fractionalBits(double root) {
    final frac = root - root.floorToDouble();
    return (frac * 4294967296.0).floor() & 0xffffffff;
  }

  static List<int> _computeInitialHash() => List<int>.unmodifiable(
    _firstPrimes(8).map((p) => _fractionalBits(math.sqrt(p))),
  );

  static List<int> _computeRoundConstants() => List<int>.unmodifiable(
    _firstPrimes(64).map((p) => _fractionalBits(math.pow(p, 1.0 / 3.0).toDouble())),
  );

  static int _rotr(int x, int n) =>
      ((x >>> n) | (x << (32 - n))) & 0xffffffff;

  final List<int> _state = List<int>.filled(8, 0);
  final Uint8List _block = Uint8List(64);
  final List<int> _words = List<int>.filled(64, 0);
  int _blockLength = 0;
  int _totalBytes = 0;
  bool _finalized = false;

  void reset() {
    for (var i = 0; i < 8; i++) {
      _state[i] = _initialHash[i];
    }
    _blockLength = 0;
    _totalBytes = 0;
    _finalized = false;
  }

  void add(List<int> bytes) {
    if (_finalized) {
      throw StateError('Cannot add bytes after finalize()');
    }
    var offset = 0;
    final length = bytes.length;
    _totalBytes += length;
    while (offset < length) {
      final take = math.min(64 - _blockLength, length - offset);
      for (var i = 0; i < take; i++) {
        _block[_blockLength + i] = bytes[offset + i] & 0xff;
      }
      _blockLength += take;
      offset += take;
      if (_blockLength == 64) {
        _compress(_block);
        _blockLength = 0;
      }
    }
  }

  void _compress(Uint8List block) {
    final w = _words;
    for (var i = 0; i < 16; i++) {
      final j = i * 4;
      w[i] =
          ((block[j] & 0xff) << 24) |
          ((block[j + 1] & 0xff) << 16) |
          ((block[j + 2] & 0xff) << 8) |
          (block[j + 3] & 0xff);
    }
    for (var i = 16; i < 64; i++) {
      final x = w[i - 15];
      final y = w[i - 2];
      final s0 = _rotr(x, 7) ^ _rotr(x, 18) ^ (x >>> 3);
      final s1 = _rotr(y, 17) ^ _rotr(y, 19) ^ (y >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }

    var a = _state[0];
    var b = _state[1];
    var c = _state[2];
    var d = _state[3];
    var e = _state[4];
    var f = _state[5];
    var g = _state[6];
    var h = _state[7];

    final k = _roundConstants;
    for (var i = 0; i < 64; i++) {
      final sum1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final choose = (e & f) ^ ((~e & 0xffffffff) & g);
      final t1 = (h + sum1 + choose + k[i] + w[i]) & 0xffffffff;
      final sum0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final majority = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (sum0 + majority) & 0xffffffff;

      h = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }

    _state[0] = (_state[0] + a) & 0xffffffff;
    _state[1] = (_state[1] + b) & 0xffffffff;
    _state[2] = (_state[2] + c) & 0xffffffff;
    _state[3] = (_state[3] + d) & 0xffffffff;
    _state[4] = (_state[4] + e) & 0xffffffff;
    _state[5] = (_state[5] + f) & 0xffffffff;
    _state[6] = (_state[6] + g) & 0xffffffff;
    _state[7] = (_state[7] + h) & 0xffffffff;
  }

  /// Finalizes the digest and returns a lowercase 64-character hex string.
  String finalize() {
    if (!_finalized) {
      final bitLength = _totalBytes * 8;
      _block[_blockLength++] = 0x80;
      if (_blockLength > 56) {
        while (_blockLength < 64) {
          _block[_blockLength++] = 0;
        }
        _compress(_block);
        _blockLength = 0;
      }
      while (_blockLength < 56) {
        _block[_blockLength++] = 0;
      }
      final high = (bitLength ~/ 4294967296) & 0xffffffff;
      final low = bitLength & 0xffffffff;
      _block[56] = (high >>> 24) & 0xff;
      _block[57] = (high >>> 16) & 0xff;
      _block[58] = (high >>> 8) & 0xff;
      _block[59] = high & 0xff;
      _block[60] = (low >>> 24) & 0xff;
      _block[61] = (low >>> 16) & 0xff;
      _block[62] = (low >>> 8) & 0xff;
      _block[63] = low & 0xff;
      _compress(_block);
      _finalized = true;
    }

    final buffer = StringBuffer();
    for (final word in _state) {
      buffer.write(word.toRadixString(16).padLeft(8, '0'));
    }
    return buffer.toString();
  }
}

/// Computes the lowercase hex SHA-256 digest of [bytes].
String sha256BytesHex(List<int> bytes) {
  final digest = Sha256Digest()..add(bytes);
  return digest.finalize();
}

/// Streams [file] without buffering the full contents in memory and returns
/// its lowercase hex SHA-256 digest.
Future<String> sha256FileHex(File file) async {
  final digest = Sha256Digest();
  await for (final chunk in file.openRead()) {
    digest.add(chunk);
  }
  return digest.finalize();
}
