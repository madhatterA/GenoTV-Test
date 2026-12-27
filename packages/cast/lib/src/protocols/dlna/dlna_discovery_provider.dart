import 'dart:async';
import 'dart:io';

import '../../core/cast_device.dart';
import '../../core/discovery_provider.dart';
import '../../utils/logger.dart';
import '../../utils/network_utils.dart';
import 'dlna_device.dart';
import 'ssdp_discovery.dart';

/// Function type for creating a UDP socket for SSDP discovery.
typedef RawDatagramSocketFactory = Future<RawDatagramSocket> Function(
  dynamic host,
  int port,
);

/// Function type for fetching a URL and returning its body.
typedef HttpFetcher = Future<String> Function(String url);

/// Discovers DLNA (UPnP) media renderers via SSDP M-SEARCH.
///
/// Sends multicast M-SEARCH queries for AVTransport and MediaRenderer
/// services, parses responses, fetches device description XML, and
/// emits [CastDevice] lists as devices are found.
class DlnaDiscoveryProvider implements DeviceDiscoveryProvider {
  final RawDatagramSocketFactory? _socketFactory;
  final HttpFetcher _httpFetcher;

  RawDatagramSocket? _socket;
  StreamSubscription<RawSocketEvent>? _socketSub;
  StreamController<List<CastDevice>>? _controller;
  Timer? _searchTimer;
  Timer? _timeoutTimer;
  final Map<String, CastDevice> _devices = {};

  /// Creates a [DlnaDiscoveryProvider].
  ///
  /// Optional [socketFactory] and [httpFetcher] can be provided for testing.
  DlnaDiscoveryProvider({
    RawDatagramSocketFactory? socketFactory,
    HttpFetcher? httpFetcher,
  }) : _socketFactory = socketFactory,
       _httpFetcher = httpFetcher ?? _defaultHttpFetch;

  @override
  CastProtocol get protocol => CastProtocol.dlna;

  @override
  Stream<List<CastDevice>> startDiscovery({
    Duration timeout = const Duration(seconds: 10),
  }) {
    stopDiscovery();
    _devices.clear();
    final controller = StreamController<List<CastDevice>>();
    _controller = controller;

    unawaited(_doDiscovery(timeout, controller));
    return controller.stream;
  }

  void _sendSearch(
    RawDatagramSocket socket,
    List<int> data,
    InternetAddress address,
    StreamController<List<CastDevice>> controller,
    void Function(Object error, StackTrace stack) onFailure,
  ) {
    if (!identical(_controller, controller) || !identical(_socket, socket)) {
      return;
    }
    try {
      socket.send(data, address, SsdpConstants.multicastPort);
    } on SocketException catch (error, stack) {
      onFailure(error, stack);
    } on OSError catch (error, stack) {
      onFailure(error, stack);
    } on StateError catch (error, stack) {
      onFailure(error, stack);
    } catch (error, stack) {
      onFailure(error, stack);
    }
  }

  Future<void> _doDiscovery(
    Duration timeout,
    StreamController<List<CastDevice>> controller,
  ) async {
    void fail(Object error, StackTrace stack) {
      if (!identical(_controller, controller) || controller.isClosed) return;
      CastLogger.error('DLNA: discovery failed: $error');
      controller.addError(error, stack);
      stopDiscovery();
    }

    try {
      CastLogger.info('DLNA: binding UDP socket for SSDP discovery');
      final bind =
          _socketFactory ?? await NetworkUtils.lanMulticastSocketFactory();
      final socket = await bind(InternetAddress.anyIPv4, 0);
      if (!identical(_controller, controller)) {
        try {
          socket.close();
        } on Object {
          // Socket may already be closed.
        }
        return;
      }
      _socket = socket;
      try {
        socket.broadcastEnabled = true;
      } on SocketException catch (error) {
        CastLogger.warning('DLNA: broadcastEnabled failed: $error');
      } on OSError catch (error) {
        CastLogger.warning('DLNA: broadcastEnabled failed: $error');
      }
      try {
        socket.multicastLoopback = false;
      } on SocketException catch (error) {
        CastLogger.warning('DLNA: multicastLoopback failed: $error');
      } on OSError catch (error) {
        CastLogger.warning('DLNA: multicastLoopback failed: $error');
      }

      _socketSub = socket.listen(
        (event) {
          if (event != RawSocketEvent.read ||
              !identical(_controller, controller)) {
            return;
          }
          try {
            final datagram = socket.receive();
            if (datagram != null) {
              unawaited(_handleResponse(
                String.fromCharCodes(datagram.data),
                controller,
              ));
            }
          } catch (error, stack) {
            fail(error, stack);
          }
        },
        onError: (Object error, StackTrace stack) => fail(error, stack),
        onDone: () {
          if (!identical(_controller, controller)) return;
          stopDiscovery();
        },
      );

      final searchTarget = SsdpConstants.searchTargets[2]; // MediaRenderer
      final data = SsdpMessage.mSearch(searchTarget, 3).codeUnits;
      final address = InternetAddress(SsdpConstants.multicastAddress);

      CastLogger.info(
        'DLNA: sending M-SEARCH to ${SsdpConstants.multicastAddress}:${SsdpConstants.multicastPort}',
      );
      _sendSearch(socket, data, address, controller, fail);
      if (!identical(_controller, controller)) return;

      _searchTimer = Timer(const Duration(milliseconds: 500), () {
        _sendSearch(socket, data, address, controller, fail);
      });

      _timeoutTimer = Timer(timeout, () {
        CastLogger.info('DLNA: discovery timeout reached, closing');
        stopDiscovery();
      });
    } catch (error, stack) {
      fail(error, stack);
    }
  }

  Future<void> _handleResponse(
    String data,
    StreamController<List<CastDevice>> controller,
  ) async {
    final response = SsdpMessage.parseResponse(data);
    final location = response.location;
    if (location == null) return;

    final uuid = SsdpMessage.extractUuid(response.usn);
    if (uuid == null) return;

    // Skip if we already have this device
    if (_devices.containsKey(uuid)) return;

    CastLogger.debug(
      'DLNA: SSDP response from $uuid, fetching description at $location',
    );

    try {
      final xml = await _httpFetcher(location);
      if (!identical(_controller, controller)) return;
      final description = DlnaDeviceDescription.parse(xml, location);
      final device = description.toCastDevice();
      CastLogger.info(
        'DLNA: found device "${device.name}" at ${device.address.address}:${device.port}',
      );
      _devices[uuid] = device;

      controller.add(_devices.values.toList());
    } catch (e) {
      CastLogger.warning(
        'DLNA: failed to fetch description for $uuid at $location: $e',
      );
    }
  }

  @override
  void stopDiscovery() {
    _searchTimer?.cancel();
    _searchTimer = null;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    if (_socketSub != null) {
      unawaited(_socketSub!.cancel().catchError((Object _) {}));
      _socketSub = null;
    }
    final socket = _socket;
    _socket = null;
    if (socket != null) {
      try {
        socket.close();
      } on Object {
        // Ignore errors when closing an already-dropped UDP socket.
      }
    }
    final controller = _controller;
    _controller = null;
    if (controller != null && !controller.isClosed) {
      unawaited(controller.close());
    }
  }

  @override
  void dispose() {
    stopDiscovery();
  }

  static Future<String> _defaultHttpFetch(String url) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      final body = await response
          .transform(const SystemEncoding().decoder)
          .join();
      return body;
    } finally {
      client.close();
    }
  }
}
