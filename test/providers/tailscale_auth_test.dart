import 'dart:async';
import 'dart:collection';

import 'package:fl_clash/core/desktop/helper_client.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/tailscale.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/vpn_recovery.dart';
import 'package:fl_clash/providers/vpn_recovery_adapter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _authPeerIp = '100.100.168.99';
const _authSelfIp = '100.100.168.78';
const _authUrl = 'https://login.tailscale.com/a/example123';

const _needsLoginStatus = TailscaleStatusResult(
  available: true,
  proxyName: 'ts-main',
  started: true,
  backendState: 'NeedsLogin',
  authState: TailscaleAuthState.needsLogin,
  needsLogin: true,
  authUrl: _authUrl,
);

const _authorizedStatus = TailscaleStatusResult(
  available: true,
  proxyName: 'ts-main',
  started: true,
  backendState: 'Running',
  authState: TailscaleAuthState.authorized,
  needsLogin: false,
  selfIps: [_authSelfIp],
  peers: [
    TailscalePeerSnapshot(
      hostName: 'home-nas',
      tailscaleIps: [_authPeerIp],
      online: true,
    ),
  ],
);

const _directPing = TailscalePingResult(
  proxyName: 'ts-main',
  ip: _authPeerIp,
  endpoint: '[2408:8453:3468:fa29:2d8c:5bc4:23c1:d3df]:53601',
  isIpv6Endpoint: true,
  derpRegionId: 0,
  latencyMs: 25.0,
  isDirectCandidate: true,
);

const _fastAuthConfig = VpnRecoveryConfig(
  coreReadyTimeout: Duration(milliseconds: 20),
  coreReadyPollInterval: Duration(milliseconds: 5),
  holePunchWait: Duration(milliseconds: 10),
  postRestartHolePunchWait: Duration(milliseconds: 10),
  holePunchPollInterval: Duration(milliseconds: 5),
  stabilityRequiredCount: 3,
  stabilityProbeInterval: Duration(milliseconds: 5),
  stabilityObserveDuration: Duration(milliseconds: 10),
  stabilityObserveCheckInterval: Duration(milliseconds: 5),
  stackSyncDelay: Duration.zero,
  maxSameStackRestarts: 1,
  cooldownDuration: Duration(seconds: 60),
  authPollInterval: Duration(milliseconds: 5),
  authPollTimeout: Duration(milliseconds: 30),
);

class _AuthFakeSetupAction extends SetupAction {
  int restartCalls = 0;

  @override
  Future<bool> restartVpnRounds({
    int rounds = 2,
    Duration stopGap = Duration.zero,
    Duration roundInterval = Duration.zero,
    bool allowDuringRecovery = false,
  }) async {
    restartCalls++;
    return true;
  }

  @override
  Future<void> updateConfig() async {}
}

class _AuthScriptedNotifier extends VpnRecoveryNotifier {
  final Queue<TailscaleStatusResult> statusQueue;
  TailscaleStatusResult fallbackStatus;
  TailscalePingResult fallbackPing;

  _AuthScriptedNotifier({
    List<TailscaleStatusResult> statuses = const [],
    TailscaleStatusResult? fallbackStatus,
    TailscalePingResult? fallbackPing,
  }) : statusQueue = Queue.of(statuses),
       fallbackStatus = fallbackStatus ?? _needsLoginStatus,
       fallbackPing = fallbackPing ?? _directPing;

  @override
  Future<TailscaleStatusResult> fetchStatus() async {
    if (statusQueue.isNotEmpty) {
      return statusQueue.removeFirst();
    }
    return fallbackStatus;
  }

  @override
  Future<TailscalePingResult> pingPeer(
    String targetIp, {
    String? proxyName,
  }) async {
    return fallbackPing;
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  ({
    ProviderContainer container,
    _AuthFakeSetupAction setup,
    _AuthScriptedNotifier notifier,
    List<Uri> launchedUris,
  })
  createHarness({
    required TailscaleRecoveryPlatformAdapter adapter,
    List<TailscaleStatusResult> statuses = const [],
    TailscaleStatusResult? fallbackStatus,
    bool browserSucceeds = true,
    bool browserThrows = false,
  }) {
    final setup = _AuthFakeSetupAction();
    final notifier = _AuthScriptedNotifier(
      statuses: statuses,
      fallbackStatus: fallbackStatus,
    );
    final launchedUris = <Uri>[];
    final container = ProviderContainer(
      overrides: [
        vpnRecoveryConfigProvider.overrideWithValue(_fastAuthConfig),
        tailscaleRecoveryAdapterProvider.overrideWithValue(adapter),
        tailscaleAuthUrlLauncherProvider.overrideWithValue((uri) async {
          launchedUris.add(uri);
          if (browserThrows) {
            throw StateError('no browser installed');
          }
          return browserSucceeds;
        }),
        setupActionProvider.overrideWith(() => setup),
        vpnRecoveryProvider.overrideWith(() => notifier),
      ],
    );
    addTearDown(container.dispose);
    container.listen(patchClashConfigProvider, (_, _) {});
    container.listen(coreStatusProvider, (_, _) {});
    container.listen(authorizedTunEnableProvider, (_, _) {});
    container.listen(runTimeProvider, (_, _) {});
    container.listen(vpnRecoveryProvider, (_, _) {});
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    container.read(authorizedTunEnableProvider.notifier).value =
        TunAuthorizationState.authorized;
    container.read(runTimeProvider.notifier).value = 1000;
    container.read(vpnRecoveryProvider.notifier);
    return (
      container: container,
      setup: setup,
      notifier: notifier,
      launchedUris: launchedUris,
    );
  }

  group('Unified Tailscale Authorization across Android/Win/macOS/Linux', () {
    for (final entry in <(String, TailscaleRecoveryPlatformAdapter)>[
      ('android', const AndroidTailscaleRecoveryAdapter()),
      (
        'windows',
        WindowsTailscaleRecoveryAdapter(
          readHelperReadiness: () async => HelperReadiness.ready,
        ),
      ),
      ('macos', const ReadOnlyDesktopTailscaleRecoveryAdapter('macos')),
      ('linux', const ReadOnlyDesktopTailscaleRecoveryAdapter('linux')),
    ]) {
      test(
        'detects NeedsLogin without misclassifying as conflict on ${entry.$1}',
        () async {
          final h = createHarness(
            adapter: entry.$2,
            fallbackStatus: _needsLoginStatus,
          );

          final ok = await h.notifier.onVpnStarted();
          expect(ok, isFalse);
          expect(h.setup.restartCalls, 0);

          final state = h.container.read(vpnRecoveryProvider);
          expect(state.authState, TailscaleAuthState.needsLogin);
          expect(state.needsAuthorization, isTrue);
          expect(state.authUrl, _authUrl);
          expect(state.identityConflict, isFalse);
          expect(state.phase, VpnRecoveryPhase.idle);
        },
      );
    }

    test(
      'opens browser once, polls boundedly, and auto-resumes Direct detection',
      () async {
        final h = createHarness(
          adapter: const AndroidTailscaleRecoveryAdapter(),
          statuses: [_needsLoginStatus, _needsLoginStatus, _authorizedStatus],
          fallbackStatus: _authorizedStatus,
        );

        await h.notifier.onVpnStarted();
        expect(
          h.container.read(vpnRecoveryProvider).authState,
          TailscaleAuthState.needsLogin,
        );

        expect(await h.notifier.openAuthUrl(), isTrue);
        // Second click while polling must not open duplicate browser tab.
        expect(await h.notifier.openAuthUrl(), isTrue);
        expect(h.launchedUris, [Uri.parse(_authUrl)]);

        await Future<void>.delayed(const Duration(milliseconds: 60));
        final state = h.container.read(vpnRecoveryProvider);
        expect(state.authState, TailscaleAuthState.authorized);
        expect(state.needsAuthorization, isFalse);
        expect(state.authUrl, isEmpty);
        expect(state.isPollingAuth, isFalse);
        expect(state.linkState, TailscaleLinkState.directStable);
      },
    );

    test('already authorized device never prompts for login', () async {
      final h = createHarness(
        adapter: const AndroidTailscaleRecoveryAdapter(),
        fallbackStatus: _authorizedStatus,
      );

      final ok = await h.notifier.onVpnStarted();
      expect(ok, isTrue);
      final state = h.container.read(vpnRecoveryProvider);
      expect(state.authState, TailscaleAuthState.authorized);
      expect(state.needsAuthorization, isFalse);
      expect(state.authUrl, isEmpty);
      expect(h.launchedUris, isEmpty);
    });

    test('handles empty authUrl, missing browser, and auth timeout', () async {
      final emptyUrl = createHarness(
        adapter: const ReadOnlyDesktopTailscaleRecoveryAdapter('linux'),
        fallbackStatus: const TailscaleStatusResult(
          available: true,
          proxyName: 'ts-main',
          started: true,
          backendState: 'NeedsLogin',
          authState: TailscaleAuthState.needsLogin,
          needsLogin: true,
          authUrl: '',
        ),
      );
      await emptyUrl.notifier.probeOnce();
      expect(await emptyUrl.notifier.openAuthUrl(), isFalse);
      expect(emptyUrl.launchedUris, isEmpty);
      expect(
        emptyUrl.container.read(vpnRecoveryProvider).authFeedback,
        contains('empty'),
      );

      final noBrowser = createHarness(
        adapter: const ReadOnlyDesktopTailscaleRecoveryAdapter('linux'),
        fallbackStatus: _needsLoginStatus,
        browserThrows: true,
      );
      await noBrowser.notifier.probeOnce();
      expect(await noBrowser.notifier.openAuthUrl(), isFalse);
      expect(
        noBrowser.container.read(vpnRecoveryProvider).authFeedback,
        contains('No system browser'),
      );

      final timeout = createHarness(
        adapter: const ReadOnlyDesktopTailscaleRecoveryAdapter('macos'),
        fallbackStatus: _needsLoginStatus,
      );
      await timeout.notifier.probeOnce();
      expect(await timeout.notifier.openAuthUrl(), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final state = timeout.container.read(vpnRecoveryProvider);
      expect(state.isPollingAuth, isFalse);
      expect(state.authFeedback, contains('timed out'));
    });

    test(
      'halts immediately if identity conflict appears during auth',
      () async {
        const conflictStatus = TailscaleStatusResult(
          available: true,
          proxyName: 'ts-main',
          started: true,
          backendState: 'Running',
          authState: TailscaleAuthState.identityConflict,
          identityConflict: true,
          identityConflictReason: 'Duplicate node key detected',
        );
        final h = createHarness(
          adapter: const AndroidTailscaleRecoveryAdapter(),
          statuses: [_needsLoginStatus, conflictStatus],
          fallbackStatus: conflictStatus,
        );

        await h.notifier.probeOnce();
        expect(await h.notifier.openAuthUrl(), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 40));

        final state = h.container.read(vpnRecoveryProvider);
        expect(state.identityConflict, isTrue);
        expect(state.authState, TailscaleAuthState.identityConflict);
        expect(state.phase, VpnRecoveryPhase.identityConflict);
        expect(state.isPollingAuth, isFalse);
        expect(h.setup.restartCalls, 0);
      },
    );
  });
}
