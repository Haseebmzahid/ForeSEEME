import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

http.Client createAdminTransport() {
  const url = String.fromEnvironment('ADMIN_API_URL');
  const certificate = String.fromEnvironment('ADMIN_USB_TLS_CERT');
  if (!kDebugMode || url != 'https://127.0.0.1:8766' || certificate.isEmpty) {
    return http.Client();
  }

  final context = SecurityContext(withTrustedRoots: false)
    ..setTrustedCertificatesBytes(base64Decode(certificate));
  final client = HttpClient(context: context)..findProxy = (_) => 'DIRECT';
  return IOClient(client);
}
