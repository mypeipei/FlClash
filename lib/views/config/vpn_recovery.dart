import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/models/ipv6_environment.dart';
import 'package:fl_clash/models/tailscale.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:fl_clash/providers/vpn_recovery.dart';
import 'package:fl_clash/views/config/network.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/services.dart';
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
    final currentStack = ref.watch(
      patchClashConfigProvider.select((cfg) => cfg.tun.stack),
    );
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
          if (state.needsAuthorization ||
              state.authUrl.isNotEmpty ||
              state.authFeedback != null)
            generateSection(
              title: state.authState == TailscaleAuthState.authorizing
                  ? appLocalizations.vpnRecoveryAuthorizing
                  : appLocalizations.vpnRecoveryAuthRequired,
              items: [
                ListItem(
                  title: Text(
                    state.authFeedback ??
                        appLocalizations.vpnRecoveryAuthPrompt,
                  ),
                  subtitle: state.backendState.isNotEmpty
                      ? Text(state.backendState)
                      : null,
                  trailing: state.isPollingAuth
                      ? const RepaintBoundary(
                          child: ActivityIndicator(size: 24),
                        )
                      : null,
                ),
                ListItem(
                  title: Text(appLocalizations.vpnRecoveryOpenBrowser),
                  onTap: state.authUrl.isNotEmpty
                      ? () => unawaited(notifier.openAuthUrl())
                      : null,
                ),
                ListItem(
                  title: Text(appLocalizations.vpnRecoveryCopyAuthLink),
                  onTap: state.authUrl.isNotEmpty
                      ? () => _copyAuthLink(appLocalizations, state.authUrl)
                      : null,
                ),
                ListItem(
                  title: Text(appLocalizations.vpnRecoveryCheckNow),
                  onTap: !state.isBusy
                      ? () => unawaited(notifier.recheckAuthAndStatus())
                      : null,
                ),
              ],
            ),
          generateSection(
            title: appLocalizations.vpnRecoveryIpv6EnvTitle,
            items: [
              ListItem(
                title: Text(
                  _ipv6EnvLabel(appLocalizations, state.ipv6Env.status),
                ),
                subtitle: Text(_ipv6EnvDetail(appLocalizations, state.ipv6Env)),
                trailing: state.isCheckingIpv6
                    ? const RepaintBoundary(child: ActivityIndicator(size: 24))
                    : null,
              ),
              if (state.ipv6Env.status.isConfirmedUnavailable) ...[
                ListItem(
                  title: Text(appLocalizations.vpnRecoveryIpv6FallbackHint),
                  subtitle: Text(
                    system.isWindows
                        ? appLocalizations.vpnRecoveryIpv6GuideWindows
                        : system.isMacOS
                        ? appLocalizations.vpnRecoveryIpv6GuideMacOS
                        : system.isLinux
                        ? appLocalizations.vpnRecoveryIpv6GuideLinux
                        : appLocalizations.vpnRecoveryIpv6GuideAndroid,
                  ),
                ),
              ],
              ListItem(
                title: Text(appLocalizations.vpnRecoveryIpv6Refresh),
                onTap: !state.isCheckingIpv6
                    ? () =>
                          unawaited(notifier.checkIpv6Environment(force: true))
                    : null,
              ),
            ],
          ),
          generateSection(
            title: appLocalizations.vpnRecoveryStatus,
            items: [
              ListItem(
                title: Text(_linkStateLabel(appLocalizations, state.linkState)),
                subtitle: Text(
                  _endpointSummary(appLocalizations, state, currentStack.name),
                ),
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
                subtitle: Text(_phaseSummary(appLocalizations, state)),
                onTap: state.isBusy
                    ? notifier.cancelRecovery
                    : (canOperate && !state.isInCooldown)
                    ? () => unawaited(notifier.startSmartRecovery())
                    : null,
              ),
              if (system.isAndroid) ...const [
                VpnRestartItem(rounds: 1),
                VpnRestartItem(rounds: 2),
              ],
            ],
          ),
          generateSection(
            items: [
              ListItem.toggle(
                title: Text(appLocalizations.vpnRecoveryAutoOnVpnStart),
                subtitle: Text(appLocalizations.vpnRecoveryAutoOnVpnStartDesc),
                value: state.autoRecoverOnVpnStart,
                onChanged: (value) =>
                    unawaited(notifier.setAutoRecoverOnVpnStart(value)),
              ),
              ListItem.toggle(
                title: Text(appLocalizations.vpnRecoveryAllowStackRotation),
                subtitle: Text(
                  appLocalizations.vpnRecoveryAllowStackRotationDesc,
                ),
                value: state.allowStackRotation,
                onChanged: state.isBusy
                    ? null
                    : (value) =>
                          unawaited(notifier.setAllowStackRotation(value)),
              ),
            ],
          ),
          if (state.logs.isNotEmpty)
            generateSection(
              title: appLocalizations.vpnRecoveryLogs,
              items: [
                ListItem(
                  title: Text(appLocalizations.vpnRecoveryCopyLogs),
                  onTap: () => _copyLogs(appLocalizations, state.fullLogText),
                ),
                for (final entry in state.logs.reversed)
                  ListItem(title: Text(entry)),
              ],
            ),
        ],
      ),
    );
  }

  void _copyLogs(AppLocalizations l, String text) {
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    dialogs.showBanner(l.vpnRecoveryLogsCopied, level: BannerLevel.info);
  }

  void _copyAuthLink(AppLocalizations l, String url) {
    unawaited(Clipboard.setData(ClipboardData(text: url)));
    dialogs.showBanner(l.vpnRecoveryAuthLinkCopied, level: BannerLevel.info);
  }

  String _ipv6EnvLabel(AppLocalizations l, Ipv6EnvironmentStatus status) =>
      switch (status) {
        Ipv6EnvironmentStatus.available => l.vpnRecoveryIpv6Available,
        Ipv6EnvironmentStatus.ipv6Disabled => l.vpnRecoveryIpv6Disabled,
        Ipv6EnvironmentStatus.noPublicAddress => l.vpnRecoveryIpv6NoPublic,
        Ipv6EnvironmentStatus.noDefaultRoute => l.vpnRecoveryIpv6NoRoute,
        Ipv6EnvironmentStatus.udpUnreachable => l.vpnRecoveryIpv6UdpFailed,
        Ipv6EnvironmentStatus.timeout => l.vpnRecoveryIpv6Timeout,
        Ipv6EnvironmentStatus.unknown => l.vpnRecoveryIpv6Unknown,
      };

  String _ipv6EnvDetail(AppLocalizations l, Ipv6EnvironmentResult env) {
    final parts = <String>[
      if (env.physicalInterfaces.isNotEmpty)
        env.physicalInterfaces.take(2).join(', '),
      if (env.publicAddresses.isNotEmpty) env.publicAddresses.first,
      if (env.latencyMs case final ms?) '${ms.toStringAsFixed(1)} ms',
      if (env.publicAddresses.isEmpty && env.detail.isNotEmpty) env.detail,
    ];
    return parts.isEmpty ? l.vpnRecoveryIpv6Unknown : parts.join(' · ');
  }

  String _linkStateLabel(AppLocalizations l, TailscaleLinkState linkState) =>
      switch (linkState) {
        TailscaleLinkState.directStable => l.vpnRecoveryStateDirectStable,
        TailscaleLinkState.directCandidate => l.vpnRecoveryStateDirectCandidate,
        TailscaleLinkState.ipv4Direct => l.vpnRecoveryStateIpv4Direct,
        TailscaleLinkState.derp => l.vpnRecoveryStateDerp,
        TailscaleLinkState.probeTimeout => l.vpnRecoveryStateProbeTimeout,
        TailscaleLinkState.coreNotReady => l.vpnRecoveryStateCoreNotReady,
        TailscaleLinkState.offline => l.vpnRecoveryStateOffline,
        TailscaleLinkState.unknown => l.vpnRecoveryStateUnknown,
      };

  String _endpointSummary(
    AppLocalizations l,
    VpnRecoveryState state,
    String stackName,
  ) {
    final peerLabel = state.targetPeerIp.isEmpty
        ? l.vpnRecoveryPeerAuto
        : state.targetPeerIp;
    final parts = <String>[peerLabel, stackName];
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

  String _phaseSummary(AppLocalizations l, VpnRecoveryState state) =>
      switch (state.phase) {
        VpnRecoveryPhase.idle =>
          state.stopReason ??
              (state.targetPeerIp.isEmpty
                  ? l.vpnRecoveryPeerAuto
                  : state.targetPeerIp),
        VpnRecoveryPhase.probing => 'Probing...',
        VpnRecoveryPhase.waitingCoreReady => 'Waiting for VPN/Core ready...',
        VpnRecoveryPhase.waitingHolePunch => 'Waiting for hole punch...',
        VpnRecoveryPhase.confirmingStability =>
          'Confirming stability (${state.consecutiveDirectHits}/3 + 30s)...',
        VpnRecoveryPhase.restartingVpn =>
          'Restarting VPN (${state.restartRound}/${state.maxRestartRounds})...',
        VpnRecoveryPhase.rotatingStack => 'Trying fallback TUN stack...',
        VpnRecoveryPhase.directConfirmed =>
          state.stopReason ?? 'IPv6 Direct confirmed',
        VpnRecoveryPhase.identityConflict =>
          state.stopReason ?? 'Halted: identity conflict',
        VpnRecoveryPhase.cancelled => 'Cancelled',
        VpnRecoveryPhase.failedCooldown =>
          state.stopReason ?? 'Stopped (60s cooldown)',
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
      if (targetPeerIp.isNotEmpty) targetPeerIp,
      ...peers,
    }.toList(growable: false);
    final subtitle = targetPeerIp.isEmpty
        ? appLocalizations.vpnRecoveryPeerAuto
        : targetPeerIp;

    if (options.length > 1 && enabled) {
      return ListItem<String>.options(
        title: Text(appLocalizations.vpnRecoveryTargetPeer),
        subtitle: Text(subtitle),
        options: options,
        value: targetPeerIp.isNotEmpty ? targetPeerIp : options.first,
        textBuilder: (ip) => ip,
        onChanged: onSelected,
      );
    }

    return ListItem.input(
      title: Text(appLocalizations.vpnRecoveryTargetPeer),
      subtitle: Text(subtitle),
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
