import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:fl_clash/providers/vpn_recovery.dart';
import 'package:fl_clash/views/config/network.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class VpnRecoveryView extends ConsumerStatefulWidget {
  const VpnRecoveryView({super.key});

  @override
  ConsumerState<VpnRecoveryView> createState() => _VpnRecoveryViewState();
}

class _VpnRecoveryViewState extends ConsumerState<VpnRecoveryView> {
  @override
  void initState() {
    super.initState();
    unawaited(ref.read(vpnRecoveryProvider.notifier).loadSavedPeer());
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final state = ref.watch(vpnRecoveryProvider);
    final isRunning = ref.watch(isStartProvider);
    final isRestarting = ref.watch(
      vpnRestartStateProvider.select((s) => s.isRestarting),
    );
    final notifier = ref.read(vpnRecoveryProvider.notifier);
    final canOperate = isRunning && !state.isBusy && !isRestarting;

    return BaseScaffold(
      title: appLocalizations.vpnRecoveryPanel,
      body: ListView(
        padding: context.listInsets.page().copyWith(
          top: context.sectionsTopPadding,
          bottom: 16 + context.bottomInset,
        ),
        children: [
          generateSection(
            title: appLocalizations.vpnRecoveryStatus,
            items: [
              ListItem(
                title: Text(_linkStateLabel(appLocalizations, state.linkState)),
                subtitle: Text(_endpointSummary(state)),
                trailing: state.isBusy
                    ? const RepaintBoundary(child: ActivityIndicator(size: 24))
                    : null,
              ),
              if (state.identityConflict)
                ListItem(
                  title: Text(appLocalizations.vpnRecoveryIdentityConflict),
                  subtitle: Text(state.identityConflictReason ?? ''),
                ),
            ],
          ),
          generateSection(
            items: [
              _PeerSelectorItem(
                targetPeerIp: state.targetPeerIp,
                peers: state.peers
                    .map((p) => p.primaryIp)
                    .where((ip) => ip.isNotEmpty)
                    .toList(),
                enabled: !state.isBusy,
                onSelected: notifier.selectPeer,
              ),
              ListItem(
                title: Text(appLocalizations.vpnRecoveryCheckNow),
                onTap: canOperate
                    ? () => unawaited(notifier.probeOnce())
                    : null,
              ),
              ListItem(
                title: Text(
                  state.isBusy
                      ? appLocalizations.vpnRecoveryCancel
                      : appLocalizations.vpnRecoveryStart,
                ),
                subtitle: Text(_phaseSummary(state)),
                onTap: state.isBusy
                    ? notifier.cancelRecovery
                    : (canOperate && !state.isInCooldown)
                    ? () => unawaited(notifier.startSmartRecovery())
                    : null,
              ),
              const VpnRestartItem(rounds: 1),
              const VpnRestartItem(rounds: 2),
            ],
          ),
          generateSection(
            items: [
              ListItem.toggle(
                title: Text(appLocalizations.vpnRecoveryAllowStackRotation),
                subtitle: Text(
                  appLocalizations.vpnRecoveryAllowStackRotationDesc,
                ),
                value: state.allowStackRotation,
                onChanged: state.isBusy ? null : notifier.setAllowStackRotation,
              ),
            ],
          ),
          if (state.logs.isNotEmpty)
            generateSection(
              title: appLocalizations.vpnRecoveryLogs,
              items: [
                for (final entry in state.logs.reversed)
                  ListItem(title: Text(entry)),
              ],
            ),
        ],
      ),
    );
  }

  String _linkStateLabel(
    AppLocalizations l,
    TailscaleLinkState linkState,
  ) => switch (linkState) {
    TailscaleLinkState.directStable => l.vpnRecoveryStateDirectStable,
    TailscaleLinkState.directCandidate => l.vpnRecoveryStateDirectCandidate,
    TailscaleLinkState.derp => l.vpnRecoveryStateDerp,
    TailscaleLinkState.offline => l.vpnRecoveryStateOffline,
    TailscaleLinkState.unknown => l.vpnRecoveryStateUnknown,
  };

  String _endpointSummary(VpnRecoveryState state) {
    final parts = <String>[state.targetPeerIp];
    if (state.endpoint.isNotEmpty) {
      parts.add(state.endpoint);
    } else if (state.derpRegionCode.isNotEmpty) {
      parts.add('DERP:${state.derpRegionCode}');
    }
    if (state.latencyMs case final ms?) {
      parts.add('${ms.toStringAsFixed(1)} ms');
    }
    return parts.join(' · ');
  }

  String _phaseSummary(VpnRecoveryState state) => switch (state.phase) {
    VpnRecoveryPhase.idle => state.targetPeerIp,
    VpnRecoveryPhase.probing => 'Probing ${state.targetPeerIp}...',
    VpnRecoveryPhase.waitingHolePunch => 'Waiting for auto hole punch (30s)...',
    VpnRecoveryPhase.confirmingStability =>
      'Confirming stability (${state.consecutiveDirectHits}/3 + 10s)...',
    VpnRecoveryPhase.restartingVpn =>
      'Restarting VPN (${state.restartRound}/${state.maxRestartRounds})...',
    VpnRecoveryPhase.rotatingStack => 'Trying fallback TUN stack...',
    VpnRecoveryPhase.directConfirmed => 'IPv6 Direct confirmed',
    VpnRecoveryPhase.identityConflict => 'Halted: identity conflict',
    VpnRecoveryPhase.cancelled => 'Cancelled',
    VpnRecoveryPhase.failedCooldown => 'Stopped (cooldown)',
  };
}

class _PeerSelectorItem extends StatelessWidget {
  final String targetPeerIp;
  final List<String> peers;
  final bool enabled;
  final ValueChanged<String> onSelected;

  const _PeerSelectorItem({
    required this.targetPeerIp,
    required this.peers,
    required this.enabled,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final options = <String>{
      defaultTailscaleDirectPeerIp,
      if (targetPeerIp.isNotEmpty) targetPeerIp,
      ...peers,
    }.toList(growable: false);

    if (options.length > 1 && enabled) {
      return ListItem<String>.options(
        title: Text(appLocalizations.vpnRecoveryTargetPeer),
        subtitle: Text(targetPeerIp),
        options: options,
        value: targetPeerIp,
        textBuilder: (ip) => ip,
        onChanged: onSelected,
      );
    }

    return ListItem.input(
      title: Text(appLocalizations.vpnRecoveryTargetPeer),
      subtitle: Text(targetPeerIp),
      dialogTitle: appLocalizations.vpnRecoveryTargetPeer,
      value: targetPeerIp,
      onChanged: (value) {
        if (enabled && value != null && value.trim().isNotEmpty) {
          onSelected(value.trim());
        }
      },
    );
  }
}
