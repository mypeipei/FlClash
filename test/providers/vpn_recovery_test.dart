import 'dart:collection';

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/tailscale.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/vpn_recovery.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSetupAction extends SetupAction {
  final List<TunStack> restartedStacks = [];
  bool restartSucceeds = true;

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
}

class _ScriptedVpnRecoveryNotifier extends VpnRecoveryNotifier {
  final Queue<TailscaleStatusResult> statusQueue;
  final Queue<TailscalePingResult> pingQueue;
  TailscaleStatusResult fallbackStatus;
  TailscalePingResult fallbackPing;

  _ScriptedVpnRecoveryNotifier({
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
             proxyName: 'ts-main',
             started: true,
             backendState: 'Running',
             peers: [
               TailscalePeerSnapshot(
                 hostName: 'home',
                 tailscaleIps: [defaultTailscaleDirectPeerIp],
                 online: true,
                 relay: 'hkg',
               ),
             ],
           ),
       fallbackPing =
           fallbackPing ??
           const TailscalePingResult(
             proxyName: 'ts-main',
             ip: defaultTailscaleDirectPeerIp,
             derpRegionId: 21,
             derpRegionCode: 'hkg',
             latencyMs: 80,
           );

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
    if (pingQueue.isNotEmpty) {
      return pingQueue.removeFirst();
    }
    return fallbackPing;
  }
}

const _directPing = TailscalePingResult(
  proxyName: 'ts-main',
  ip: defaultTailscaleDirectPeerIp,
  endpoint: '[2408:8453:3468:fa29:2d8c:5bc4:23c1:d3df]:53601',
  isIpv6Endpoint: true,
  derpRegionId: 0,
  latencyMs: 18.5,
  isDirectCandidate: true,
);

const _derpPing = TailscalePingResult(
  proxyName: 'ts-main',
  ip: defaultTailscaleDirectPeerIp,
  derpRegionId: 21,
  derpRegionCode: 'hkg',
  latencyMs: 85.0,
);

const _fastConfig = VpnRecoveryConfig(
  holePunchWait: Duration(milliseconds: 10),
  holePunchPollInterval: Duration(milliseconds: 5),
  stabilityRequiredCount: 3,
  stabilityProbeInterval: Duration.zero,
  stabilityObserveDuration: Duration.zero,
  postRestartSettle: Duration.zero,
  stackSyncDelay: Duration.zero,
  maxSameStackRestarts: 2,
  cooldownDuration: Duration(seconds: 30),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  ProviderContainer createContainer({
    required _ScriptedVpnRecoveryNotifier recovery,
    required _FakeSetupAction setup,
    TunStack initialStack = TunStack.mixed,
  }) {
    final container = ProviderContainer(
      overrides: [
        vpnRecoveryConfigProvider.overrideWithValue(_fastConfig),
        vpnRecoveryProvider.overrideWith(() => recovery),
        setupActionProvider.overrideWith(() => setup),
      ],
    );
    addTearDown(container.dispose);
    container.listen(patchClashConfigProvider, (_, _) {});
    container.read(runTimeProvider.notifier).value = 1000;
    container
        .read(patchClashConfigProvider.notifier)
        .update((cfg) => cfg.copyWith.tun(stack: initialStack));
    return container;
  }

  test('does not treat Online=true DERP peer as Direct', () async {
    final setup = _FakeSetupAction();
    final recovery = _ScriptedVpnRecoveryNotifier(pings: [_derpPing]);
    final container = createContainer(recovery: recovery, setup: setup);

    final linkState = await container
        .read(vpnRecoveryProvider.notifier)
        .probeOnce();

    expect(linkState, TailscaleLinkState.derp);
    expect(setup.restartedStacks, isEmpty);
  });

  test(
    'confirms stable IPv6 Direct after 3 probes + observation with 0 restarts',
    () async {
      final setup = _FakeSetupAction();
      final recovery = _ScriptedVpnRecoveryNotifier(fallbackPing: _directPing);
      final container = createContainer(recovery: recovery, setup: setup);

      final ok = await container
          .read(vpnRecoveryProvider.notifier)
          .startSmartRecovery();

      expect(ok, isTrue);
      expect(setup.restartedStacks, isEmpty);
      final state = container.read(vpnRecoveryProvider);
      expect(state.phase, VpnRecoveryPhase.directConfirmed);
      expect(state.linkState, TailscaleLinkState.directStable);
      expect(state.consecutiveDirectHits, 3);
    },
  );

  test(
    'does not confirm single IPv6 Direct ping when second probe regresses',
    () async {
      final setup = _FakeSetupAction();
      final recovery = _ScriptedVpnRecoveryNotifier(
        pings: [_directPing, _directPing, _derpPing],
        fallbackPing: _derpPing,
      );
      final container = createContainer(recovery: recovery, setup: setup);

      final ok = await container
          .read(vpnRecoveryProvider.notifier)
          .startSmartRecovery();

      expect(ok, isFalse);
      expect(setup.restartedStacks, hasLength(2));
      expect(
        container.read(vpnRecoveryProvider).phase,
        VpnRecoveryPhase.failedCooldown,
      );
    },
  );

  test(
    'halts immediately on identity conflict without restarting VPN',
    () async {
      final setup = _FakeSetupAction();
      final recovery = _ScriptedVpnRecoveryNotifier(
        fallbackStatus: const TailscaleStatusResult(
          available: true,
          proxyName: 'ts-main',
          started: true,
          backendState: 'Running',
          identityConflict: true,
          identityConflictReason: 'Duplicate node key detected',
        ),
      );
      final container = createContainer(recovery: recovery, setup: setup);

      final ok = await container
          .read(vpnRecoveryProvider.notifier)
          .startSmartRecovery();

      expect(ok, isFalse);
      expect(setup.restartedStacks, isEmpty);
      final state = container.read(vpnRecoveryProvider);
      expect(state.phase, VpnRecoveryPhase.identityConflict);
      expect(state.identityConflict, isTrue);
    },
  );

  test(
    'rotates System -> MIPS -> Mixed when enabled and restores stack on fail',
    () async {
      final setup = _FakeSetupAction();
      final recovery = _ScriptedVpnRecoveryNotifier(fallbackPing: _derpPing);
      final container = createContainer(
        recovery: recovery,
        setup: setup,
        initialStack: TunStack.mixed,
      );
      container.read(vpnRecoveryProvider.notifier).setAllowStackRotation(true);

      final ok = await container
          .read(vpnRecoveryProvider.notifier)
          .startSmartRecovery();

      expect(ok, isFalse);
      expect(setup.restartedStacks, [
        TunStack.mixed,
        TunStack.mixed,
        TunStack.system,
        TunStack.mips,
        TunStack.mixed,
      ]);
      expect(
        container.read(patchClashConfigProvider).tun.stack,
        TunStack.mixed,
      );
    },
  );
}
