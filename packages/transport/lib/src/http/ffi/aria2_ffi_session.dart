import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:core/core.dart' show markNative;
import 'package:contracts/contracts.dart';
import 'package:ffi/ffi.dart';

import '../aria2_availability.dart';
import 'aria2_ffi_bindings.dart';

final class Aria2FfiException implements Exception {
  const Aria2FfiException(this.operation, this.message, [this.code]);
  final String operation;
  final String message;
  final int? code;

  @override
  String toString() => 'aria2 $operation failed: $message';
}

final class Aria2FfiStatus {
  Aria2FfiStatus({
    required this.state,
    required this.errorCode,
    required this.connections,
    required this.pieceLength,
    required this.pieceCount,
    required this.totalLength,
    required this.completedLength,
    required this.downloadRate,
    required List<int> bitfield,
  }) : bitfield = List<int>.unmodifiable(bitfield);

  final int state;
  final int errorCode;
  final int connections;
  final int pieceLength;
  final int pieceCount;
  final int totalLength;
  final int completedLength;
  final int downloadRate;
  final List<int> bitfield;

  // aria2 reports errorCode -1 while a download is still running; only the
  // DOWNLOAD_ERROR state (4) is a failure.
  Aria2FfiException? get failure => state != 4 || errorCode == 0
      ? null
      : Aria2FfiException(
          'download',
          'native error code $errorCode',
          errorCode,
        );

  RangeSet get available {
    if (totalLength <= 0 || pieceLength <= 0) return RangeSet.empty();
    return rangesFromBitfield(
      _hexBitfield(bitfield),
      pieceLength: pieceLength,
      totalBytes: totalLength,
    );
  }
}

String _hexBitfield(List<int> bytes) {
  const digits = '0123456789abcdef';
  final result = StringBuffer();
  for (final byte in bytes) {
    result
      ..write(digits[(byte >> 4) & 0xf])
      ..write(digits[byte & 0xf]);
  }
  return result.toString();
}

final class Aria2FfiSession implements Finalizable {
  /// [verifyCertificate] false makes the whole native session skip TLS
  /// certificate checks (aria2 reads that option once, at session creation).
  Aria2FfiSession(DynamicLibrary library, {bool verifyCertificate = true})
    : this._(Aria2FfiBindings(library), verifyCertificate);

  Aria2FfiSession._(this._bindings, bool verifyCertificate)
    : _allocator = calloc,
      _handle = _bindings.create(verifyCertificate ? 1 : 0) {
    if (_handle == nullptr) {
      throw const Aria2FfiException(
        'create session',
        'native session returned null',
      );
    }
    _finalizer = NativeFinalizer(_bindings.destroyAddress.cast());
    _finalizer.attach(this, _handle.cast(), detach: this);
  }

  final Aria2FfiBindings _bindings;
  final Allocator _allocator;
  final Pointer<Void> _handle;
  late final NativeFinalizer _finalizer;
  bool _disposed = false;

  Pointer<Void> get nativeHandle => _handle;
  bool get isDisposed => _disposed;

  String get error {
    if (_disposed) return 'session closed';
    final buffer = _allocator.allocate<Utf8>(1024);
    try {
      markNative('aria2 lastError');
      final length = _bindings.lastError(_handle, buffer, 1024);
      return buffer.toDartString(length: length.clamp(0, 1023));
    } finally {
      _allocator.free(buffer);
    }
  }

  int addUri(
    Uri uri, {
    required String directory,
    String? output,
    Map<String, String> headers = const <String, String>{},
    Map<String, String> options = const <String, String>{},
  }) {
    _checkOpen();
    final uriPointer = uri.toString().toNativeUtf8(allocator: _allocator);
    final directoryPointer = directory.toNativeUtf8(allocator: _allocator);
    final outputPointer = (output ?? '').toNativeUtf8(allocator: _allocator);
    final headerBlock = headers.entries
        .map((entry) => '${entry.key}: ${entry.value}')
        .join('\n');
    final headersPointer = headerBlock.toNativeUtf8(allocator: _allocator);
    final effectiveOptions = <String, String>{
      'file-allocation': 'none',
      ...options,
    };
    final optionBlock = effectiveOptions.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .join('\n');
    final optionsPointer = optionBlock.toNativeUtf8(allocator: _allocator);
    final gidPointer = _allocator.allocate<Uint64>(sizeOf<Uint64>());
    try {
      markNative('aria2 addUri');
      final result = _bindings.addUri(
        _handle,
        uriPointer,
        utf8.encode(uri.toString()).length,
        directoryPointer,
        utf8.encode(directory).length,
        outputPointer,
        utf8.encode(output ?? '').length,
        headersPointer,
        utf8.encode(headerBlock).length,
        optionsPointer,
        utf8.encode(optionBlock).length,
        gidPointer,
      );
      if (result != 0) _throwNative('add URI', result);
      return gidPointer.value;
    } finally {
      _allocator.free(uriPointer);
      _allocator.free(directoryPointer);
      _allocator.free(outputPointer);
      _allocator.free(headersPointer);
      _allocator.free(optionsPointer);
      _allocator.free(gidPointer);
    }
  }

  Aria2FfiStatus status(int gid) {
    _checkOpen();
    final statusPointer = _allocator.allocate<Aria2DownloadStatus>(
      sizeOf<Aria2DownloadStatus>(),
    );
    Pointer<Uint8> bitfieldPointer = nullptr;
    var capacity = 0;
    try {
      for (var attempt = 0; attempt < 4; attempt++) {
        if (bitfieldPointer != nullptr) _allocator.free(bitfieldPointer);
        bitfieldPointer = capacity == 0
            ? nullptr
            : _allocator.allocate<Uint8>(capacity);
        markNative('aria2 status');
        final result = _bindings.status(
          _handle,
          gid,
          statusPointer,
          bitfieldPointer,
          capacity,
        );
        if (result != 0 && result != -2) _throwNative('status', result);
        final required = statusPointer.ref.bitfieldLength;
        if (result == -2) {
          if (required <= capacity || required < 0) {
            throw const Aria2FfiException(
              'status',
              'native bitfield capacity did not increase',
              -2,
            );
          }
          capacity = required;
          continue;
        }
        if (required < 0 || required > capacity) {
          throw Aria2FfiException(
            'status',
            'native bitfield length $required exceeds capacity $capacity',
          );
        }
        return Aria2FfiStatus(
          state: statusPointer.ref.state,
          errorCode: statusPointer.ref.errorCode,
          connections: statusPointer.ref.connections,
          pieceLength: statusPointer.ref.pieceLength,
          pieceCount: statusPointer.ref.pieceCount,
          totalLength: statusPointer.ref.totalLength,
          completedLength: statusPointer.ref.completedLength,
          downloadRate: statusPointer.ref.downloadRate,
          bitfield: required == 0
              ? const <int>[]
              : List<int>.from(bitfieldPointer.asTypedList(required)),
        );
      }
      throw const Aria2FfiException(
        'status',
        'native bitfield capacity changed repeatedly',
      );
    } finally {
      if (bitfieldPointer != nullptr) _allocator.free(bitfieldPointer);
      _allocator.free(statusPointer);
    }
  }

  int poll() {
    _checkOpen();
    markNative('aria2 poll');
    final result = _bindings.poll(_handle);
    if (result < 0) _throwNative('poll', result);
    return result;
  }

  void changeOption(int gid, String name, String value) {
    _checkOpen();
    final namePointer = name.toNativeUtf8(allocator: _allocator);
    final valuePointer = value.toNativeUtf8(allocator: _allocator);
    try {
      markNative('aria2 changeOption');
      final result = _bindings.changeOption(
        _handle,
        gid,
        namePointer,
        utf8.encode(name).length,
        valuePointer,
        utf8.encode(value).length,
      );
      if (result != 0) _throwNative('change option', result);
    } finally {
      _allocator.free(namePointer);
      _allocator.free(valuePointer);
    }
  }

  /// The download's current value of one aria2 option.
  String option(int gid, String name) {
    _checkOpen();
    final namePointer = name.toNativeUtf8(allocator: _allocator);
    const capacity = 4096;
    final out = _allocator.allocate<Utf8>(capacity);
    try {
      markNative('aria2 getOption');
      final length = _bindings.getOption(
        _handle,
        gid,
        namePointer,
        utf8.encode(name).length,
        out,
        capacity,
      );
      if (length < 0) _throwNative('get option', length);
      return out.toDartString(length: length.clamp(0, capacity - 1));
    } finally {
      _allocator.free(namePointer);
      _allocator.free(out);
    }
  }

  void remove(int gid) {
    _checkOpen();
    markNative('aria2 remove');
    final result = _bindings.remove(_handle, gid);
    if (result != 0) _throwNative('remove', result);
  }

  void setPaused(int gid, {required bool paused}) {
    _checkOpen();
    markNative('aria2 setPaused');
    final result = _bindings.setPaused(_handle, gid, paused ? 1 : 0);
    if (result != 0) _throwNative('set paused', result);
  }

  /// Downloads whose output path is [registerRam]ed go to the in-memory store
  /// [storeId] instead of a file.
  Aria2RamStore ramStore(int storeId) {
    _checkOpen();
    return Aria2RamStore._(this, storeId);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _finalizer.detach(this);
    markNative('aria2 destroy');
    _bindings.destroy(_handle);
  }

  void _checkOpen() {
    if (_disposed) throw StateError('aria2 session is closed');
  }

  Never _throwNative(String operation, int code) {
    throw Aria2FfiException(operation, error, code);
  }
}

/// One in-memory store of the aria2 shim: register output paths into it, read
/// bytes back, drop whole 1 MiB chunks, release it. Offsets are file offsets.
final class Aria2RamStore {
  Aria2RamStore._(this._session, this.id);

  final Aria2FfiSession _session;
  final int id;
  bool _released = false;

  Aria2FfiBindings get _b => _session._bindings;

  /// Makes aria2 write the file [path] (directory + '/' + output, as given to
  /// addUri) into this store from file offset [base]. The first registration
  /// of a store fixes its cap at 2 x [ringBytes].
  void register(String path, {int base = 0, required int ringBytes}) {
    _session._checkOpen();
    final pointer = path.toNativeUtf8(allocator: _session._allocator);
    try {
      markNative('aria2 ramRegister');
      final result = _b.ramRegister(
        _session._handle,
        pointer,
        id,
        base,
        ringBytes,
      );
      if (result != 0) _session._throwNative('ram register', result);
    } finally {
      _session._allocator.free(pointer);
    }
  }

  void unregisterPath(String path) {
    _session._checkOpen();
    final pointer = path.toNativeUtf8(allocator: _session._allocator);
    try {
      markNative('aria2 ramUnregisterPath');
      final result = _b.ramUnregisterPath(_session._handle, pointer);
      if (result != 0) _session._throwNative('ram unregister', result);
    } finally {
      _session._allocator.free(pointer);
    }
  }

  /// Up to [length] bytes from [offset]; shorter when the next byte is not
  /// stored.
  Uint8List read(int offset, int length) {
    _session._checkOpen();
    final buffer = _session._allocator.allocate<Uint8>(length < 1 ? 1 : length);
    try {
      markNative('aria2 ram read');
      final copied = _b.ramRead(_session._handle, id, offset, buffer, length);
      if (copied < 0) _session._throwNative('ram read', copied);
      return Uint8List.fromList(buffer.asTypedList(copied));
    } finally {
      _session._allocator.free(buffer);
    }
  }

  /// Writes [bytes] at file offset [offset] (the read-through and tail prefetch
  /// writers; aria2 itself writes through the registered paths). Fails when the
  /// store's cap would be passed.
  void write(int offset, List<int> bytes) {
    _session._checkOpen();
    final buffer = _session._allocator.allocate<Uint8>(
      bytes.isEmpty ? 1 : bytes.length,
    );
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      markNative('aria2 ramWrite');
      final written = _b.ramWrite(
        _session._handle,
        id,
        offset,
        buffer,
        bytes.length,
      );
      if (written < 0) _session._throwNative('ram write', written);
    } finally {
      _session._allocator.free(buffer);
    }
  }

  /// Frees the chunks fully inside the range; returns the bytes freed.
  int drop(int offset, int length) {
    _session._checkOpen();
    markNative('aria2 ramDrop');
    final freed = _b.ramDrop(_session._handle, id, offset, length);
    if (freed < 0) _session._throwNative('ram drop', freed);
    return freed;
  }

  /// Bytes held; 0 once the store is released.
  int get bytes {
    if (_released) return 0;
    _session._checkOpen();
    markNative('aria2 ramBytes');
    final value = _b.ramBytes(_session._handle, id);
    if (value < 0) _session._throwNative('ram bytes', value);
    return value;
  }

  void release() {
    _session._checkOpen();
    markNative('aria2 ramRelease');
    final result = _b.ramRelease(_session._handle, id);
    // -1: the shim does not know the store id, i.e. it is already released (a second release must not throw;
    // the session's last-error text is unreliable here, another thread's busy miss overwrites it).
    if (result != 0 && result != -1) _session._throwNative('ram release', result);
    _released = true;
  }
}
