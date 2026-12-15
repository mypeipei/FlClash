import 'dart:convert';
import 'dart:typed_data';

import 'package:fl_clash/models/models.dart';

typedef MitmYamlSanitizeResult = ({String yaml, bool stripped});
typedef MitmBytesSanitizeResult = ({Uint8List bytes, bool stripped});

final _topLevelMitmHeader = RegExp(r'^mitm\s*:(.*)$');
final _topLevelKeyLine = RegExp(r'^[A-Za-z0-9_-]+\s*:');

/// Removes top-level `mitm:` sections from a YAML profile while leaving all
/// proxies, rules, DNS, Fake-IP, and TUN sections intact.
MitmYamlSanitizeResult stripMitmFromYaml(String yaml) {
  if (!yaml.contains('mitm')) {
    return (yaml: yaml, stripped: false);
  }
  final lines = const LineSplitter().convert(yaml);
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
  final trailingNewline = yaml.endsWith('\n') ? '\n' : '';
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

PatchClashConfig sanitizePatchConfigForAndroid(PatchClashConfig patchConfig) {
  return patchConfig.copyWith(mitm: const MitmConfig());
}
