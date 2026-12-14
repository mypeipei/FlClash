import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/ipv6_environment.dart';
import 'package:fl_clash/models/tailscale.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/vpn_recovery_adapter.dart';
import 'package:flutter/foundation.dart' show immutable, visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

typedef AuthUrlLauncher = Future<bool> Function(Uri uri);

Future<bool> _defaultOpenAuthUrl(Uri uri) {
  return launchUrl(uri, mode: LaunchMode.externalApplication);
}

final tailscaleAuthUrlLauncherProvider = Provider<AuthUrlLauncher>(
  (_) => _defaultOpenAuthUrl,
);

const _savedPeerPrefKey = 'tailscale_direct_last_peer_ip';
const _savedStackPrefKey = 'tailscale_direct_last_success_stack';
const _savedAutoRecoverPrefKey = 'tailscale_direct_auto_recover_on_start';
const _savedAllowStackRotationPrefKey = 'tailscale_direct_allow_stack_rotation';
const _maxRecoveryLogEntries = 100;

enum TailscaleLinkState {
  unknown,
  coreNotReady,
  offline,
  probeTimeout,
  derp,
  ipv4Direct,
  directCandidate,
  directStable,
}

enum VpnRecoveryPhase {
  idle,
  probing,
  waitingCoreReady,
  waitingHolePunch,
  confirmingStability,
  restartingVpn,
  rotatingStack,
  directConfirmed,
  identityConflict,
  cancelled,
  failedCooldown,
}

@immutable
class VpnRecoveryConfig {
  final Duration holePunchWait;
  final Duration postRestartHolePunchWait;
  final Duration holePunchPollInterval;
  final Duration coreReadyTimeout;
  final Duration coreReadyPollInterval;
  final int stabilityRequiredCount;
  final Duration stabilityProbeInterval;
  final Duration stabilityObserveDuration;
  final Duration stabilityObserveCheckInterval;
  final Duration stackSyncDelay;
  final int maxSameStackRestarts;
  final Duration cooldownDuration;
  final Duration authPollInterval;
  final Duration authPollTimeout;
  final Duration ipv6DebounceDuration;
  final int ipv6CheckTimeoutMs;
  final List<TunStack> stackRotationOrder;

  const VpnRecoveryConfig({
    this.holePunchWait = const Duration(seconds: 30),
    this.postRestartHolePunchWait = const Duration(seconds: 45),
    this.holePunchPollInterval = const Duration(seconds: 5),
    this.coreReadyTimeout = const Duration(seconds: 15),
    this.coreReadyPollInterval = const Duration(seconds: 1),
    this.stabilityRequiredCount = 3,
    this.stabilityProbeInterval = const Duration(seconds: 2),
    this.stabilityObserveDuration = const Duration(seconds: 30),
    this.stabilityObserveCheckInterval = const Duration(seconds: 10),
    this.stackSyncDelay = const Duration(milliseconds: 300),
    this.maxSameStackRestarts = 1,
    this.cooldownDuration = const Duration(seconds: 60),
    this.authPollInterval = const Duration(seconds: 3),
    this.authPollTimeout = const Duration(seconds: 120),
    this.ipv6DebounceDuration = const Duration(seconds: 2),
    this.ipv6CheckTimeoutMs = 3000,
    this.stackRotationOrder = const [
      TunStack.system,
      TunStack.mips,
      TunStack.mixed,
    ],
  });
}

@immutable
class VpnRecoveryState {
  final VpnRecoveryPhase phase;
  final TailscaleLinkState linkState;
  final Ipv6EnvironmentResult ipv6Env;
  final bool isCheckingIpv6;
  final TailscaleAuthState authState;
  final String authUrl;
  final String backendState;
  final bool browserOpenedForAuth;
  final bool isPollingAuth;
  final String? authFeedback;
  final String targetPeerIp;
  final String proxyName;
  final String endpoint;
  final String derpRegionCode;
  final int derpRegionId;
  final double? latencyMs;
  final int consecutiveDirectHits;
  final int restartRound;
  final int maxRestartRounds;
  final bool autoRecoverOnVpnStart;
  final bool allowStackRotation;
  final TunStack? lastSuccessfulStack;
  final String? stopReason;
  final bool identityConflict;
  final String? identityConflictReason;
  final List<String> selfIps;
  final List<TailscalePeerSnapshot> peers;
  final List<String> logs;
  final DateTime? cooldownUntil;

  const VpnRecoveryState({
    this.phase = VpnRecoveryPhase.idle,
    this.linkState = TailscaleLinkState.unknown,
    this.ipv6Env = const Ipv6EnvironmentResult(),
    this.isCheckingIpv6 = false,
    this.authState = TailscaleAuthState.unknown,
    this.authUrl = '',
    this.backendState = '',
    this.browserOpenedForAuth = false,
    this.isPollingAuth = false,
    this.authFeedback,
    this.targetPeerIp = '',
    this.proxyName = '',
    this.endpoint = '',
    this.derpRegionCode = '',
    this.derpRegionId = 0,
    this.latencyMs,
    this.consecutiveDirectHits = 0,
    this.restartRound = 0,
    this.maxRestartRounds = 1,
    this.autoRecoverOnVpnStart = true,
    this.allowStackRotation = true,
    this.lastSuccessfulStack,
    this.stopReason,
    this.identityConflict = false,
    this.identityConflictReason,
    this.selfIps = const [],
    this.peers = const [],
    this.logs = const [],
    this.cooldownUntil,
  });

  bool get isBusy => switch (phase) {
    VpnRecoveryPhase.probing ||
    VpnRecoveryPhase.waitingCoreReady ||
    VpnRecoveryPhase.waitingHolePunch ||
    VpnRecoveryPhase.confirmingStability ||
    VpnRecoveryPhase.restartingVpn ||
    VpnRecoveryPhase.rotatingStack => true,
    _ => false,
  };

  bool get needsAuthorization =>
      authState == TailscaleAuthState.needsLogin ||
      authState == TailscaleAuthState.authorizing;

  bool get isInCooldown {
    final until = cooldownUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  String get fullLogText => logs.join('\n');

  VpnRecoveryState copyWith({
    VpnRecoveryPhase? phase,
    TailscaleLinkState? linkState,
    Ipv6EnvironmentResult? ipv6Env,
    bool? isCheckingIpv6,
    TailscaleAuthState? authState,
    String? authUrl,
    String? backendState,
    bool? browserOpenedForAuth,
    bool? isPollingAuth,
    String? authFeedback,
    bool clearAuthFeedback = false,
    String? targetPeerIp,
    String? proxyName,
    String? endpoint,
    String? derpRegionCode,
    int? derpRegionId,
    double? latencyMs,
    bool clearLatency = false,
    int? consecutiveDirectHits,
    int? restartRound,
    int? maxRestartRounds,
    bool? autoRecoverOnVpnStart,
    bool? allowStackRotation,
    TunStack? lastSuccessfulStack,
    String? stopReason,
    bool clearStopReason = false,
    bool? identityConflict,
    String? identityConflictReason,
    bool clearIdentityConflictReason = false,
    List<String>? selfIps,
    List<TailscalePeerSnapshot>? peers,
    List<String>? logs,
    DateTime? cooldownUntil,
    bool clearCooldown = false,
  }) {
    return VpnRecoveryState(
      phase: phase ?? this.phase,
      linkState: linkState ?? this.linkState,
      ipv6Env: ipv6Env ?? this.ipv6Env,
      isCheckingIpv6: isCheckingIpv6 ?? this.isCheckingIpv6,
      authState: authState ?? this.authState,
      authUrl: authUrl ?? this.authUrl,
      backendState: backendState ?? this.backendState,
      browserOpenedForAuth: browserOpenedForAuth ?? this.browserOpenedForAuth,
      isPollingAuth: isPollingAuth ?? this.isPollingAuth,
      authFeedback: clearAuthFeedback
          ? null
          : (authFeedback ?? this.authFeedback),
      targetPeerIp: targetPeerIp ?? this.targetPeerIp,
      proxyName: proxyName ?? this.proxyName,
      endpoint: endpoint ?? this.endpoint,
      derpRegionCode: derpRegionCode ?? this.derpRegionCode,
      derpRegionId: derpRegionId ?? this.derpRegionId,
      latencyMs: clearLatency ? null : (latencyMs ?? this.latencyMs),
      consecutiveDirectHits:
          consecutiveDirectHits ?? this.consecutiveDirectHits,
      restartRound: restartRound ?? this.restartRound,
      maxRestartRounds: maxRestartRounds ?? this.maxRestartRounds,
      autoRecoverOnVpnStart:
          autoRecoverOnVpnStart ?? this.autoRecoverOnVpnStart,
      allowStackRotation: allowStackRotation ?? this.allowStackRotation,
      lastSuccessfulStack: lastSuccessfulStack ?? this.lastSuccessfulStack,
      stopReason: clearStopReason ? null : (stopReason ?? this.stopReason),
      identityConflict: identityConflict ?? this.identityConflict,
      identityConflictReason: clearIdentityConflictReason
          ? null
          : (identityConflictReason ?? this.identityConflictReason),
      selfIps: selfIps ?? this.selfIps,
      peers: peers ?? this.peers,
      logs: logs ?? this.logs,
      cooldownUntil: clearCooldown
          ? null
          : (cooldownUntil ?? this.cooldownUntil),
    );
  }
}

final vpnRecoveryConfigProvider = Provider<VpnRecoveryConfig>(
  (_) => const VpnRecoveryConfig(),
);

class VpnRecoveryNotifier extends Notifier<VpnRecoveryState> {
  var _operationId = 0;
  var _authPollId = 0;
  var _ipv6CheckId = 0;
  var _busy = false;
  var _ipv6Checking = false;
  var _loadedPrefs = false;
  DateTime? _lastIpv6CheckedAt;
  String? _lastOpenedAuthUrl;

  VpnRecoveryConfig get _config => ref.read(vpnRecoveryConfigProvider);

  TunStack get _currentStack => ref.read(patchClashConfigProvider).tun.stack;

  TailscaleRecoveryPlatformAdapter get _adapter =>
      ref.read(tailscaleRecoveryAdapterProvider);

  @override
  VpnRecoveryState build() {
    return VpnRecoveryState(maxRestartRounds: _config.maxSameStackRestarts);
  }

  Future<void> loadSavedPeer() async {
    if (_loadedPrefs) {
      return;
    }
    _loadedPrefs = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedPeer = prefs.getString(_savedPeerPrefKey)?.trim();
      final savedStackName = prefs.getString(_savedStackPrefKey)?.trim();
      final savedAutoRecover = prefs.getBool(_savedAutoRecoverPrefKey);
      final savedAllowRotation = prefs.getBool(_savedAllowStackRotationPrefKey);
      TunStack? savedStack;
      if (savedStackName != null && savedStackName.isNotEmpty) {
        for (final stack in TunStack.values) {
          if (stack.name == savedStackName) {
            savedStack = stack;
            break;
          }
        }
      }
      if (ref.mounted) {
        state = state.copyWith(
          targetPeerIp: (savedPeer != null && savedPeer.isNotEmpty)
              ? savedPeer
              : state.targetPeerIp,
          lastSuccessfulStack: savedStack,
          autoRecoverOnVpnStart: savedAutoRecover ?? true,
          allowStackRotation: savedAllowRotation ?? true,
        );
      }
    } catch (_) {}
  }

  Future<void> _saveLastSuccess(String ip, TunStack stack) async {
    final trimmed = ip.trim();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (trimmed.isNotEmpty) {
        await prefs.setString(_savedPeerPrefKey, trimmed);
      }
      await prefs.setString(_savedStackPrefKey, stack.name);
    } catch (_) {}
  }

  void selectPeer(String peerIp) {
    final trimmed = peerIp.trim();
    if (trimmed.isEmpty || _busy) {
      return;
    }
    if (state.selfIps.contains(trimmed)) {
      _recordLog(
        'Ignored self IP selection: $trimmed',
        level: LogLevel.warning,
      );
      return;
    }
    state = state.copyWith(targetPeerIp: trimmed);
    _recordLog('Selected target peer: $trimmed');
  }

  Future<void> setAllowStackRotation(bool enabled) async {
    if (_busy) {
      return;
    }
    state = state.copyWith(allowStackRotation: enabled);
    _recordLog('Allow stack rotation set to $enabled');
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_savedAllowStackRotationPrefKey, enabled);
    } catch (_) {}
  }

  Future<void> setAutoRecoverOnVpnStart(bool enabled) async {
    state = state.copyWith(autoRecoverOnVpnStart: enabled);
    _recordLog('Auto-recover on VPN start set to $enabled');
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_savedAutoRecoverPrefKey, enabled);
    } catch (_) {}
  }

  @visibleForTesting
  Future<Ipv6EnvironmentResult> fetchIpv6Environment() {
    return ref
        .read(coreHandlerProvider)
        .checkIpv6Environment(timeoutMs: _config.ipv6CheckTimeoutMs);
  }

  void cancelIpv6Check() {
    _ipv6CheckId++;
    if (state.isCheckingIpv6) {
      state = state.copyWith(isCheckingIpv6: false);
    }
  }

  Future<Ipv6EnvironmentResult> checkIpv6Environment({
    bool force = false,
  }) async {
    final now = DateTime.now();
    if (!force &&
        _lastIpv6CheckedAt != null &&
        now.difference(_lastIpv6CheckedAt!) < _config.ipv6DebounceDuration &&
        state.ipv6Env.status != Ipv6EnvironmentStatus.unknown) {
      return state.ipv6Env;
    }
    if (_ipv6Checking && !force) {
      return state.ipv6Env;
    }
    final checkId = ++_ipv6CheckId;
    _ipv6Checking = true;
    state = state.copyWith(isCheckingIpv6: true);
    try {
      final result = await fetchIpv6Environment();
      if (!ref.mounted || _ipv6CheckId != checkId) {
        return state.ipv6Env;
      }
      _lastIpv6CheckedAt = DateTime.now();
      state = state.copyWith(ipv6Env: result, isCheckingIpv6: false);
      _recordLog(
        'IPv6 env check -> ${result.status.name} '
        '(public=${result.hasPublicIpv6}, route=${result.hasDefaultRoute}, '
        'udp=${result.udpReachable})',
      );
      return result;
    } on TimeoutException {
      if (!ref.mounted || _ipv6CheckId != checkId) {
        return state.ipv6Env;
      }
      final result = Ipv6EnvironmentResult(
        status: Ipv6EnvironmentStatus.timeout,
        detail: 'IPv6 environment probe timed out',
        checkedAt: DateTime.now(),
      );
      _lastIpv6CheckedAt = result.checkedAt;
      state = state.copyWith(ipv6Env: result, isCheckingIpv6: false);
      _recordLog('IPv6 env check -> timeout', level: LogLevel.warning);
      return result;
    } catch (error) {
      if (!ref.mounted || _ipv6CheckId != checkId) {
        return state.ipv6Env;
      }
      final result = Ipv6EnvironmentResult(
        status: Ipv6EnvironmentStatus.unknown,
        detail: compactError(error),
        checkedAt: DateTime.now(),
      );
      state = state.copyWith(ipv6Env: result, isCheckingIpv6: false);
      _recordLog(
        'IPv6 env check -> unknown (${compactError(error)})',
        level: LogLevel.warning,
      );
      return result;
    } finally {
      if (_ipv6CheckId == checkId) {
        _ipv6Checking = false;
      }
    }
  }

  Future<void> onNetworkChanged() async {
    if (!ref.mounted || !_adapter.isTunnelActive(ref)) {
      return;
    }
    await checkIpv6Environment();
    if (ref.mounted && !_busy && _adapter.isTunnelActive(ref)) {
      await probeOnce();
    }
  }

  Future<void> onAppResumed() async {
    if (!ref.mounted || !_adapter.isTunnelActive(ref)) {
      return;
    }
    await checkIpv6Environment();
  }

  void cancelRecovery() {
    cancelAuthPolling();
    cancelIpv6Check();
    if (!_busy) {
      return;
    }
    _operationId++;
    _recordLog(
      'Recovery cancelled by user (stack=${_currentStack.name})',
      level: LogLevel.warning,
    );
    state = state.copyWith(
      phase: VpnRecoveryPhase.cancelled,
      stopReason: 'cancelled by user',
    );
  }

  void onVpnStopped() {
    final hadWork = _busy || state.isPollingAuth || state.isCheckingIpv6;
    _operationId++;
    _authPollId++;
    _ipv6CheckId++;
    _ipv6Checking = false;
    if (hadWork) {
      _recordLog(
        'VPN stopped: cancelled active recovery and auth polling',
        level: LogLevel.warning,
      );
    }
    if (hadWork ||
        state.linkState != TailscaleLinkState.offline ||
        state.isPollingAuth ||
        state.isCheckingIpv6) {
      state = state.copyWith(
        phase: VpnRecoveryPhase.idle,
        linkState: TailscaleLinkState.offline,
        isPollingAuth: false,
        isCheckingIpv6: false,
        endpoint: '',
        derpRegionCode: '',
        derpRegionId: 0,
        clearLatency: true,
        stopReason: hadWork ? 'VPN stopped' : state.stopReason,
      );
    }
  }

  void _recordLog(String message, {LogLevel level = LogLevel.info}) {
    commonPrint.log('[IPv6 Direct] $message', logLevel: level);
    if (!ref.mounted) {
      return;
    }
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    final entry = '[$hh:$mm:$ss] $message';
    final next = [...state.logs, entry];
    if (next.length > _maxRecoveryLogEntries) {
      next.removeRange(0, next.length - _maxRecoveryLogEntries);
    }
    state = state.copyWith(logs: List.unmodifiable(next));
  }

  bool _isCancelled(int opId) => !ref.mounted || _operationId != opId;

  Future<bool> _delay(Duration duration, int opId) async {
    if (duration <= Duration.zero) {
      return !_isCancelled(opId);
    }
    await Future<void>.delayed(duration);
    return !_isCancelled(opId);
  }

  @visibleForTesting
  Future<TailscaleStatusResult> fetchStatus() {
    return ref.read(coreHandlerProvider).getTailscaleStatus();
  }

  @visibleForTesting
  Future<TailscalePingResult> pingPeer(String targetIp, {String? proxyName}) {
    return ref
        .read(coreHandlerProvider)
        .pingTailscalePeer(targetIp: targetIp, proxyName: proxyName);
  }

  String _resolveTargetPeer(TailscaleStatusResult status) {
    final remotePeers = status.remotePeers;
    final current = state.targetPeerIp.trim();
    if (current.isNotEmpty && !status.isSelfIp(current)) {
      return current;
    }
    if (current.isNotEmpty && status.isSelfIp(current)) {
      _recordLog(
        'Excluded self IP $current as target peer; selecting remote peer',
        level: LogLevel.warning,
      );
    }
    for (final peer in remotePeers) {
      if (peer.online && peer.primaryIp.isNotEmpty) {
        state = state.copyWith(targetPeerIp: peer.primaryIp);
        _recordLog('Auto-selected online remote peer: ${peer.displayLabel}');
        return peer.primaryIp;
      }
    }
    if (remotePeers.isNotEmpty) {
      final fallback = remotePeers.first.primaryIp;
      state = state.copyWith(targetPeerIp: fallback);
      _recordLog(
        'Auto-selected remote peer: ${remotePeers.first.displayLabel}',
      );
      return fallback;
    }
    if (current.isNotEmpty && status.isSelfIp(current)) {
      state = state.copyWith(targetPeerIp: '');
    }
    return '';
  }

  Future<TailscaleLinkState> probeOnce() async {
    await loadSavedPeer();
    if (_busy || ref.read(setupActionProvider.notifier).isVpnRestartInFlight) {
      _recordLog(
        'Probe skipped: recovery or VPN restart is active',
        level: LogLevel.warning,
      );
      return state.linkState;
    }
    _busy = true;
    final opId = ++_operationId;
    state = state.copyWith(
      phase: VpnRecoveryPhase.probing,
      consecutiveDirectHits: 0,
      clearStopReason: true,
    );
    _recordLog('Manual status check started (stack=${_currentStack.name})');
    try {
      final result = await _probeSingleSample(opId);
      if (_isCancelled(opId) || state.identityConflict) {
        return state.linkState;
      }
      if (result == TailscaleLinkState.directCandidate) {
        final confirmed = await _confirmStableDirect(
          opId,
          reason: 'manual check confirmed stable IPv6 Direct',
        );
        if (_isCancelled(opId) || state.identityConflict) {
          return state.linkState;
        }
        if (confirmed) {
          return TailscaleLinkState.directStable;
        }
        if (state.linkState == TailscaleLinkState.directCandidate) {
          state = state.copyWith(linkState: TailscaleLinkState.derp);
        }
      }
      state = state.copyWith(phase: VpnRecoveryPhase.idle);
      return state.linkState;
    } finally {
      _busy = false;
    }
  }

  void _applyStatusSnapshot(TailscaleStatusResult status) {
    final nextAuthState = status.effectiveAuthState;
    final resolvedAuthState =
        nextAuthState == TailscaleAuthState.needsLogin &&
            state.browserOpenedForAuth &&
            state.isPollingAuth
        ? TailscaleAuthState.authorizing
        : nextAuthState;
    final authorized = resolvedAuthState == TailscaleAuthState.authorized;
    if (authorized) {
      _lastOpenedAuthUrl = null;
    }
    state = state.copyWith(
      proxyName: status.proxyName,
      backendState: status.backendState,
      authState: resolvedAuthState,
      authUrl: authorized ? '' : status.authUrl.trim(),
      browserOpenedForAuth: authorized ? false : state.browserOpenedForAuth,
      isPollingAuth: authorized ? false : state.isPollingAuth,
      clearAuthFeedback: authorized,
      selfIps: status.selfIps,
      peers: status.remotePeers,
      identityConflict: status.identityConflict,
      identityConflictReason: status.identityConflictReason.isEmpty
          ? null
          : status.identityConflictReason,
      clearIdentityConflictReason: status.identityConflictReason.isEmpty,
    );
  }

  void cancelAuthPolling() {
    _authPollId++;
    if (state.isPollingAuth) {
      state = state.copyWith(isPollingAuth: false);
    }
  }

  Future<bool> openAuthUrl() async {
    final rawUrl = state.authUrl.trim();
    if (rawUrl.isEmpty) {
      const msg = 'Authorization link is empty; please re-check status';
      _recordLog('Auth open skipped: $msg', level: LogLevel.warning);
      state = state.copyWith(authFeedback: msg);
      return false;
    }
    final uri = Uri.tryParse(rawUrl);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      const msg = 'Authorization link is invalid';
      _recordLog('Auth open skipped: $msg ($rawUrl)', level: LogLevel.warning);
      state = state.copyWith(authFeedback: msg);
      return false;
    }
    if (state.browserOpenedForAuth &&
        _lastOpenedAuthUrl == rawUrl &&
        state.isPollingAuth) {
      _recordLog('Browser already opened for current authorization link');
      return true;
    }

    bool launched = false;
    try {
      launched = await ref.read(tailscaleAuthUrlLauncherProvider)(uri);
    } catch (error) {
      _recordLog(
        'Failed to open system browser: ${compactError(error)}',
        level: LogLevel.warning,
      );
      launched = false;
    }
    if (!ref.mounted) {
      return false;
    }
    if (!launched) {
      const msg =
          'No system browser available; copy the authorization link manually';
      _recordLog(msg, level: LogLevel.warning);
      state = state.copyWith(authFeedback: msg);
      return false;
    }

    _lastOpenedAuthUrl = rawUrl;
    state = state.copyWith(
      authState: TailscaleAuthState.authorizing,
      browserOpenedForAuth: true,
      clearAuthFeedback: true,
    );
    _recordLog('Opened Tailscale authorization URL in system browser');
    unawaited(_startBoundedAuthPolling());
    return true;
  }

  Future<void> _startBoundedAuthPolling() async {
    final pollId = ++_authPollId;
    final timeout = _config.authPollTimeout;
    final interval = _config.authPollInterval;
    var elapsed = Duration.zero;
    state = state.copyWith(isPollingAuth: true);
    _recordLog(
      'Started bounded authorization polling (timeout=${timeout.inSeconds}s)',
    );

    try {
      while (ref.mounted && _authPollId == pollId) {
        try {
          final status = await fetchStatus();
          if (!ref.mounted || _authPollId != pollId) {
            return;
          }
          _applyStatusSnapshot(status);
          if (status.identityConflict) {
            _recordLog(
              'Identity conflict during authorization polling '
              '(${status.identityConflictReason}); halting immediately',
              level: LogLevel.error,
            );
            state = state.copyWith(
              phase: VpnRecoveryPhase.identityConflict,
              linkState: TailscaleLinkState.offline,
              isPollingAuth: false,
              stopReason: 'identity conflict: ${status.identityConflictReason}',
            );
            return;
          }
          if (status.effectiveAuthState == TailscaleAuthState.authorized) {
            _recordLog(
              'Tailscale authorization completed; resuming status detection',
            );
            state = state.copyWith(
              isPollingAuth: false,
              browserOpenedForAuth: false,
              clearStopReason: true,
              clearAuthFeedback: true,
            );
            unawaited(probeOnce());
            return;
          }
        } catch (_) {}

        if (elapsed >= timeout) {
          const msg =
              'Authorization timed out; finish login and tap Re-check status';
          _recordLog(msg, level: LogLevel.warning);
          state = state.copyWith(isPollingAuth: false, authFeedback: msg);
          return;
        }
        final step = (timeout - elapsed) < interval
            ? (timeout - elapsed)
            : interval;
        await Future<void>.delayed(step);
        elapsed += step;
      }
    } finally {
      if (ref.mounted && _authPollId == pollId && state.isPollingAuth) {
        state = state.copyWith(isPollingAuth: false);
      }
    }
  }

  Future<TailscaleLinkState> recheckAuthAndStatus() async {
    cancelAuthPolling();
    return probeOnce();
  }

  Future<TailscaleLinkState> _probeSingleSample(int opId) async {
    if (!_adapter.isTunnelActive(ref)) {
      state = state.copyWith(
        linkState: TailscaleLinkState.offline,
        endpoint: '',
        derpRegionCode: '',
        derpRegionId: 0,
        clearLatency: true,
      );
      _recordLog('Probe -> Offline (VPN is stopped)', level: LogLevel.warning);
      return TailscaleLinkState.offline;
    }

    final TailscaleStatusResult status;
    try {
      status = await fetchStatus();
    } on TimeoutException {
      if (_isCancelled(opId)) {
        return state.linkState;
      }
      state = state.copyWith(
        linkState: TailscaleLinkState.probeTimeout,
        clearLatency: true,
      );
      _recordLog(
        'Probe -> Timeout (status query timed out)',
        level: LogLevel.warning,
      );
      return TailscaleLinkState.probeTimeout;
    } catch (error) {
      if (_isCancelled(opId)) {
        return state.linkState;
      }
      state = state.copyWith(
        linkState: TailscaleLinkState.coreNotReady,
        clearLatency: true,
      );
      _recordLog(
        'Probe -> Core not ready (${compactError(error)})',
        level: LogLevel.warning,
      );
      return TailscaleLinkState.coreNotReady;
    }

    if (_isCancelled(opId)) {
      return state.linkState;
    }

    _applyStatusSnapshot(status);

    if (status.identityConflict) {
      _recordLog(
        'Identity conflict detected (${status.identityConflictReason}); '
        'halting immediately without modifying NodeKey or StateDir',
        level: LogLevel.error,
      );
      state = state.copyWith(
        phase: VpnRecoveryPhase.identityConflict,
        linkState: TailscaleLinkState.offline,
        stopReason: 'identity conflict: ${status.identityConflictReason}',
      );
      return TailscaleLinkState.offline;
    }

    if (status.requiresAuthorization) {
      state = state.copyWith(
        linkState: TailscaleLinkState.offline,
        endpoint: '',
        derpRegionCode: '',
        derpRegionId: 0,
        clearLatency: true,
        stopReason: 'Tailscale authorization required',
      );
      _recordLog(
        'Probe -> Authorization required (backend=${status.backendState}, '
        'hasAuthUrl=${status.authUrl.isNotEmpty})',
        level: LogLevel.warning,
      );
      return TailscaleLinkState.offline;
    }

    if (!status.available ||
        !status.started ||
        status.backendState != 'Running') {
      state = state.copyWith(
        linkState: TailscaleLinkState.coreNotReady,
        endpoint: '',
        derpRegionCode: '',
        derpRegionId: 0,
        clearLatency: true,
      );
      _recordLog(
        'Probe -> Core not ready (available=${status.available}, '
        'started=${status.started}, backend=${status.backendState})',
        level: LogLevel.warning,
      );
      return TailscaleLinkState.coreNotReady;
    }

    final targetIp = _resolveTargetPeer(status);
    if (targetIp.isEmpty) {
      state = state.copyWith(
        linkState: TailscaleLinkState.offline,
        endpoint: '',
        derpRegionCode: '',
        derpRegionId: 0,
        clearLatency: true,
      );
      _recordLog(
        'Probe -> Offline (no valid remote Tailscale peer found)',
        level: LogLevel.warning,
      );
      return TailscaleLinkState.offline;
    }

    final peer = status.findPeerByIp(targetIp);
    if (peer != null && !peer.online) {
      state = state.copyWith(
        linkState: TailscaleLinkState.offline,
        endpoint: peer.curAddr,
        derpRegionCode: peer.relay,
        derpRegionId: 0,
        clearLatency: true,
      );
      _recordLog(
        'Probe $targetIp -> Offline (peer reports online=false)',
        level: LogLevel.warning,
      );
      return TailscaleLinkState.offline;
    }

    final TailscalePingResult ping;
    try {
      ping = await pingPeer(targetIp, proxyName: status.proxyName);
    } on TimeoutException {
      if (_isCancelled(opId)) {
        return state.linkState;
      }
      state = state.copyWith(
        linkState: TailscaleLinkState.probeTimeout,
        clearLatency: true,
      );
      _recordLog(
        'Probe $targetIp -> Timeout '
        '(RPC timed out, stack=${_currentStack.name})',
        level: LogLevel.warning,
      );
      return TailscaleLinkState.probeTimeout;
    }

    if (_isCancelled(opId)) {
      return state.linkState;
    }

    if (ping.isIpv6Direct) {
      state = state.copyWith(
        linkState: TailscaleLinkState.directCandidate,
        endpoint: ping.endpoint,
        derpRegionCode: '',
        derpRegionId: 0,
        latencyMs: ping.latencyMs,
      );
      _recordLog(
        'Probe $targetIp -> IPv6 Direct candidate ${ping.endpoint} '
        '(${ping.latencyMs.toStringAsFixed(1)} ms, '
        'stack=${_currentStack.name})',
      );
      return TailscaleLinkState.directCandidate;
    }

    if (ping.isIpv4Direct) {
      state = state.copyWith(
        linkState: TailscaleLinkState.ipv4Direct,
        endpoint: ping.endpoint,
        derpRegionCode: '',
        derpRegionId: 0,
        latencyMs: ping.latencyMs,
      );
      _recordLog(
        'Probe $targetIp -> IPv4 Direct ${ping.endpoint} '
        '(${ping.latencyMs.toStringAsFixed(1)} ms, '
        'stack=${_currentStack.name})',
      );
      return TailscaleLinkState.ipv4Direct;
    }

    if (ping.isDerp || (peer != null && peer.online && ping.err.isEmpty)) {
      state = state.copyWith(
        linkState: TailscaleLinkState.derp,
        endpoint: ping.endpoint,
        derpRegionCode: ping.derpRegionCode.isNotEmpty
            ? ping.derpRegionCode
            : (peer?.relay ?? ''),
        derpRegionId: ping.derpRegionId,
        latencyMs: ping.err.isEmpty ? ping.latencyMs : null,
        clearLatency: ping.err.isNotEmpty,
      );
      _recordLog(
        'Probe $targetIp -> DERP (${state.derpRegionCode}, '
        'regionId=${ping.derpRegionId}, stack=${_currentStack.name})',
      );
      return TailscaleLinkState.derp;
    }

    if (ping.isTimeout) {
      state = state.copyWith(
        linkState: TailscaleLinkState.probeTimeout,
        endpoint: ping.endpoint,
        derpRegionCode: ping.derpRegionCode,
        derpRegionId: ping.derpRegionId,
        clearLatency: true,
      );
      _recordLog(
        'Probe $targetIp -> Timeout (${ping.err}, stack=${_currentStack.name})',
        level: LogLevel.warning,
      );
      return TailscaleLinkState.probeTimeout;
    }

    state = state.copyWith(
      linkState: TailscaleLinkState.offline,
      endpoint: ping.endpoint,
      derpRegionCode: ping.derpRegionCode,
      derpRegionId: ping.derpRegionId,
      clearLatency: true,
    );
    _recordLog(
      'Probe $targetIp -> Offline (${ping.err}, stack=${_currentStack.name})',
      level: LogLevel.warning,
    );
    return TailscaleLinkState.offline;
  }

  Future<bool> _waitForCoreReady(int opId) async {
    state = state.copyWith(phase: VpnRecoveryPhase.waitingCoreReady);
    final timeout = _config.coreReadyTimeout;
    final poll = _config.coreReadyPollInterval;
    var elapsed = Duration.zero;
    _recordLog(
      'Waiting up to ${timeout.inSeconds}s for VPN/Core readiness '
      '(stack=${_currentStack.name})',
    );

    while (true) {
      if (_isCancelled(opId)) {
        return false;
      }
      if (_adapter.isTunnelActive(ref)) {
        try {
          final status = await fetchStatus();
          if (_isCancelled(opId)) {
            return false;
          }
          _applyStatusSnapshot(status);
          if (status.identityConflict) {
            _recordLog(
              'Identity conflict during readiness wait '
              '(${status.identityConflictReason}); halting immediately',
              level: LogLevel.error,
            );
            state = state.copyWith(
              phase: VpnRecoveryPhase.identityConflict,
              linkState: TailscaleLinkState.offline,
              stopReason: 'identity conflict: ${status.identityConflictReason}',
            );
            return false;
          }
          if (status.requiresAuthorization) {
            _recordLog(
              'Tailscale authorization required during readiness wait '
              '(backend=${status.backendState}, '
              'hasAuthUrl=${status.authUrl.isNotEmpty})',
              level: LogLevel.warning,
            );
            state = state.copyWith(
              phase: VpnRecoveryPhase.idle,
              linkState: TailscaleLinkState.offline,
              stopReason: 'Tailscale authorization required',
            );
            return false;
          }
          if (status.available &&
              status.started &&
              status.backendState == 'Running') {
            _recordLog(
              'VPN/Core ready after ${elapsed.inSeconds}s '
              '(stack=${_currentStack.name})',
            );
            return true;
          }
        } catch (_) {}
      }
      if (elapsed >= timeout) {
        state = state.copyWith(linkState: TailscaleLinkState.coreNotReady);
        _recordLog(
          'VPN/Core not ready after ${timeout.inSeconds}s '
          '(stack=${_currentStack.name})',
          level: LogLevel.warning,
        );
        return false;
      }
      final step = (timeout - elapsed) < poll ? (timeout - elapsed) : poll;
      if (!await _delay(step, opId)) {
        return false;
      }
      elapsed += step;
    }
  }

  /// Requires [VpnRecoveryConfig.stabilityRequiredCount] consecutive IPv6
  /// Direct pings separated by [VpnRecoveryConfig.stabilityProbeInterval],
  /// followed by [VpnRecoveryConfig.stabilityObserveDuration] observation
  /// with periodic regression checks.
  bool _isDirectSample(TailscaleLinkState sample) =>
      sample == TailscaleLinkState.directCandidate ||
      sample == TailscaleLinkState.ipv4Direct;

  Future<bool> _confirmStableDirect(int opId, {required String reason}) async {
    final required = _config.stabilityRequiredCount;
    final observe = _config.stabilityObserveDuration;
    state = state.copyWith(
      phase: VpnRecoveryPhase.confirmingStability,
      consecutiveDirectHits: 0,
    );
    _recordLog(
      'Confirming Direct stability ($required probes @ '
      '${_config.stabilityProbeInterval.inSeconds}s + ${observe.inSeconds}s '
      'observation, stack=${_currentStack.name})',
    );

    var sawIpv4Direct = false;
    for (var hit = 1; hit <= required; hit++) {
      final sample = await _probeSingleSample(opId);
      if (_isCancelled(opId) || state.identityConflict) {
        return false;
      }
      if (!_isDirectSample(sample)) {
        state = state.copyWith(consecutiveDirectHits: 0);
        _recordLog(
          'Stability check failed at $hit/$required (state=${sample.name})',
          level: LogLevel.warning,
        );
        return false;
      }
      if (sample == TailscaleLinkState.ipv4Direct) {
        sawIpv4Direct = true;
      }
      state = state.copyWith(consecutiveDirectHits: hit);
      if (hit < required &&
          !await _delay(_config.stabilityProbeInterval, opId)) {
        return false;
      }
    }

    _recordLog(
      '$required/$required Direct probes passed; observing '
      '${observe.inSeconds}s for regression',
    );
    final checkStep = _config.stabilityObserveCheckInterval > Duration.zero
        ? _config.stabilityObserveCheckInterval
        : observe;
    var observed = Duration.zero;
    while (observed < observe) {
      final step = (observe - observed) < checkStep
          ? (observe - observed)
          : checkStep;
      if (!await _delay(step, opId)) {
        return false;
      }
      observed += step;
      final check = await _probeSingleSample(opId);
      if (_isCancelled(opId) || state.identityConflict) {
        return false;
      }
      if (!_isDirectSample(check)) {
        state = state.copyWith(consecutiveDirectHits: 0);
        _recordLog(
          'Regression detected at ${observed.inSeconds}s/'
          '${observe.inSeconds}s (state=${check.name})',
          level: LogLevel.warning,
        );
        return false;
      }
      if (check == TailscaleLinkState.ipv4Direct) {
        sawIpv4Direct = true;
      }
    }

    if (observe == Duration.zero) {
      final finalCheck = await _probeSingleSample(opId);
      if (_isCancelled(opId) || state.identityConflict) {
        return false;
      }
      if (!_isDirectSample(finalCheck)) {
        state = state.copyWith(consecutiveDirectHits: 0);
        _recordLog(
          'Post-observation regression detected (state=${finalCheck.name})',
          level: LogLevel.warning,
        );
        return false;
      }
      if (finalCheck == TailscaleLinkState.ipv4Direct) {
        sawIpv4Direct = true;
      }
    }

    final confirmedStack = _currentStack;
    final confirmedState = sawIpv4Direct
        ? TailscaleLinkState.ipv4Direct
        : TailscaleLinkState.directStable;
    final label = sawIpv4Direct ? 'IPv4 Direct' : 'IPv6 Direct';
    state = state.copyWith(
      phase: VpnRecoveryPhase.directConfirmed,
      linkState: confirmedState,
      consecutiveDirectHits: required,
      lastSuccessfulStack: confirmedStack,
      stopReason: reason,
      clearCooldown: true,
    );
    await _saveLastSuccess(state.targetPeerIp, confirmedStack);
    _recordLog(
      'Stable $label confirmed: ${state.targetPeerIp} via '
      '${state.endpoint} (stack=${confirmedStack.name}, stop=$reason)',
    );
    return true;
  }

  Future<bool> _waitForHolePunch(
    int opId, {
    required Duration duration,
    required String stageLabel,
  }) async {
    state = state.copyWith(phase: VpnRecoveryPhase.waitingHolePunch);
    final poll = _config.holePunchPollInterval;
    _recordLog(
      '$stageLabel: waiting up to ${duration.inSeconds}s for hole punch '
      '(stack=${_currentStack.name})',
    );

    var elapsed = Duration.zero;
    while (true) {
      final sample = await _probeSingleSample(opId);
      if (_isCancelled(opId) || state.identityConflict) {
        return false;
      }
      if (_isDirectSample(sample)) {
        if (await _confirmStableDirect(
          opId,
          reason: '$stageLabel confirmed after ${elapsed.inSeconds}s',
        )) {
          return true;
        }
        if (_isCancelled(opId) || state.identityConflict) {
          return false;
        }
        state = state.copyWith(phase: VpnRecoveryPhase.waitingHolePunch);
      }
      if (elapsed >= duration) {
        break;
      }
      final step = (duration - elapsed) < poll ? (duration - elapsed) : poll;
      if (!await _delay(step, opId)) {
        return false;
      }
      elapsed += step;
    }

    _recordLog(
      '$stageLabel: hole punch window expired after ${elapsed.inSeconds}s '
      '(stack=${_currentStack.name}, lastState=${state.linkState.name})',
    );
    return false;
  }

  Future<bool> _restartAndWait(
    int opId, {
    required String stageLabel,
    required bool stackChanged,
  }) async {
    final restarted = await _adapter.restartTunnel(
      ref,
      targetStack: _currentStack,
      stackChanged: stackChanged,
    );
    if (_isCancelled(opId)) {
      return false;
    }
    if (!restarted) {
      _recordLog(
        '$stageLabel: tunnel restart failed '
        '(platform=${_adapter.platformName}, stack=${_currentStack.name})',
        level: LogLevel.error,
      );
      return false;
    }
    if (!await _waitForCoreReady(opId)) {
      return false;
    }
    return _waitForHolePunch(
      opId,
      duration: _config.postRestartHolePunchWait,
      stageLabel: stageLabel,
    );
  }

  List<TunStack> _buildStackCandidates(TunStack initialStack) {
    final preferred = state.lastSuccessfulStack;
    return [
      if (preferred != null &&
          preferred != initialStack &&
          _config.stackRotationOrder.contains(preferred))
        preferred,
      for (final stack in _config.stackRotationOrder)
        if (stack != initialStack && stack != preferred) stack,
    ];
  }

  Future<bool> onVpnStarted() async {
    await loadSavedPeer();
    if (_busy || ref.read(setupActionProvider.notifier).isVpnRestartInFlight) {
      return false;
    }
    if (!_adapter.isTunnelActive(ref)) {
      return false;
    }
    _busy = true;
    final opId = ++_operationId;
    state = state.copyWith(
      phase: VpnRecoveryPhase.waitingCoreReady,
      restartRound: 0,
      maxRestartRounds: _config.maxSameStackRestarts,
      consecutiveDirectHits: 0,
      identityConflict: false,
      clearIdentityConflictReason: true,
      clearStopReason: true,
    );
    _recordLog(
      'VPN started: auto-check triggered (stack=${_currentStack.name}, '
      'autoRecover=${state.autoRecoverOnVpnStart})',
    );
    try {
      if (!await _waitForCoreReady(opId)) {
        if (!_isCancelled(opId) &&
            !state.identityConflict &&
            !state.needsAuthorization) {
          state = state.copyWith(
            phase: VpnRecoveryPhase.idle,
            stopReason: 'Core not ready on VPN start',
          );
        }
        return false;
      }
      if (_isCancelled(opId) || state.identityConflict) {
        return false;
      }

      final initial = await _probeSingleSample(opId);
      if (_isCancelled(opId) || state.identityConflict) {
        return false;
      }
      if (initial == TailscaleLinkState.directCandidate) {
        final confirmed = await _confirmStableDirect(
          opId,
          reason: 'VPN start detected stable IPv6 Direct',
        );
        if (confirmed || _isCancelled(opId) || state.identityConflict) {
          return confirmed;
        }
      }

      if (!state.autoRecoverOnVpnStart) {
        const reason = 'auto-recovery disabled (detect only)';
        _recordLog(
          'Auto-check finished without recovery '
          '(state=${state.linkState.name}, $reason)',
        );
        state = state.copyWith(
          phase: VpnRecoveryPhase.idle,
          stopReason: reason,
        );
        return false;
      }

      if (state.isInCooldown) {
        _recordLog(
          'Auto-recovery skipped: in 60s cooldown',
          level: LogLevel.warning,
        );
        state = state.copyWith(phase: VpnRecoveryPhase.idle);
        return false;
      }

      if (state.linkState == TailscaleLinkState.ipv4Direct) {
        const reason = 'IPv4 Direct active; skipping unnecessary VPN restart';
        _recordLog(reason);
        state = state.copyWith(
          phase: VpnRecoveryPhase.idle,
          stopReason: reason,
        );
        return true;
      }

      if (state.linkState == TailscaleLinkState.coreNotReady ||
          state.linkState == TailscaleLinkState.offline) {
        final reason = 'auto-check stopped (${state.linkState.name})';
        _recordLog(reason, level: LogLevel.warning);
        state = state.copyWith(
          phase: VpnRecoveryPhase.idle,
          stopReason: reason,
        );
        return false;
      }

      final ipv6Env = await checkIpv6Environment();
      if (_isCancelled(opId)) {
        return false;
      }
      if (ipv6Env.status.isConfirmedUnavailable) {
        final reason =
            'IPv6 unavailable (${ipv6Env.status.name}); '
            'paused IPv6 recovery, allowing IPv4/DERP';
        _recordLog(reason, level: LogLevel.warning);
        state = state.copyWith(
          phase: VpnRecoveryPhase.idle,
          stopReason: reason,
        );
        return false;
      }

      if (state.needsAuthorization) {
        const reason = 'Tailscale authorization required';
        _recordLog('Auto-recovery skipped: $reason', level: LogLevel.warning);
        state = state.copyWith(
          phase: VpnRecoveryPhase.idle,
          stopReason: reason,
        );
        return false;
      }
      final precheck = await _adapter.checkRecoveryPreconditions(ref);
      if (_isCancelled(opId)) {
        return false;
      }
      if (!precheck.canRecover) {
        final reason = precheck.reason ?? 'Recovery preconditions not met';
        _recordLog(
          'Auto-recovery skipped (${_adapter.platformName}): $reason',
          level: LogLevel.warning,
        );
        state = state.copyWith(
          phase: VpnRecoveryPhase.idle,
          stopReason: reason,
        );
        return false;
      }

      return await _runRecoveryStages(opId);
    } catch (error) {
      final message = compactError(error);
      _recordLog('Auto-check failed: $message', level: LogLevel.error);
      if (ref.mounted && !state.identityConflict) {
        state = state.copyWith(
          phase: VpnRecoveryPhase.idle,
          stopReason: 'error: $message',
        );
      }
      return false;
    } finally {
      _busy = false;
    }
  }

  Future<bool> startSmartRecovery() async {
    await loadSavedPeer();
    if (_busy || ref.read(setupActionProvider.notifier).isVpnRestartInFlight) {
      _recordLog(
        'Ignored concurrent smart recovery request',
        level: LogLevel.warning,
      );
      return false;
    }
    if (state.isInCooldown) {
      _recordLog(
        'Smart recovery is in cooldown; skipping',
        level: LogLevel.warning,
      );
      return false;
    }
    if (state.needsAuthorization) {
      const reason = 'Tailscale authorization required';
      _recordLog('Smart recovery skipped: $reason', level: LogLevel.warning);
      state = state.copyWith(phase: VpnRecoveryPhase.idle, stopReason: reason);
      return false;
    }
    if (state.linkState == TailscaleLinkState.directStable ||
        state.linkState == TailscaleLinkState.ipv4Direct) {
      const reason = 'Direct link already active; skipping unnecessary restart';
      _recordLog(reason);
      state = state.copyWith(phase: VpnRecoveryPhase.idle, stopReason: reason);
      return true;
    }
    if (state.ipv6Env.status.isConfirmedUnavailable) {
      final reason =
          'IPv6 unavailable (${state.ipv6Env.status.name}); '
          'paused IPv6 recovery, allowing IPv4/DERP';
      _recordLog(reason, level: LogLevel.warning);
      state = state.copyWith(phase: VpnRecoveryPhase.idle, stopReason: reason);
      return false;
    }
    final precheck = await _adapter.checkRecoveryPreconditions(ref);
    if (!precheck.canRecover) {
      final reason = precheck.reason ?? 'Recovery preconditions not met';
      _recordLog(
        'Smart recovery skipped (${_adapter.platformName}): $reason',
        level: LogLevel.warning,
      );
      state = state.copyWith(phase: VpnRecoveryPhase.idle, stopReason: reason);
      return false;
    }

    _busy = true;
    final opId = ++_operationId;
    state = state.copyWith(
      phase: VpnRecoveryPhase.probing,
      restartRound: 0,
      maxRestartRounds: _config.maxSameStackRestarts,
      consecutiveDirectHits: 0,
      identityConflict: false,
      clearIdentityConflictReason: true,
      clearStopReason: true,
    );
    _recordLog(
      'Started smart IPv6 Direct recovery (peer=${state.targetPeerIp}, '
      'stack=${_currentStack.name}, '
      'allowStackRotation=${state.allowStackRotation}, '
      'lastSuccessStack=${state.lastSuccessfulStack?.name})',
    );

    try {
      return await _runRecoveryStages(opId);
    } catch (error) {
      final message = compactError(error);
      _recordLog('Smart recovery failed: $message', level: LogLevel.error);
      if (ref.mounted && !state.identityConflict) {
        state = state.copyWith(
          phase: VpnRecoveryPhase.failedCooldown,
          stopReason: 'error: $message',
          cooldownUntil: DateTime.now().add(_config.cooldownDuration),
        );
      }
      return false;
    } finally {
      _busy = false;
    }
  }

  Future<bool> _runRecoveryStages(int opId) async {
    if (await _waitForHolePunch(
      opId,
      duration: _config.holePunchWait,
      stageLabel: 'Initial auto hole punch',
    )) {
      return true;
    }
    if (_isCancelled(opId) || state.identityConflict) {
      return false;
    }

    for (var round = 1; round <= _config.maxSameStackRestarts; round++) {
      state = state.copyWith(
        phase: VpnRecoveryPhase.restartingVpn,
        restartRound: round,
      );
      final label = 'Same-stack restart $round/${_config.maxSameStackRestarts}';
      _recordLog('$label (stack=${_currentStack.name})');
      if (await _restartAndWait(opId, stageLabel: label, stackChanged: false)) {
        return true;
      }
      if (_isCancelled(opId) || state.identityConflict) {
        return false;
      }
    }

    if (state.allowStackRotation) {
      final initialStack = _currentStack;
      final candidates = _buildStackCandidates(initialStack);
      var rotated = false;
      for (final stack in candidates) {
        state = state.copyWith(phase: VpnRecoveryPhase.rotatingStack);
        final label = 'Stack rotation (${stack.name})';
        _recordLog('Switching TUN stack to ${stack.name} for bounded retry');
        ref
            .read(patchClashConfigProvider.notifier)
            .update((cfg) => cfg.copyWith.tun(stack: stack));
        rotated = true;
        if (!await _delay(_config.stackSyncDelay, opId)) {
          await _restoreInitialStack(initialStack);
          return false;
        }
        if (await _restartAndWait(
          opId,
          stageLabel: label,
          stackChanged: true,
        )) {
          return true;
        }
        if (_isCancelled(opId) || state.identityConflict) {
          await _restoreInitialStack(initialStack);
          return false;
        }
      }
      if (rotated) {
        await _restoreInitialStack(initialStack);
      }
    }

    if (!_isCancelled(opId) && !state.identityConflict) {
      final until = DateTime.now().add(_config.cooldownDuration);
      const reason = 'exhausted bounded retries; entering 60s cooldown';
      state = state.copyWith(
        phase: VpnRecoveryPhase.failedCooldown,
        stopReason: reason,
        cooldownUntil: until,
      );
      _recordLog(
        'Smart recovery stopped ($reason, stack=${_currentStack.name})',
        level: LogLevel.warning,
      );
    }
    return false;
  }

  Future<void> _restoreInitialStack(TunStack initialStack) async {
    if (!ref.mounted) {
      return;
    }
    final current = _currentStack;
    if (current == initialStack) {
      return;
    }
    _recordLog('Restoring initial TUN stack: ${initialStack.name}');
    ref
        .read(patchClashConfigProvider.notifier)
        .update((cfg) => cfg.copyWith.tun(stack: initialStack));
    if (_config.stackSyncDelay > Duration.zero) {
      await Future<void>.delayed(_config.stackSyncDelay);
    }
    if (ref.mounted && _adapter.isTunnelActive(ref)) {
      await _adapter.restartTunnel(
        ref,
        targetStack: initialStack,
        stackChanged: true,
      );
    }
  }
}

final vpnRecoveryProvider =
    NotifierProvider<VpnRecoveryNotifier, VpnRecoveryState>(
      VpnRecoveryNotifier.new,
    );
