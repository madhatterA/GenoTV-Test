import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/http_options.dart';

void main() {
  test('no user connect timeout: 8 s default, not the OS TCP timeout', () {
    const none = TransportOptions();
    expect(configureOriginClient(HttpClient(), none).connectionTimeout, const Duration(seconds: 8));
  });

  test('a user connect timeout wins', () {
    const user = TransportOptions(connectTimeoutSeconds: 20);
    expect(configureOriginClient(HttpClient(), user).connectionTimeout, const Duration(seconds: 20));
  });
}
