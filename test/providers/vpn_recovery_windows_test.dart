import 'dart:async';
import 'dart:collection';

import 'package:fl_clash/core/desktop/helper_client.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/ipv6_environment.dart';
import 'package:fl_clash/models/tailscale.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/vpn_recovery.dart';
import 'package:fl_clash/providers/vpn_recovery_adapter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _winSelfIp = '100.100.168.55';
const _winPeerIp = '100.100.168.99';

const _winDirectPing = TailscalePingResult(
  proxyName: 'ts-win',
  ip: _winPeerIp,
  endpoint: '[2408:8453:3468:fa29:2d8c:5bc4:23c1:d3df]:53601',
  isIpv6Endpoint: true,
  derpRegionId: 0,
  latencyMs: 28.4,
  isDirectCandidate: true,
);

const _winDerpPing = TailscalePingResult(
  proxyName: 'ts-win',
  ip: _winPeerIp,
  derpRegionId: 21,
  derpRegionCode: 'hkg',
  latencyMs: 76.2,
);

const _fastWinConfig = VpnRecoveryConfig(
  coreReadyTimeout: Duration(milliseconds: 20),
  coreReadyPollInterval: Duration(milliseconds: 5),
  holePunchWait: Duration(milliseconds: 10),
  postRestartHolePunchWait: Duration(milliseconds: 10),
  holePunchPollInterval: Duration(milliseconds: 5),
  stabilityRequiredCount: 3,
  stabilityProbeInterval: Duration(milliseconds: 5),
  stabilityObserveDuration: Duration(milliseconds: 10),
  stabilityObserveCheckInterval: Duration(milliseconds: 5),
  maxSameStackRestarts: 1,
  stackSyncDelay: Duration(milliseconds: 5),
  cooldownDuration: Duration(seconds: 60),
);

class _FakeWindowsSetupAction extends SetupAction {
  final List<TunStack> restartedStacks = [];
  final List<TunStack> updatedStacks = [];
  bool restartSucceeds = true;
  bool disconnectOnUpdate = false;

  @override
  Future<bool> restartVpnRounds({
    int rounds = 2,
    Duration stopGap = Duration.zero,
    Duration roundInterval = Duration.zero,
    bool allowDuringRecovery = false,
  }) async {
    if (!allowDuringRecovery && ref.read(vpnRecoveryProvider).isBusy) {
      return false;
    }
    restartedStacks.add(ref.read(patchClashConfigProvider).tun.stack);
    return restartSucceeds;
  }

  @override
  Future<void> updateConfig() async {
    updatedStacks.add(ref.read(patchClashConfigProvider).tun.stack);
    if (disconnectOnUpdate) {
      ref.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
    }
  }
}

class _ScriptedWinRecoveryNotifier extends VpnRecoveryNotifier {
  final Queue<TailscaleStatusResult> statusQueue;
  final Queue<TailscalePingResult> pingQueue;
  TailscaleStatusResult fallbackStatus;
  TailscalePingResult fallbackPing;
  Completer<TailscalePingResult>? holdPing;

  _ScriptedWinRecoveryNotifier({
    List<TailscaleStatusResult> statuses = const [],
    List<TailscalePingResult> pings = const [],
    TailscaleStatusResult? fallbackStatus,
    TailscalePingResult? fallbackPing,
  }) : statusQueue = Queue.of(statuses),
       pingQueue = Queue.of(pings),
       fallbackStatus =
           fallbackStatus ??
           const TailscaleStatusResult(
             available: true,
             proxyName: 'ts-win',
             started: true,
             backendState: 'Running',
             selfIps: [_winSelfIp],
             peers: [
               TailscalePeerSnapshot(
                 hostName: 'win-desktop',
                 tailscaleIps: [_winSelfIp],
                 online: true,
               ),
               TailscalePeerSnapshot(
                 hostName: 'home-nas',
                 tailscaleIps: [_winPeerIp],
                 online: true,
                 relay: 'hkg',
               ),
             ],
           ),
       fallbackPing = fallbackPing ?? _winDerpPing;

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
    if (holdPing case final gate?) {
      return gate.future;
    }
    if (pingQueue.isNotEmpty) {
      return pingQueue.removeFirst();
    }
    return fallbackPing;
  }

  @override
  Future<Ipv6EnvironmentResult> fetchIpv6Environment() async {
    return const Ipv6EnvironmentResult(
      status: Ipv6EnvironmentStatus.available,
      hasSystemIpv6: true,
      hasPublicIpv6: true,
      hasDefaultRoute: true,
      udpReachable: true,
    );
  }
}

({
  ProviderContainer container,
  _FakeWindowsSetupAction setup,
  _ScriptedWinRecoveryNotifier notifier,
})
_createWindowsHarness({
  bool running = true,
  CoreStatus coreStatus = CoreStatus.connected,
  bool tunEnable = true,
  TunAuthorizationState tunAuth = TunAuthorizationState.authorized,
  HelperReadiness helperReadiness = HelperReadiness.ready,
  TunStack initialStack = TunStack.mixed,
  List<TailscaleStatusResult> statuses = const [],
  List<TailscalePingResult> pings = const [],
  TailscaleStatusResult? fallbackStatus,
  TailscalePingResult? fallbackPing,
}) {
  final setup = _FakeWindowsSetupAction();
  final notifier = _ScriptedWinRecoveryNotifier(
    statuses: statuses,
    pings: pings,
    fallbackStatus: fallbackStatus,
    fallbackPing: fallbackPing,
  );
  final container = ProviderContainer(
    overrides: [
      vpnRecoveryConfigProvider.overrideWithValue(_fastWinConfig),
      tailscaleRecoveryAdapterProvider.overrideWithValue(
        WindowsTailscaleRecoveryAdapter(
          readHelperReadiness: () async => helperReadiness,
        ),
      ),
      setupActionProvider.overrideWith(() => setup),
      vpnRecoveryProvider.overrideWith(() => notifier),
    ],
  );
  container.listen(patchClashConfigProvider, (_, _) {});
  container.listen(coreStatusProvider, (_, _) {});
  container.listen(authorizedTunEnableProvider, (_, _) {});
  container.listen(runTimeProvider, (_, _) {});
  container.listen(vpnRecoveryProvider, (_, _) {});
  container.read(coreStatusProvider.notifier).value = coreStatus;
  container.read(authorizedTunEnableProvider.notifier).value = tunAuth;
  container
      .read(patchClashConfigProvider.notifier)
      .update(
        (cfg) => cfg.copyWith.tun(enable: tunEnable, stack: initialStack),
      );
  container.read(runTimeProvider.notifier).value = running ? 1000 : null;
  container.read(vpnRecoveryProvider.notifier);
  return (container: container, setup: setup, notifier: notifier);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('WindowsTailscaleRecoveryAdapter & VpnRecoveryNotifier', () {
    test('detects Direct, DERP, and Offline states on Windows', () async {
      final directHarness = _createWindowsHarness(fallbackPing: _winDirectPing);
      addTearDown(directHarness.container.dispose);

      final directResult = await directHarness.notifier.probeOnce();
      expect(directResult, TailscaleLinkState.directStable);
      expect(directHarness.setup.restartedStacks, isEmpty);
      expect(directHarness.setup.updatedStacks, isEmpty);

      final derpHarness = _createWindowsHarness(fallbackPing: _winDerpPing);
      addTearDown(derpHarness.container.dispose);

      final derpResult = await derpHarness.notifier.probeOnce();
      expect(derpResult, TailscaleLinkState.derp);

      final offlineHarness = _createWindowsHarness(
        coreStatus: CoreStatus.disconnected,
      );
      addTearDown(offlineHarness.container.dispose);

      final offlineResult = await offlineHarness.notifier.probeOnce();
      expect(offlineResult, TailscaleLinkState.offline);
    });

    test(
      'blocks TUN recovery when Helper is not ready but keeps read-only probe',
      () async {
        final harness = _createWindowsHarness(
          helperReadiness: HelperReadiness.notReady,
          fallbackPing: _winDerpPing,
        );
        addTearDown(harness.container.dispose);

        final probed = await harness.notifier.probeOnce();
        expect(probed, TailscaleLinkState.derp);

        final autoRecovered = await harness.notifier.onVpnStarted();
        expect(autoRecovered, isFalse);
        expect(harness.setup.restartedStacks, isEmpty);
        expect(harness.setup.updatedStacks, isEmpty);
        final state = harness.container.read(vpnRecoveryProvider);
        expect(state.stopReason, contains('FlClashHelperService'));
      },
    );

    test('blocks TUN recovery when Helper manifest is missing', () async {
      final harness = _createWindowsHarness(
        helperReadiness: HelperReadiness.manifestMissing,
        fallbackPing: _winDerpPing,
      );
      addTearDown(harness.container.dispose);

      final recovered = await harness.notifier.startSmartRecovery();
      expect(recovered, isFalse);
      expect(harness.setup.restartedStacks, isEmpty);
      expect(harness.setup.updatedStacks, isEmpty);
      expect(
        harness.container.read(vpnRecoveryProvider).stopReason,
        contains('manifestMissing'),
      );
    });

    test(
      'blocks TUN recovery when TUN is disabled or unauthorized (no UAC)',
      () async {
        final tunOff = _createWindowsHarness(
          tunEnable: false,
          fallbackPing: _winDerpPing,
        );
        addTearDown(tunOff.container.dispose);

        expect(await tunOff.notifier.startSmartRecovery(), isFalse);
        expect(tunOff.setup.restartedStacks, isEmpty);
        expect(tunOff.setup.updatedStacks, isEmpty);
        expect(
          tunOff.container.read(vpnRecoveryProvider).stopReason,
          contains('TUN is disabled'),
        );

        final unauth = _createWindowsHarness(
          tunAuth: TunAuthorizationState.none,
          fallbackPing: _winDerpPing,
        );
        addTearDown(unauth.container.dispose);

        expect(await unauth.notifier.startSmartRecovery(), isFalse);
        expect(unauth.setup.restartedStacks, isEmpty);
        expect(unauth.setup.updatedStacks, isEmpty);
        expect(
          unauth.container.read(vpnRecoveryProvider).stopReason,
          contains('not authorized'),
        );
      },
    );

    test(
      'rebuilds TUN via updateConfig on stack switch and confirms Direct',
      () async {
        final harness = _createWindowsHarness(
          initialStack: TunStack.mixed,
          pings: [
            _winDerpPing,
            _winDerpPing,
            _winDerpPing,
            _winDerpPing,
            _winDerpPing,
            _winDerpPing,
            _winDirectPing,
            _winDirectPing,
            _winDirectPing,
            _winDirectPing,
            _winDirectPing,
            _winDirectPing,
          ],
          fallbackPing: _winDirectPing,
        );
        addTearDown(harness.container.dispose);

        final recovered = await harness.notifier.startSmartRecovery();
        expect(recovered, isTrue);
        expect(harness.setup.restartedStacks, [TunStack.mixed]);
        expect(harness.setup.updatedStacks, [TunStack.system]);
        final state = harness.container.read(vpnRecoveryProvider);
        expect(state.linkState, TailscaleLinkState.directStable);
        expect(state.lastSuccessfulStack, TunStack.system);
      },
    );

    test(
      'rolls back initial stack and enters cooldown when TUN rebuild fails',
      () async {
        final harness = _createWindowsHarness(
          initialStack: TunStack.mixed,
          fallbackPing: _winDerpPing,
        );
        addTearDown(harness.container.dispose);
        harness.setup.restartSucceeds = false;

        final recovered = await harness.notifier.startSmartRecovery();
        expect(recovered, isFalse);
        expect(
          harness.container.read(patchClashConfigProvider).tun.stack,
          TunStack.mixed,
        );
        expect(harness.setup.updatedStacks, [
          TunStack.system,
          TunStack.mips,
          TunStack.mixed,
        ]);
        final state = harness.container.read(vpnRecoveryProvider);
        expect(state.phase, VpnRecoveryPhase.failedCooldown);
        expect(state.isInCooldown, isTrue);

        expect(await harness.notifier.startSmartRecovery(), isFalse);
      },
    );

    test(
      'handles Core disconnect during Windows updateConfig safely',
      () async {
        final harness = _createWindowsHarness(
          initialStack: TunStack.mixed,
          fallbackPing: _winDerpPing,
        );
        addTearDown(harness.container.dispose);
        harness.setup.disconnectOnUpdate = true;

        final recovered = await harness.notifier.startSmartRecovery();
        expect(recovered, isFalse);
        expect(
          harness.container.read(patchClashConfigProvider).tun.stack,
          TunStack.mixed,
        );
        expect(
          harness.container.read(vpnRecoveryProvider).phase,
          VpnRecoveryPhase.failedCooldown,
        );
      },
    );

    test(
      'halts immediately on identity conflict with zero TUN rebuilds',
      () async {
        final harness = _createWindowsHarness(
          fallbackStatus: const TailscaleStatusResult(
            available: true,
            proxyName: 'ts-win',
            started: true,
            backendState: 'Running',
            selfIps: [_winSelfIp],
            health: ['Duplicate node key detected'],
            identityConflict: true,
            identityConflictReason: 'Duplicate node key detected',
          ),
        );
        addTearDown(harness.container.dispose);

        final recovered = await harness.notifier.startSmartRecovery();
        expect(recovered, isFalse);
        expect(harness.setup.restartedStacks, isEmpty);
        expect(harness.setup.updatedStacks, isEmpty);
        final state = harness.container.read(vpnRecoveryProvider);
        expect(state.identityConflict, isTrue);
        expect(state.phase, VpnRecoveryPhase.identityConflict);
      },
    );

    test('ignores duplicate concurrent recovery trigger on Windows', () async {
      final harness = _createWindowsHarness(fallbackPing: _winDirectPing);
      addTearDown(harness.container.dispose);

      final gate = Completer<TailscalePingResult>();
      harness.notifier.holdPing = gate;

      final first = harness.notifier.startSmartRecovery();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final second = await harness.notifier.startSmartRecovery();
      expect(second, isFalse);

      harness.notifier.holdPing = null;
      gate.complete(_winDirectPing);
      expect(await first, isTrue);
    });
  });
}
