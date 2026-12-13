import 'dart:async';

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

const _envSelfIp = '100.100.168.78';
const _envPeerIp = '100.100.168.99';

const _envStatusRunning = TailscaleStatusResult(
  available: true,
  proxyName: 'ts-main',
  started: true,
  backendState: 'Running',
  authState: TailscaleAuthState.authorized,
  selfIps: [_envSelfIp],
  peers: [
    TailscalePeerSnapshot(
      hostName: 'home-nas',
      tailscaleIps: [_envPeerIp],
      online: true,
    ),
  ],
);

const _envDerpPing = TailscalePingResult(
  proxyName: 'ts-main',
  ip: _envPeerIp,
  derpRegionId: 21,
  derpRegionCode: 'hkg',
  latencyMs: 80.0,
);

const _envIpv4DirectPing = TailscalePingResult(
  proxyName: 'ts-main',
  ip: _envPeerIp,
  endpoint: '198.51.100.20:41641',
  isIpv6Endpoint: false,
  derpRegionId: 0,
  latencyMs: 22.0,
  isDirectCandidate: false,
);

const _envFastConfig = VpnRecoveryConfig(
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
  ipv6DebounceDuration: Duration(seconds: 10),
);

class _EnvFakeSetupAction extends SetupAction {
  final List<TunStack> restartedStacks = [];

  @override
  Future<bool> restartVpnRounds({
    int rounds = 2,
    Duration stopGap = Duration.zero,
    Duration roundInterval = Duration.zero,
    bool allowDuringRecovery = false,
  }) async {
    restartedStacks.add(ref.read(patchClashConfigProvider).tun.stack);
    return true;
  }

  @override
  Future<void> updateConfig() async {}
}

class _EnvScriptedNotifier extends VpnRecoveryNotifier {
  TailscaleStatusResult status;
  TailscalePingResult ping;
  Ipv6EnvironmentResult envResult;
  bool throwIpv6Timeout = false;
  Completer<Ipv6EnvironmentResult>? holdIpv6Check;
  int ipv6FetchCount = 0;

  _EnvScriptedNotifier({
    this.status = _envStatusRunning,
    this.ping = _envDerpPing,
    this.envResult = const Ipv6EnvironmentResult(
      status: Ipv6EnvironmentStatus.available,
      hasSystemIpv6: true,
      hasPublicIpv6: true,
      hasDefaultRoute: true,
      udpReachable: true,
      publicAddresses: ['2408:8453::10'],
      physicalInterfaces: ['wlan0'],
    ),
  });

  @override
  Future<TailscaleStatusResult> fetchStatus() async => status;

  @override
  Future<TailscalePingResult> pingPeer(
    String targetIp, {
    String? proxyName,
  }) async => ping;

  @override
  Future<Ipv6EnvironmentResult> fetchIpv6Environment() async {
    ipv6FetchCount++;
    if (holdIpv6Check case final gate?) {
      return gate.future;
    }
    if (throwIpv6Timeout) {
      throw TimeoutException('ipv6 probe timed out');
    }
    return envResult;
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  ({
    ProviderContainer container,
    _EnvFakeSetupAction setup,
    _EnvScriptedNotifier notifier,
  })
  createHarness({
    TailscaleStatusResult status = _envStatusRunning,
    TailscalePingResult ping = _envDerpPing,
    Ipv6EnvironmentResult envResult = const Ipv6EnvironmentResult(
      status: Ipv6EnvironmentStatus.available,
      hasSystemIpv6: true,
      hasPublicIpv6: true,
      hasDefaultRoute: true,
      udpReachable: true,
    ),
  }) {
    final setup = _EnvFakeSetupAction();
    final notifier = _EnvScriptedNotifier(
      status: status,
      ping: ping,
      envResult: envResult,
    );
    final container = ProviderContainer(
      overrides: [
        vpnRecoveryConfigProvider.overrideWithValue(_envFastConfig),
        tailscaleRecoveryAdapterProvider.overrideWithValue(
          const AndroidTailscaleRecoveryAdapter(),
        ),
        setupActionProvider.overrideWith(() => setup),
        vpnRecoveryProvider.overrideWith(() => notifier),
      ],
    );
    addTearDown(container.dispose);
    container.listen(patchClashConfigProvider, (_, _) {});
    container.listen(runTimeProvider, (_, _) {});
    container.listen(vpnRecoveryProvider, (_, _) {});
    container.read(runTimeProvider.notifier).value = 1000;
    container.read(vpnRecoveryProvider.notifier);
    return (container: container, setup: setup, notifier: notifier);
  }

  group('IPv6 Environment Detection & Recovery Guard', () {
    test(
      'pauses IPv6 recovery and stack rotation when IPv6 is disabled',
      () async {
        final h = createHarness(
          ping: _envDerpPing,
          envResult: const Ipv6EnvironmentResult(
            status: Ipv6EnvironmentStatus.ipv6Disabled,
          ),
        );

        final ok = await h.notifier.onVpnStarted();
        expect(ok, isFalse);
        expect(h.setup.restartedStacks, isEmpty);
        final state = h.container.read(vpnRecoveryProvider);
        expect(state.ipv6Env.status, Ipv6EnvironmentStatus.ipv6Disabled);
        expect(state.stopReason, contains('IPv6 unavailable'));
      },
    );

    test('pauses IPv6 recovery when only link-local address exists', () async {
      final h = createHarness(
        ping: _envDerpPing,
        envResult: const Ipv6EnvironmentResult(
          status: Ipv6EnvironmentStatus.noPublicAddress,
          hasSystemIpv6: true,
          hasPublicIpv6: false,
        ),
      );

      final ok = await h.notifier.onVpnStarted();
      expect(ok, isFalse);
      expect(h.setup.restartedStacks, isEmpty);
      expect(
        h.container.read(vpnRecoveryProvider).ipv6Env.status,
        Ipv6EnvironmentStatus.noPublicAddress,
      );
    });

    test(
      'timeout does not classify IPv6 as disabled and allows bounded recovery',
      () async {
        final h = createHarness(ping: _envDerpPing);
        h.notifier.throwIpv6Timeout = true;

        final ok = await h.notifier.onVpnStarted();
        expect(ok, isFalse);
        expect(
          h.container.read(vpnRecoveryProvider).ipv6Env.status,
          Ipv6EnvironmentStatus.timeout,
        );
        expect(
          h.container.read(vpnRecoveryProvider).ipv6Env.status
              .isConfirmedUnavailable,
          isFalse,
        );
        expect(h.setup.restartedStacks, isNotEmpty);
      },
    );

    test('IPv4 Direct skips unnecessary VPN restart', () async {
      final h = createHarness(ping: _envIpv4DirectPing);

      final ok = await h.notifier.onVpnStarted();
      expect(ok, isTrue);
      expect(h.setup.restartedStacks, isEmpty);
      expect(
        h.container.read(vpnRecoveryProvider).linkState,
        TailscaleLinkState.ipv4Direct,
      );
    });

    test(
      'debounces network change checks and cancels IPv6 check on VPN stop',
      () async {
        final h = createHarness(ping: _envIpv4DirectPing);
        final gate = Completer<Ipv6EnvironmentResult>();
        h.notifier.holdIpv6Check = gate;

        final pending = h.notifier.checkIpv6Environment(force: true);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        expect(h.container.read(vpnRecoveryProvider).isCheckingIpv6, isTrue);

        h.notifier.onVpnStopped();
        expect(h.container.read(vpnRecoveryProvider).isCheckingIpv6, isFalse);
        h.notifier.holdIpv6Check = null;
        gate.complete(
          const Ipv6EnvironmentResult(status: Ipv6EnvironmentStatus.available),
        );
        await pending;

        await h.notifier.checkIpv6Environment(force: true);
        final countAfterForce = h.notifier.ipv6FetchCount;
        await h.notifier.onNetworkChanged();
        expect(h.notifier.ipv6FetchCount, countAfterForce);
      },
    );
  });
}
