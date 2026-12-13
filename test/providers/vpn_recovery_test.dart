import 'dart:async';
import 'dart:collection';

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

const _selfIp = '100.100.168.78';
const _remotePeerIp = '100.100.168.99';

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
  bool throwPingTimeout = false;
  Completer<TailscalePingResult>? holdPing;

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
             selfIps: [_selfIp],
             peers: [
               TailscalePeerSnapshot(
                 hostName: 'phone-self',
                 tailscaleIps: [_selfIp],
                 online: true,
               ),
               TailscalePeerSnapshot(
                 hostName: 'home-nas',
                 tailscaleIps: [_remotePeerIp],
                 online: true,
                 relay: 'hkg',
               ),
             ],
           ),
       fallbackPing =
           fallbackPing ??
           const TailscalePingResult(
             proxyName: 'ts-main',
             ip: _remotePeerIp,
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
    if (holdPing case final gate?) {
      return gate.future;
    }
    if (throwPingTimeout) {
      throw TimeoutException('ping timed out');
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

const _ipv6DirectPing = TailscalePingResult(
  proxyName: 'ts-main',
  ip: _remotePeerIp,
  endpoint: '[2408:8453:3468:fa29:2d8c:5bc4:23c1:d3df]:53601',
  isIpv6Endpoint: true,
  derpRegionId: 0,
  latencyMs: 34.4,
  isDirectCandidate: true,
);

const _ipv4DirectPing = TailscalePingResult(
  proxyName: 'ts-main',
  ip: _remotePeerIp,
  endpoint: '203.0.113.10:41641',
  isIpv6Endpoint: false,
  derpRegionId: 0,
  latencyMs: 28.0,
);

const _derpPing = TailscalePingResult(
  proxyName: 'ts-main',
  ip: _remotePeerIp,
  derpRegionId: 21,
  derpRegionCode: 'hkg',
  latencyMs: 85.0,
);

const _timeoutPing = TailscalePingResult(
  proxyName: 'ts-main',
  ip: _remotePeerIp,
  err: 'context deadline exceeded',
);

const _fastConfig = VpnRecoveryConfig(
  holePunchWait: Duration(milliseconds: 10),
  postRestartHolePunchWait: Duration(milliseconds: 10),
  holePunchPollInterval: Duration(milliseconds: 5),
  coreReadyTimeout: Duration(milliseconds: 10),
  coreReadyPollInterval: Duration(milliseconds: 5),
  stabilityRequiredCount: 3,
  stabilityProbeInterval: Duration.zero,
  stabilityObserveDuration: Duration(milliseconds: 10),
  stabilityObserveCheckInterval: Duration(milliseconds: 5),
  stackSyncDelay: Duration.zero,
  maxSameStackRestarts: 1,
  cooldownDuration: Duration(seconds: 60),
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
        tailscaleRecoveryAdapterProvider.overrideWithValue(
          const AndroidTailscaleRecoveryAdapter(),
        ),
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

  test('production config defaults match Phase 6 tuned windows and limits', () {
    const defaults = VpnRecoveryConfig();
    expect(defaults.holePunchWait, const Duration(seconds: 30));
    expect(defaults.maxSameStackRestarts, 1);
    expect(defaults.postRestartHolePunchWait, const Duration(seconds: 45));
    expect(defaults.stabilityRequiredCount, 3);
    expect(defaults.stabilityProbeInterval, const Duration(seconds: 2));
    expect(defaults.stabilityObserveDuration, const Duration(seconds: 30));
    expect(defaults.cooldownDuration, const Duration(seconds: 60));
  });

  test(
    'defaults allowStackRotation to true while preserving explicit user false',
    () async {
      final setup = _FakeSetupAction();
      final freshRecovery = _ScriptedVpnRecoveryNotifier();
      final freshContainer = createContainer(
        recovery: freshRecovery,
        setup: setup,
      );
      await freshContainer.read(vpnRecoveryProvider.notifier).loadSavedPeer();
      expect(
        freshContainer.read(vpnRecoveryProvider).allowStackRotation,
        isTrue,
      );

      await freshContainer
          .read(vpnRecoveryProvider.notifier)
          .setAllowStackRotation(false);

      final reloadedRecovery = _ScriptedVpnRecoveryNotifier();
      final reloadedContainer = createContainer(
        recovery: reloadedRecovery,
        setup: _FakeSetupAction(),
      );
      await reloadedContainer
          .read(vpnRecoveryProvider.notifier)
          .loadSavedPeer();
      expect(
        reloadedContainer.read(vpnRecoveryProvider).allowStackRotation,
        isFalse,
      );
    },
  );

  test('auto-selects valid remote peer and excludes self IP', () async {
    SharedPreferences.setMockInitialValues({
      'tailscale_direct_last_peer_ip': _selfIp,
    });
    final setup = _FakeSetupAction();
    final recovery = _ScriptedVpnRecoveryNotifier(pings: [_derpPing]);
    final container = createContainer(recovery: recovery, setup: setup);

    final linkState = await container
        .read(vpnRecoveryProvider.notifier)
        .probeOnce();

    expect(linkState, TailscaleLinkState.derp);
    final state = container.read(vpnRecoveryProvider);
    expect(state.targetPeerIp, _remotePeerIp);
    expect(state.peers.map((p) => p.primaryIp), [_remotePeerIp]);
  });

  test('distinguishes CoreNotReady, Timeout, IPv4 Direct, and DERP', () async {
    final setup = _FakeSetupAction();
    final recovery = _ScriptedVpnRecoveryNotifier(
      statuses: const [
        TailscaleStatusResult(
          available: true,
          started: false,
          backendState: 'Starting',
        ),
      ],
      pings: [_timeoutPing, _ipv4DirectPing, _derpPing],
    );
    final container = createContainer(recovery: recovery, setup: setup);
    final notifier = container.read(vpnRecoveryProvider.notifier);

    expect(await notifier.probeOnce(), TailscaleLinkState.coreNotReady);
    expect(await notifier.probeOnce(), TailscaleLinkState.probeTimeout);
    expect(await notifier.probeOnce(), TailscaleLinkState.ipv4Direct);
    expect(await notifier.probeOnce(), TailscaleLinkState.derp);
  });

  test(
    'probeOnce auto-completes stability check instead of staying confirming',
    () async {
      final setup = _FakeSetupAction();
      final recovery = _ScriptedVpnRecoveryNotifier(
        fallbackPing: _ipv6DirectPing,
      );
      final container = createContainer(recovery: recovery, setup: setup);

      final result = await container
          .read(vpnRecoveryProvider.notifier)
          .probeOnce();

      expect(result, TailscaleLinkState.directStable);
      final state = container.read(vpnRecoveryProvider);
      expect(state.phase, VpnRecoveryPhase.directConfirmed);
      expect(state.linkState, TailscaleLinkState.directStable);
      expect(state.lastSuccessfulStack, TunStack.mixed);
      expect(setup.restartedStacks, isEmpty);
    },
  );

  test(
    'does not confirm Direct when regression occurs during observation window',
    () async {
      final setup = _FakeSetupAction();
      final recovery = _ScriptedVpnRecoveryNotifier(
        pings: [
          _ipv6DirectPing,
          _ipv6DirectPing,
          _ipv6DirectPing,
          _ipv6DirectPing,
          _derpPing,
        ],
        fallbackPing: _derpPing,
      );
      final container = createContainer(recovery: recovery, setup: setup);
      await container
          .read(vpnRecoveryProvider.notifier)
          .setAllowStackRotation(false);

      final ok = await container
          .read(vpnRecoveryProvider.notifier)
          .startSmartRecovery();

      expect(ok, isFalse);
      expect(setup.restartedStacks, hasLength(1));
      expect(
        container.read(vpnRecoveryProvider).phase,
        VpnRecoveryPhase.failedCooldown,
      );
    },
  );

  test(
    'prioritizes remembered stack when rotation enabled and restores on fail',
    () async {
      SharedPreferences.setMockInitialValues({
        'tailscale_direct_last_success_stack': TunStack.mips.name,
      });
      final setup = _FakeSetupAction();
      final recovery = _ScriptedVpnRecoveryNotifier(fallbackPing: _derpPing);
      final container = createContainer(
        recovery: recovery,
        setup: setup,
        initialStack: TunStack.mixed,
      );
      await container
          .read(vpnRecoveryProvider.notifier)
          .setAllowStackRotation(true);

      final ok = await container
          .read(vpnRecoveryProvider.notifier)
          .startSmartRecovery();

      expect(ok, isFalse);
      expect(setup.restartedStacks, [
        TunStack.mixed,
        TunStack.mips,
        TunStack.system,
        TunStack.mixed,
      ]);
      expect(
        container.read(patchClashConfigProvider).tun.stack,
        TunStack.mixed,
      );
    },
  );

  test(
    'halts immediately on identity conflict and preserves stack and identity',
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
      final container = createContainer(
        recovery: recovery,
        setup: setup,
        initialStack: TunStack.mixed,
      );
      await container
          .read(vpnRecoveryProvider.notifier)
          .setAllowStackRotation(true);

      final ok = await container
          .read(vpnRecoveryProvider.notifier)
          .startSmartRecovery();

      expect(ok, isFalse);
      expect(setup.restartedStacks, isEmpty);
      final state = container.read(vpnRecoveryProvider);
      expect(state.phase, VpnRecoveryPhase.identityConflict);
      expect(state.identityConflict, isTrue);
      expect(
        container.read(patchClashConfigProvider).tun.stack,
        TunStack.mixed,
      );
    },
  );

  test(
    'cancelRecovery stops active run and mutex blocks manual restart',
    () async {
      final setup = _FakeSetupAction();
      final gate = Completer<TailscalePingResult>();
      final recovery = _ScriptedVpnRecoveryNotifier()..holdPing = gate;
      final container = createContainer(recovery: recovery, setup: setup);

      final running = container
          .read(vpnRecoveryProvider.notifier)
          .startSmartRecovery();
      await Future<void>.delayed(Duration.zero);

      final manualBlocked = await container
          .read(setupActionProvider.notifier)
          .restartVpnRounds(rounds: 1);
      expect(manualBlocked, isFalse);

      container.read(vpnRecoveryProvider.notifier).cancelRecovery();
      gate.complete(_derpPing);

      expect(await running, isFalse);
      expect(
        container.read(vpnRecoveryProvider).phase,
        VpnRecoveryPhase.cancelled,
      );
      expect(setup.restartedStacks, isEmpty);
    },
  );

  group('onVpnStarted auto-check and auto-recovery', () {
    test('stable IPv6 Direct on VPN start triggers 0 restarts', () async {
      final setup = _FakeSetupAction();
      final recovery = _ScriptedVpnRecoveryNotifier(
        fallbackPing: _ipv6DirectPing,
      );
      final container = createContainer(recovery: recovery, setup: setup);

      final ok = await container
          .read(vpnRecoveryProvider.notifier)
          .onVpnStarted();

      expect(ok, isTrue);
      expect(setup.restartedStacks, isEmpty);
      final state = container.read(vpnRecoveryProvider);
      expect(state.linkState, TailscaleLinkState.directStable);
      expect(state.phase, VpnRecoveryPhase.directConfirmed);
    });

    test('DERP on VPN start auto-recovers when setting is enabled', () async {
      final setup = _FakeSetupAction();
      final recovery = _ScriptedVpnRecoveryNotifier(fallbackPing: _derpPing);
      final container = createContainer(recovery: recovery, setup: setup);
      await container
          .read(vpnRecoveryProvider.notifier)
          .setAllowStackRotation(false);

      final ok = await container
          .read(vpnRecoveryProvider.notifier)
          .onVpnStarted();

      expect(ok, isFalse);
      expect(setup.restartedStacks, [TunStack.mixed]);
      expect(
        container.read(vpnRecoveryProvider).phase,
        VpnRecoveryPhase.failedCooldown,
      );
    });

    test('DERP on VPN start only detects when auto-recover is off', () async {
      final setup = _FakeSetupAction();
      final recovery = _ScriptedVpnRecoveryNotifier(fallbackPing: _derpPing);
      final container = createContainer(recovery: recovery, setup: setup);
      await container
          .read(vpnRecoveryProvider.notifier)
          .setAutoRecoverOnVpnStart(false);

      final ok = await container
          .read(vpnRecoveryProvider.notifier)
          .onVpnStarted();

      expect(ok, isFalse);
      expect(setup.restartedStacks, isEmpty);
      final state = container.read(vpnRecoveryProvider);
      expect(state.linkState, TailscaleLinkState.derp);
      expect(state.phase, VpnRecoveryPhase.idle);
    });

    test('Offline peer on VPN start stops without restarting VPN', () async {
      final setup = _FakeSetupAction();
      final recovery = _ScriptedVpnRecoveryNotifier(
        fallbackStatus: const TailscaleStatusResult(
          available: true,
          proxyName: 'ts-main',
          started: true,
          backendState: 'Running',
          selfIps: [_selfIp],
          peers: [
            TailscalePeerSnapshot(
              hostName: 'home-nas',
              tailscaleIps: [_remotePeerIp],
              online: false,
            ),
          ],
        ),
      );
      final container = createContainer(recovery: recovery, setup: setup);

      final ok = await container
          .read(vpnRecoveryProvider.notifier)
          .onVpnStarted();

      expect(ok, isFalse);
      expect(setup.restartedStacks, isEmpty);
      expect(
        container.read(vpnRecoveryProvider).linkState,
        TailscaleLinkState.offline,
      );
    });

    test(
      'onVpnStopped cancels active recovery and blocks background VPN restart',
      () async {
        final setup = _FakeSetupAction();
        final recovery = _ScriptedVpnRecoveryNotifier(fallbackPing: _derpPing);
        final gate = Completer<TailscalePingResult>();
        recovery.holdPing = gate;
        final container = createContainer(recovery: recovery, setup: setup);

        final running = container
            .read(vpnRecoveryProvider.notifier)
            .startSmartRecovery();
        await Future<void>.delayed(const Duration(milliseconds: 5));

        container.read(runTimeProvider.notifier).value = null;
        container.read(vpnRecoveryProvider.notifier).onVpnStopped();
        recovery.holdPing = null;
        gate.complete(_derpPing);

        expect(await running, isFalse);
        expect(setup.restartedStacks, isEmpty);
        final state = container.read(vpnRecoveryProvider);
        expect(state.phase, VpnRecoveryPhase.idle);
        expect(state.linkState, TailscaleLinkState.offline);
        expect(state.isPollingAuth, isFalse);
        expect(state.stopReason, 'VPN stopped');
      },
    );

    test(
      'VPN stop reports offline on Wi-Fi switch and resumes cleanly on restart',
      () async {
        final setup = _FakeSetupAction();
        final recovery = _ScriptedVpnRecoveryNotifier(
          fallbackPing: _ipv6DirectPing,
        );
        final container = createContainer(recovery: recovery, setup: setup);

        expect(
          await container.read(vpnRecoveryProvider.notifier).onVpnStarted(),
          isTrue,
        );

        container.read(runTimeProvider.notifier).value = null;
        container.read(vpnRecoveryProvider.notifier).onVpnStopped();
        expect(
          await container.read(vpnRecoveryProvider.notifier).probeOnce(),
          TailscaleLinkState.offline,
        );
        expect(setup.restartedStacks, isEmpty);

        container.read(runTimeProvider.notifier).value = 2000;
        expect(
          await container.read(vpnRecoveryProvider.notifier).onVpnStarted(),
          isTrue,
        );
        expect(setup.restartedStacks, isEmpty);
      },
    );
  });
}
