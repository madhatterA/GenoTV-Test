import 'dart:async';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/states/failure_messages.dart';

void main() {
  test('names the exact network failure', () {
    expect(
      networkCauseDetail(
        const SocketException(
          'Failed host lookup: cdn.example',
          osError: OSError('No address associated with hostname', 7),
        ),
      ),
      startsWith('DNS lookup failed'),
    );
    expect(
      networkCauseDetail(
        const SocketException('x', osError: OSError('Connection refused', 111)),
      ),
      startsWith('Connection refused'),
    );
    expect(
      networkCauseDetail(const HandshakeException('CERTIFICATE_VERIFY_FAILED')),
      startsWith('TLS error'),
    );
    expect(networkCauseDetail(TimeoutException('t')), startsWith('Timed out'));
    expect(
      networkCauseDetail('origin HEAD returned 403'),
      startsWith('HTTP status 403'),
    );
    expect(
      networkCauseDetail('origin did not answer within 30 s'),
      startsWith('Timed out'),
    );
    expect(networkCauseDetail(null), isNull);
  });

  test('unwraps a nested failure into technicalDetailForFailure without polluting messageForFailure', () {
    final failure = TransportFailure.httpUnreachable(
      cause: TransportFailure.httpUnreachable(
        cause: const SocketException(
          'x',
          osError: OSError('Connection refused', 111),
        ),
      ),
    );
    final plain = messageForFailure(failure);
    expect(plain, isNot(contains('Connection refused')));
    expect(plain, isNot(contains('\n')));
    final tech = technicalDetailForFailure(failure);
    expect(tech, startsWith('Connection refused'));
  });
}
