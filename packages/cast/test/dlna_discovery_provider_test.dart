import 'dart:async';
import 'dart:io';

import 'package:cast/src/core/discovery_manager.dart';
import 'package:cast/src/protocols/dlna/dlna_discovery_provider.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSocket extends Stream<RawSocketEvent> implements RawDatagramSocket {
  _FakeSocket({
    this.sendThrowsOnCall,
    this.closeThrows = false,
    this.optionSetterThrows = false,
  });

  final int? sendThrowsOnCall;
  final bool closeThrows;
  final bool optionSetterThrows;
  final events = StreamController<RawSocketEvent>();
  bool closed = false;
  int sendCount = 0;

  @override
  set broadcastEnabled(bool value) {
    if (optionSetterThrows) throw const SocketException('broadcast unsupported');
  }

  @override
  set multicastLoopback(bool value) {
    if (optionSetterThrows) throw const OSError('loopback unsupported');
  }

  @override
  int send(List<int> buffer, InternetAddress address, int port) {
    sendCount++;
    if (sendThrowsOnCall != null && sendCount >= sendThrowsOnCall!) {
      throw const SocketException('network unreachable during send');
    }
    return buffer.length;
  }

  @override
  void close() {
    closed = true;
    if (!events.isClosed) unawaited(events.close());
    if (closeThrows) throw const SocketException('socket already closed');
  }

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => events.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('a socket error reaches discovery listeners and closes the socket',
      () async {
    final socket = _FakeSocket();
    final provider = DlnaDiscoveryProvider(socketFactory: (_, _) async => socket);
    addTearDown(provider.dispose);

    final error = const SocketException('network went away');
    final received = expectLater(provider.startDiscovery(), emitsInOrder([
      emitsError(same(error)),
      emitsDone,
    ]));

    socket.events.addError(error);
    await received;
    expect(socket.closed, isTrue);
  });

  test('bind SocketException fails cleanly without crashing or leaking', () async {
    final provider = DlnaDiscoveryProvider(
      socketFactory: (_, _) => Future<RawDatagramSocket>.error(
        const SocketException('offline: no route to host'),
      ),
    );
    addTearDown(provider.dispose);

    await expectLater(
      provider.startDiscovery(),
      emitsInOrder([
        emitsError(isA<SocketException>()),
        emitsDone,
      ]),
    );
  });

  test('send() throw mid-discovery closes socket and cancels search timer', () async {
    final socket = _FakeSocket(sendThrowsOnCall: 2, optionSetterThrows: true);
    final provider = DlnaDiscoveryProvider(socketFactory: (_, _) async => socket);
    addTearDown(provider.dispose);

    await expectLater(
      provider.startDiscovery(timeout: const Duration(seconds: 2)),
      emitsInOrder([
        emitsError(isA<SocketException>()),
        emitsDone,
      ]),
    );
    expect(socket.closed, isTrue);
    expect(socket.sendCount, 2);
  });

  test('concurrent stopDiscovery during socket error recovery is idempotent', () async {
    final socket = _FakeSocket(closeThrows: true);
    final provider = DlnaDiscoveryProvider(socketFactory: (_, _) async => socket);
    addTearDown(provider.dispose);

    final errors = <Object>[];
    final done = Completer<void>();
    final sub = provider.startDiscovery().listen(
      (_) {},
      onError: (Object e) {
        errors.add(e);
        provider.stopDiscovery();
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );
    addTearDown(sub.cancel);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    socket.events.addError(const SocketException('interface down'));
    provider.stopDiscovery();
    await done.future;
    expect(socket.closed, isTrue);
  });

  test('DiscoveryManager degrades cleanly when DLNA provider throws offline socket error', () async {
    final provider = DlnaDiscoveryProvider(
      socketFactory: (_, _) => Future<RawDatagramSocket>.error(
        const SocketException('offline'),
      ),
    );
    final manager = DiscoveryManager([provider]);
    addTearDown(manager.dispose);

    final stream = manager.startDiscovery(timeout: const Duration(milliseconds: 150));
    final emitted = await stream.toList();
    expect(emitted, isEmpty);
  });
}
