import 'package:fl_clash/providers/vpn_recovery.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/config/vpn_recovery.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/widgets/tailscale_status.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/host_scaffold.dart';
import '../../helpers/test_app.dart';

class _StaticVpnRecoveryNotifier extends VpnRecoveryNotifier {
  final VpnRecoveryState initial;

  _StaticVpnRecoveryNotifier(this.initial);

  @override
  VpnRecoveryState build() => initial;

  @override
  Future<void> loadSavedPeer() async {}
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> pumpCard(WidgetTester tester, VpnRecoveryState state) async {
    final container = ProviderContainer(
      overrides: [
        vpnRecoveryProvider.overrideWith(
          () => _StaticVpnRecoveryNotifier(state),
        ),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: TestApp(
          locale: const Locale('en'),
          child: HostScaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 380,
                child: DashboardDensityScope(
                  density: DashboardDensity.mobile,
                  scale: 1,
                  child: const TailscaleStatusCard(),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets(
    'renders stable IPv6 Direct status, peer, latency, and opens panel',
    (tester) async {
      await pumpCard(
        tester,
        const VpnRecoveryState(
          phase: VpnRecoveryPhase.directConfirmed,
          linkState: TailscaleLinkState.directStable,
          targetPeerIp: '100.100.168.99',
          endpoint: '[2408:8453:3468:fa29::1]:53601',
          latencyMs: 34.4,
        ),
      );

      expect(find.text('Direct (Stable IPv6)'), findsOneWidget);
      expect(find.textContaining('100.100.168.99'), findsOneWidget);
      expect(find.textContaining('34.4 ms'), findsOneWidget);

      await tester.tap(find.byType(TailscaleStatusCard));
      await tester.pumpAndSettle();

      expect(find.byType(VpnRecoveryView), findsOneWidget);
    },
  );

  testWidgets('renders DERP relay state on dashboard card', (tester) async {
    await pumpCard(
      tester,
      const VpnRecoveryState(
        phase: VpnRecoveryPhase.idle,
        linkState: TailscaleLinkState.derp,
        targetPeerIp: '100.100.168.99',
        derpRegionCode: 'hkg',
        derpRegionId: 21,
        latencyMs: 85.0,
      ),
    );

    expect(find.text('DERP Relay'), findsOneWidget);
    expect(find.textContaining('DERP:hkg'), findsOneWidget);
  });
}
