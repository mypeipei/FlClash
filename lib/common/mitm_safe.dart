import 'dart:convert';
import 'dart:typed_data';

import 'package:fl_clash/common/system.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

typedef MitmYamlSanitizeResult = ({String yaml, bool stripped});
typedef MitmBytesSanitizeResult = ({Uint8List bytes, bool stripped});

@visibleForTesting
bool? androidMitmDisabledForTest;

bool get isAndroidMitmDisabled =>
    androidMitmDisabledForTest ?? system.isAndroid;

final _topLevelMitmHeader = RegExp(r'^mitm\s*:(.*)$');
final _topLevelKeyLine = RegExp(r'^[A-Za-z0-9_-]+\s*:');

/// Removes top-level `mitm:` sections from a YAML profile while leaving all
/// proxies, rules, DNS, Fake-IP, and TUN sections intact.
MitmYamlSanitizeResult stripMitmFromYaml(String yaml) {
  final hasBom = yaml.startsWith('\uFEFF');
  final normalized = hasBom ? yaml.substring(1) : yaml;
  if (!normalized.contains('mitm')) {
    return (yaml: yaml, stripped: false);
  }
  final lines = const LineSplitter().convert(normalized);
  final out = <String>[];
  var skipping = false;
  var stripped = false;
  for (final line in lines) {
    if (skipping) {
      final isBlankOrComment =
          line.trim().isEmpty || line.trimLeft().startsWith('#');
      final isIndented = line.startsWith(' ') || line.startsWith('\t');
      if (isBlankOrComment || isIndented) {
        continue;
      }
      skipping = false;
    }
    if (_topLevelMitmHeader.hasMatch(line)) {
      stripped = true;
      skipping = true;
      continue;
    }
    if (!skipping || _topLevelKeyLine.hasMatch(line)) {
      out.add(line);
    }
  }
  if (!stripped) {
    return (yaml: yaml, stripped: false);
  }
  final trailingNewline = normalized.endsWith('\n') ? '\n' : '';
  return (yaml: '${out.join('\n')}$trailingNewline', stripped: true);
}

MitmBytesSanitizeResult sanitizeMitmYamlBytes(Uint8List bytes) {
  try {
    final text = utf8.decode(bytes);
    final res = stripMitmFromYaml(text);
    if (!res.stripped) {
      return (bytes: bytes, stripped: false);
    }
    return (bytes: Uint8List.fromList(utf8.encode(res.yaml)), stripped: true);
  } catch (_) {
    return (bytes: bytes, stripped: false);
  }
}

Map<String, dynamic> stripMitmFromConfigMap(Map<String, dynamic> rawConfig) {
  if (!rawConfig.containsKey('mitm')) {
    return rawConfig;
  }
  final copy = Map<String, dynamic>.from(rawConfig);
  copy.remove('mitm');
  return copy;
}

PatchClashConfig sanitizePatchConfigForAndroid(PatchClashConfig patchConfig) {
  return patchConfig.copyWith(mitm: defaultMitm);
}
