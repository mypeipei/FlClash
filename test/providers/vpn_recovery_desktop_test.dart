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

const _desktopSelfIp = '100.100.168.60';
const _desktopPeerIp = '100.100.168.99';

const _desktopStatusRunning = TailscaleStatusResult(
  available: true,
  proxyName: 'ts-desktop',
  started: true,
  backendState: 'Running',
  authState: TailscaleAuthState.authorized,
  selfIps: [_desktopSelfIp],
  peers: [
    TailscalePeerSnapshot(
      hostName: 'home-nas',
      tailscaleIps: [_desktopPeerIp],
      online: true,
    ),
  ],
);

const _desktopDerpPing = TailscalePingResult(
  proxyName: 'ts-desktop',
  ip: _desktopPeerIp,
  derpRegionId: 21,
  derpRegionCode: 'hkg',
  latencyMs: 72.0,
);

const _desktopIpv4DirectPing = TailscalePingResult(
  proxyName: 'ts-desktop',
  ip: _desktopPeerIp,
  endpoint: '198.51.100.20:41641',
  isIpv6Endpoint: false,
  derpRegionId: 0,
  latencyMs: 24.5,
  isDirectCandidate: false,
);

const _desktopIpv6DirectPing = TailscalePingResult(
  proxyName: 'ts-desktop',
  ip: _desktopPeerIp,
  endpoint: '[2408:8453:3468:fa29::1]:41641',
  isIpv6Endpoint: true,
  derpRegionId: 0,
  latencyMs: 31.2,
  isDirectCandidate: true,
);

const _fastDesktopConfig = VpnRecoveryConfig(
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

class _FakeDesktopSetupAction extends SetupAction {
  final List<TunStack> restartedStacks = [];
  final List<TunStack> updatedStacks = [];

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
  Future<void> updateConfig() async {
    updatedStacks.add(ref.read(patchClashConfigProvider).tun.stack);
  }
}

class _ScriptedDesktopRecoveryNotifier extends VpnRecoveryNotifier {
  final Queue<TailscalePingResult> pingQueue;
  final TailscalePingResult fallbackPing;

  _ScriptedDesktopRecoveryNotifier({
    List<TailscalePingResult> pings = const [],
    this.fallbackPing = _desktopDerpPing,
  }) : pingQueue = Queue.of(pings);

  @override
  Future<TailscaleStatusResult> fetchStatus() async => _desktopStatusRunning;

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

  @override
  Future<Ipv6EnvironmentResult> fetchIpv6Environment() async {
    return const Ipv6EnvironmentResult(
      status: Ipv6EnvironmentStatus.available,
      hasSystemIpv6: true,
      hasPublicIpv6: true,
      hasDefaultRoute: true,
      udpReachable: true,
      publicAddresses: ['2408:8453::10'],
      physicalInterfaces: ['en0'],
    );
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  ({
    ProviderContainer container,
    _FakeDesktopSetupAction setup,
    _ScriptedDesktopRecoveryNotifier notifier,
  })
  createHarness({
    required TailscaleRecoveryPlatformAdapter adapter,
    List<TailscalePingResult> pings = const [],
    TailscalePingResult fallbackPing = _desktopDerpPing,
    bool tunEnable = true,
    TunAuthorizationState tunAuth = TunAuthorizationState.authorized,
    CoreStatus coreStatus = CoreStatus.connected,
  }) {
    final setup = _FakeDesktopSetupAction();
    final notifier = _ScriptedDesktopRecoveryNotifier(
      pings: pings,
      fallbackPing: fallbackPing,
    );
    final container = ProviderContainer(
      overrides: [
        vpnRecoveryConfigProvider.overrideWithValue(_fastDesktopConfig),
        tailscaleRecoveryAdapterProvider.overrideWithValue(adapter),
        setupActionProvider.overrideWith(() => setup),
        vpnRecoveryProvider.overrideWith(() => notifier),
      ],
    );
    addTearDown(container.dispose);
    container.listen(patchClashConfigProvider, (_, _) {});
    container.listen(runTimeProvider, (_, _) {});
    container.listen(coreStatusProvider, (_, _) {});
    container.listen(authorizedTunEnableProvider, (_, _) {});
    container.listen(vpnRecoveryProvider, (_, _) {});
    container.read(runTimeProvider.notifier).value = 1000;
    container.read(coreStatusProvider.notifier).value = coreStatus;
    container.read(authorizedTunEnableProvider.notifier).value = tunAuth;
    container
        .read(patchClashConfigProvider.notifier)
        .update((cfg) => cfg.copyWith.tun(enable: tunEnable));
    return (container: container, setup: setup, notifier: notifier);
  }

  group('macOS & Linux Tailscale Recovery Adapters', () {
    test('macOS refuses recovery when Core lacks root:admin setuid', () async {
      final h = createHarness(
        adapter: MacOsTailscaleRecoveryAdapter(
          checkPrivilegedCore: () async => false,
        ),
      );
      final ok = await h.notifier.startSmartRecovery();
      expect(ok, isFalse);
      expect(h.setup.restartedStacks, isEmpty);
      expect(
        h.container.read(vpnRecoveryProvider).stopReason,
        contains('root:admin'),
      );
    });

    test('macOS recovers via controlled TUN rebuild when authorized', () async {
      final h = createHarness(
        adapter: MacOsTailscaleRecoveryAdapter(
          checkPrivilegedCore: () async => true,
        ),
        pings: [_desktopDerpPing, _desktopDerpPing, _desktopDerpPing],
        fallbackPing: _desktopIpv6DirectPing,
      );
      final ok = await h.notifier.startSmartRecovery();
      expect(ok, isTrue);
      expect(h.setup.restartedStacks, hasLength(1));
      expect(
        h.container.read(vpnRecoveryProvider).linkState,
        TailscaleLinkState.directStable,
      );
    });

    test('Linux AppImage blocks TUN auto-recovery cleanly', () async {
      final h = createHarness(
        adapter: LinuxTailscaleRecoveryAdapter(
          isAppImage: () => true,
          hasHelperService: () => false,
        ),
      );
      final ok = await h.notifier.startSmartRecovery();
      expect(ok, isFalse);
      expect(h.setup.restartedStacks, isEmpty);
      expect(
        h.container.read(vpnRecoveryProvider).stopReason,
        contains('AppImage'),
      );
    });

    test('Linux systemd refuses recovery when helper is not ready', () async {
      final h = createHarness(
        adapter: LinuxTailscaleRecoveryAdapter(
          isAppImage: () => false,
          hasHelperService: () => true,
          readHelperReadiness: () async => HelperReadiness.notReady,
        ),
      );
      final ok = await h.notifier.startSmartRecovery();
      expect(ok, isFalse);
      expect(h.setup.restartedStacks, isEmpty);
      expect(
        h.container.read(vpnRecoveryProvider).stopReason,
        contains('FlClashHelperService is not ready'),
      );
    });

    test('Linux systemd recovers when helper is ready', () async {
      final h = createHarness(
        adapter: LinuxTailscaleRecoveryAdapter(
          isAppImage: () => false,
          hasHelperService: () => true,
          readHelperReadiness: () async => HelperReadiness.ready,
        ),
        pings: [_desktopDerpPing, _desktopDerpPing, _desktopDerpPing],
        fallbackPing: _desktopIpv6DirectPing,
      );
      final ok = await h.notifier.startSmartRecovery();
      expect(ok, isTrue);
      expect(h.setup.restartedStacks, hasLength(1));
      expect(
        h.container.read(vpnRecoveryProvider).linkState,
        TailscaleLinkState.directStable,
      );
    });

    test('IPv4 Direct achieved during hole punch stops recovery', () async {
      final h = createHarness(
        adapter: MacOsTailscaleRecoveryAdapter(
          checkPrivilegedCore: () async => true,
        ),
        pings: [_desktopDerpPing],
        fallbackPing: _desktopIpv4DirectPing,
      );
      final ok = await h.notifier.startSmartRecovery();
      expect(ok, isTrue);
      expect(h.setup.restartedStacks, isEmpty);
      final state = h.container.read(vpnRecoveryProvider);
      expect(state.linkState, TailscaleLinkState.ipv4Direct);
      expect(state.phase, VpnRecoveryPhase.directConfirmed);
    });
  });
}
