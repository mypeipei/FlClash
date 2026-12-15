import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_clash/common/mitm_safe.dart';
import 'package:fl_clash/core/api/core_client.dart';
import 'package:fl_clash/core/api/frame_channel.dart';
import 'package:fl_clash/core/api/rpc_core_api.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

class _ForbiddenFrameChannel implements FrameChannel {
  int sendCount = 0;

  @override
  Stream<Uint8List> get frames => const Stream.empty();

  @override
  Stream<ChannelEvent> get events => const Stream.empty();

  @override
  int? get generation => 1;

  @override
  Future<int> waitUntilConnected(Duration timeout) {
    throw StateError('Transport must not be called when Android MITM is off');
  }

  @override
  void send(List<int> frame) {
    sendCount += 1;
    throw StateError('Transport must not send frames when Android MITM is off');
  }

  @override
  Future<void> close() async {}
}

void main() {
  tearDown(() {
    androidMitmDisabledForTest = null;
  });

  group('stripMitmFromYaml', () {
    test('strips top-level mitm block while preserving other sections', () {
      const input = '''
mixed-port: 7890
dns:
  enable: true
  enhanced-mode: fake-ip
mitm:
  enable: true
  hostname:
    - '*.example.com'
proxies:
  - name: demo
    type: ss
''';
      final result = stripMitmFromYaml(input);
      expect(result.stripped, isTrue);
      expect(result.yaml, isNot(contains('mitm:')));
      expect(result.yaml, isNot(contains('*.example.com')));
      expect(result.yaml, contains('mixed-port: 7890'));
      expect(result.yaml, contains('enhanced-mode: fake-ip'));
      expect(result.yaml, contains('name: demo'));
    });

    test('handles UTF-8 BOM prefix before top-level mitm key', () {
      const input = '\uFEFFmitm:\n  enable: true\nport: 7890\n';
      final result = stripMitmFromYaml(input);
      expect(result.stripped, isTrue);
      expect(result.yaml, isNot(contains('mitm:')));
      expect(result.yaml, contains('port: 7890'));
    });

    test('leaves YAML untouched when no top-level mitm key exists', () {
      const input = 'port: 7890\nrules:\n  - DOMAIN,mitm.example,DIRECT\n';
      final result = stripMitmFromYaml(input);
      expect(result.stripped, isFalse);
      expect(result.yaml, input);
    });
  });

  group('sanitizeMitmYamlBytes', () {
    test('strips UTF-8 BOM + mitm block from raw bytes', () {
      final bytes = Uint8List.fromList([
        0xEF,
        0xBB,
        0xBF,
        ...utf8.encode('mitm:\n  enable: true\ndns:\n  enable: true\n'),
      ]);
      final result = sanitizeMitmYamlBytes(bytes);
      expect(result.stripped, isTrue);
      final text = utf8.decode(result.bytes);
      expect(text, isNot(contains('mitm:')));
      expect(text, contains('dns:'));
    });
  });

  group('stripMitmFromConfigMap & sanitizePatchConfigForAndroid', () {
    test('removes mitm key from raw config map without mutating original', () {
      final raw = <String, dynamic>{
        'mitm': {'enable': true},
        'dns': {'enable': true},
      };
      final cleaned = stripMitmFromConfigMap(raw);
      expect(cleaned.containsKey('mitm'), isFalse);
      expect(cleaned['dns'], {'enable': true});
      expect(raw.containsKey('mitm'), isTrue);
    });

    test('resets PatchClashConfig.mitm to defaultMitm', () {
      final config = PatchClashConfig(
        mitm: const Mitm(
          enable: true,
          hostname: ['example.com'],
          trustedFingerprint: 'AA:BB',
        ),
      );
      final sanitized = sanitizePatchConfigForAndroid(config);
      expect(sanitized.mitm, defaultMitm);
      expect(sanitized.mitm.enable, isFalse);
      expect(sanitized.mitm.hostname, isEmpty);
    });
  });

  group('RpcCoreApi Android MITM hard-block', () {
    late _ForbiddenFrameChannel channel;
    late CoreClient client;
    late RpcCoreApi api;

    setUp(() {
      androidMitmDisabledForTest = true;
      channel = _ForbiddenFrameChannel();
      client = CoreClient(channel, clientVersion: 'test');
      api = RpcCoreApi(client);
    });

    tearDown(() async {
      await client.close();
    });

    test(
      'query RPCs return safe empty values without transport calls',
      () async {
        expect(await api.mitmCertificate(), isNull);
        expect(await api.validateMitm({'enable': true}), isEmpty);
        expect(await api.mitmExchanges(1), {
          'exchanges': <Object?>[],
          'closed': true,
        });
        final query = await api.mitmQuery(limit: 10);
        expect(query.capturing, isFalse);
        expect(query.exchanges, isEmpty);
        expect(await api.mitmExchange(1), isNull);
        expect(await api.mitmBody(1, response: true), isNull);
        expect(await api.mitmModuleStatus(), {'modules': <Object?>[]});
        expect(channel.sendCount, 0);
      },
    );

    test('mutating and script RPCs throw UnsupportedError', () async {
      await expectLater(
        api.generateMitmCertificate(),
        throwsA(isA<UnsupportedError>()),
      );
      await expectLater(
        api.issueMitmCertificate('example.com'),
        throwsA(isA<UnsupportedError>()),
      );
      await expectLater(
        api.runMitmScript('demo'),
        throwsA(isA<UnsupportedError>()),
      );
      await expectLater(
        api.readMitmModule<String>('module', read: (_) => ''),
        throwsA(isA<UnsupportedError>()),
      );
      await expectLater(
        api.fetchMitmModule(name: 'demo'),
        throwsA(isA<UnsupportedError>()),
      );
      expect(channel.sendCount, 0);
    });
  });

  group('Android Safe Edition static guards', () {
    test('Android native MITM CA assets and SystemCaStore are removed', () {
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
      final appActions = File(
        'android/app/src/main/kotlin/com/follow/clash/plugins/'
        'AppSystemActions.kt',
      ).readAsStringSync();
      expect(appActions, isNot(contains('installCaCertificate')));
      expect(appActions, isNot(contains('openCertificateSettings')));
      final manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      expect(manifest, isNot(contains('REQUEST_INSTALL_PACKAGES')));
    });
  });
}
