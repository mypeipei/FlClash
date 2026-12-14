import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/models/ipv6_environment.dart';
import 'package:fl_clash/models/tailscale.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/vpn_recovery.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/config/vpn_recovery.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'card.dart';

class TailscaleStatusCard extends ConsumerWidget {
  const TailscaleStatusCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final density = DashboardDensityScope.of(context);
    final mobile = !density.isDesktop;
    final appLocalizations = context.appLocalizations;
    final colorScheme = context.colorScheme;
    final state = ref.watch(vpnRecoveryProvider);
    final notifier = ref.read(vpnRecoveryProvider.notifier);
    final currentStack = ref.watch(
      patchClashConfigProvider.select((cfg) => cfg.tun.stack),
    );

    final statusLabel = state.identityConflict
        ? appLocalizations.vpnRecoveryIdentityConflict
        : state.needsAuthorization
        ? (state.authState == TailscaleAuthState.authorizing
              ? appLocalizations.vpnRecoveryAuthorizing
              : appLocalizations.vpnRecoveryAuthRequired)
        : _linkStateLabel(appLocalizations, state.linkState);
    final statusColor = _statusColor(colorScheme, state);
    final peerLabel = state.targetPeerIp.isEmpty
        ? appLocalizations.vpnRecoveryPeerAuto
        : state.targetPeerIp;
    final detailParts = <String>[
      peerLabel,
      currentStack.name,
      if (state.ipv6Env.status != Ipv6EnvironmentStatus.unknown)
        _ipv6EnvLabel(appLocalizations, state.ipv6Env.status),
      if (state.latencyMs case final ms?) '${ms.toStringAsFixed(1)} ms',
      if (state.endpoint.isNotEmpty)
        state.endpoint
      else if (state.derpRegionCode.isNotEmpty)
        'DERP:${state.derpRegionCode}',
    ];
    final detailLine = state.needsAuthorization
        ? (state.authFeedback ?? appLocalizations.vpnRecoveryAuthPrompt)
        : detailParts.join(' · ');
    final phaseText = state.needsAuthorization
        ? null
        : _phaseText(appLocalizations, state);

    return DashboardCard(
      semanticLabel: appLocalizations.vpnRecoveryPanel,
      onTap: () => unawaited(
        Navigator.of(
          context,
        ).push(PagedSheetRoute(builder: (_) => const VpnRecoveryView())),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: mobile ? MainAxisSize.min : MainAxisSize.max,
        children: [
          DashboardCardHeader(
            glyph: AppGlyphs.wifi,
            title: appLocalizations.vpnRecoveryPanel,
            trailing: [
              if (state.isBusy || state.isPollingAuth)
                const RepaintBoundary(child: ActivityIndicator(size: 18)),
              if (state.needsAuthorization) ...[
                DashboardIconButton(
                  glyph: AppGlyphs.openExternal,
                  tooltip: appLocalizations.vpnRecoveryOpenBrowser,
                  onPressed: state.authUrl.isNotEmpty
                      ? () => unawaited(notifier.openAuthUrl())
                      : null,
                ),
                DashboardIconButton(
                  glyph: AppGlyphs.copy,
                  tooltip: appLocalizations.vpnRecoveryCopyAuthLink,
                  onPressed: state.authUrl.isNotEmpty
                      ? () => _copyAuthLink(appLocalizations, state.authUrl)
                      : null,
                ),
                DashboardIconButton(
                  glyph: AppGlyphs.refresh,
                  tooltip: appLocalizations.vpnRecoveryCheckNow,
                  onPressed: () => unawaited(notifier.recheckAuthAndStatus()),
                ),
              ],
            ],
          ),
          SizedBox(height: mobile ? 10 : 6),
          Text(
            statusLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTextStyle.title3
                .of(context, emphasized: true)
                .copyWith(color: statusColor),
          ),
          SizedBox(height: mobile ? 6 : 2),
          Text(
            detailLine,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTextStyle.footnote
                .of(context)
                .copyWith(color: colorScheme.onSurfaceVariant),
          ),
          if (phaseText != null) ...[
            const SizedBox(height: 4),
            Text(
              phaseText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTextStyle.caption1
                  .of(context)
                  .copyWith(color: colorScheme.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );
  }

  void _copyAuthLink(AppLocalizations l, String url) {
    unawaited(Clipboard.setData(ClipboardData(text: url)));
    dialogs.showBanner(l.vpnRecoveryAuthLinkCopied, level: BannerLevel.info);
  }

  Color _statusColor(ColorScheme colorScheme, VpnRecoveryState state) {
    if (state.identityConflict) {
      return colorScheme.error;
    }
    if (state.needsAuthorization) {
      return colorScheme.warning;
    }
    return switch (state.linkState) {
      TailscaleLinkState.directStable ||
      TailscaleLinkState.ipv4Direct => colorScheme.success,
      TailscaleLinkState.directCandidate ||
      TailscaleLinkState.derp ||
      TailscaleLinkState.probeTimeout => colorScheme.warning,
      TailscaleLinkState.coreNotReady ||
      TailscaleLinkState.offline ||
      TailscaleLinkState.unknown => colorScheme.onSurfaceVariant,
    };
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

  String? _phaseText(AppLocalizations l, VpnRecoveryState state) =>
      switch (state.phase) {
        VpnRecoveryPhase.idle => state.stopReason,
        VpnRecoveryPhase.probing => 'Probing...',
        VpnRecoveryPhase.waitingCoreReady => 'Waiting for VPN/Core ready...',
        VpnRecoveryPhase.waitingHolePunch => 'Waiting for hole punch...',
        VpnRecoveryPhase.confirmingStability =>
          'Confirming stability (${state.consecutiveDirectHits}/3 + 30s)...',
        VpnRecoveryPhase.restartingVpn =>
          'Restarting VPN (${state.restartRound}/${state.maxRestartRounds})...',
        VpnRecoveryPhase.rotatingStack => 'Trying fallback TUN stack...',
        VpnRecoveryPhase.directConfirmed => state.stopReason,
        VpnRecoveryPhase.identityConflict => state.identityConflictReason,
        VpnRecoveryPhase.cancelled => 'Cancelled',
        VpnRecoveryPhase.failedCooldown =>
          state.stopReason ?? 'Stopped (60s cooldown)',
      };
}
