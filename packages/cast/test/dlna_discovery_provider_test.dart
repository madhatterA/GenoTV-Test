import 'dart:async';
import 'dart:io';

import 'package:cast/src/protocols/dlna/dlna_discovery_provider.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSocket extends Stream<RawSocketEvent> implements RawDatagramSocket {
  final events = StreamController<RawSocketEvent>();
  bool closed = false;

  @override
  set broadcastEnabled(bool value) {}

  @override
  set multicastLoopback(bool value) {}

  @override
  int send(List<int> buffer, InternetAddress address, int port) => buffer.length;

  @override
  void close() {
    closed = true;
    unawaited(events.close());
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
}
