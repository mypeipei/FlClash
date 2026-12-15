import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_clash/common/mitm_safe.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/core/interface.dart';
import 'package:fl_clash/core/method.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordingCoreHandler extends CoreHandlerInterface {
  final List<CoreMethod> invoked = [];

  @override
  Future<CoreLifecycleResult> start() async => CoreLifecycleResult.started;

  @override
  Future<CoreLifecycleResult> restart() async => CoreLifecycleResult.started;

  @override
  Future<CoreLifecycleResult> stop() async => CoreLifecycleResult.stopped;

  @override
  Future<CoreLifecycleResult> close() async => CoreLifecycleResult.stopped;

  @override
  Future<Object?> invokeMethod({
    required CoreMethod method,
    Object? arguments,
    Duration? timeout,
    CoreResultModel? model,
  }) async {
    invoked.add(method);
    return null;
  }
}

void main() {
  tearDown(() {
    androidMitmDisabledForTest = null;
  });

  group('Android Daily Safe Edition MITM sanitizer', () {
    test('strips top-level mitm block while preserving proxy and DNS', () {
      const yaml = '''
mixed-port: 7890
dns:
  enable: true
  enhanced-mode: fake-ip
mitm:
  enable: true
  hostname:
    - "*.example.com"
  capture: true
proxies:
  - name: node-a
    type: direct
rules:
  - MATCH,DIRECT
''';
      final result = stripMitmFromYaml(yaml);
      expect(result.stripped, isTrue);
      expect(result.yaml, isNot(contains('mitm:')));
      expect(result.yaml, isNot(contains('*.example.com')));
      expect(result.yaml, contains('enhanced-mode: fake-ip'));
      expect(result.yaml, contains('name: node-a'));
      expect(result.yaml, contains('MATCH,DIRECT'));
    });

    test('strips leading UTF-8 BOM and top-level mitm block', () {
      const yaml = '\uFEFFmitm:\n  enable: true\ndns:\n  enable: true\n';
      final result = stripMitmFromYaml(yaml);
      expect(result.stripped, isTrue);
      expect(result.yaml, 'dns:\n  enable: true\n');
    });

    test('does not touch YAML without top-level mitm key', () {
      const yaml = '''
mixed-port: 7890
proxies:
  - name: my-mitm-proxy
    type: direct
''';
      final result = stripMitmFromYaml(yaml);
      expect(result.stripped, isFalse);
      expect(result.yaml, yaml);
    });

    test('sanitizes UTF-8 bytes when mitm block is present', () {
      final raw = Uint8List.fromList(
        utf8.encode('dns:\n  enable: true\nmitm:\n  enable: true\n'),
      );
      final sanitized = sanitizeMitmYamlBytes(raw);
      expect(sanitized.stripped, isTrue);
      expect(utf8.decode(sanitized.bytes), 'dns:\n  enable: true\n');
    });

    test('stripMitmFromConfigMap strips mitm injected by JS scripts', () {
      final raw = <String, dynamic>{
        'dns': {'enable': true},
        'mitm': {
          'enable': true,
          'hostname': ['example.com'],
        },
        'proxies': [
          {'name': 'node-a', 'type': 'direct'},
        ],
      };
      final cleaned = stripMitmFromConfigMap(raw);
      expect(cleaned.containsKey('mitm'), isFalse);
      expect(cleaned['dns'], {'enable': true});
      expect(cleaned['proxies'], isNotEmpty);
    });

    test('sanitizePatchConfigForAndroid disables MITM and preserves TUN', () {
      const original = PatchClashConfig(
        mixedPort: 7891,
        tun: Tun(enable: true),
        mitm: Mitm(
          enable: true,
          capture: true,
          trustedFingerprint: 'AA:BB',
          hostname: ['example.com'],
        ),
      );
      final safe = sanitizePatchConfigForAndroid(original);
      expect(safe.mitm.enable, isFalse);
      expect(safe.mitm.capture, isFalse);
      expect(safe.mitm.trustedFingerprint, isNull);
      expect(safe.mitm.hostname, isEmpty);
      expect(safe.tun.enable, isTrue);
      expect(safe.mixedPort, 7891);
    });

    test(
      'hard-blocks all MITM RPCs on Android without invoking Core',
      () async {
      androidMitmDisabledForTest = true;
      final handler = _RecordingCoreHandler();

      expect(await handler.getMitmCertificate(), isNull);
      expect(await handler.validateMitm(const MitmRules()), isEmpty);
      expect((await handler.getMitmExchanges('c1')).closed, isTrue);
      expect((await handler.queryMitmExchanges(limit: 10)).exchanges, isEmpty);
      expect(await handler.getMitmExchange(1), isNull);
      expect(await handler.getMitmBody(1, response: true), isNull);

      await expectLater(
        handler.generateMitmCertificate(),
        throwsUnsupportedError,
      );
      await expectLater(
        handler.issueMitmCertificate('example.com'),
        throwsUnsupportedError,
      );
      await expectLater(handler.runMitmScript('test'), throwsUnsupportedError);
      expect(handler.invoked, isEmpty);
    });

    test('Android project contains no mitm_ca assets or SystemCaStore', () {
      expect(
        Directory('android/app/src/main/assets/mitm_ca').existsSync(),
        isFalse,
      );
      expect(
        File(
          'android/app/src/main/kotlin/com/follow/clash/SystemCaStore.kt',
        ).existsSync(),
        isFalse,
      );
      final appPlugin = File(
        'android/app/src/main/kotlin/com/follow/clash/plugins/AppPlugin.kt',
      ).readAsStringSync();
      expect(appPlugin, isNot(contains('SystemCaStore')));
      expect(appPlugin, isNot(contains('installCaCertificate')));
      expect(appPlugin, isNot(contains('hasRootAccess')));
      expect(appPlugin, isNot(contains('KeyChain')));
    });
  });
}
