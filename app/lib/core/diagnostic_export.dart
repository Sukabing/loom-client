import 'dart:convert';

import 'package:flutter/services.dart';

import 'diagnostics.dart';
import 'version.dart';

Uint8List diagnosticFileBytes() =>
    utf8.encode('Loom $appVersion\n${Diagnostics.export()}\n');

Future<bool> saveAndroidDiagnostics(Uint8List bytes) async =>
    await const MethodChannel(
      'loom/notifications',
    ).invokeMethod<bool>('exportDiagnostics', {'bytes': bytes}) ==
    true;
