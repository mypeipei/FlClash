import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/tailscale.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter/foundation.dart' show immutable, visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const defaultTailscaleDirectPeerIp = '100.100.168.78';
const _savedPeerPrefKey = 'tailscale_direct_last_peer_ip';
const _maxRecoveryLogEntries = 30;

enum TailscaleLinkState {
  unknown,
  offline,
  derp,
  directCandidate,
  directStable,
}

enum VpnRecoveryPhase {
  idle,
  probing,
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
  final Duration holePunchPollInterval;
  final int stabilityRequiredCount;
  final Duration stabilityProbeInterval;
  final Duration stabilityObserveDuration;
  final Duration postRestartSettle;
  final Duration stackSyncDelay;
  final int maxSameStackRestarts;
  final Duration cooldownDuration;
  final List<TunStack> stackRotationOrder;

  const VpnRecoveryConfig({
    this.holePunchWait = const Duration(seconds: 30),
    this.holePunchPollInterval = const Duration(seconds: 5),
    this.stabilityRequiredCount = 3,
    this.stabilityProbeInterval = const Duration(seconds: 2),
    this.stabilityObserveDuration = const Duration(seconds: 10),
    this.postRestartSettle = const Duration(seconds: 5),
    this.stackSyncDelay = const Duration(milliseconds: 300),
    this.maxSameStackRestarts = 2,
    this.cooldownDuration = const Duration(seconds: 30),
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
  final String targetPeerIp;
  final String proxyName;
  final String endpoint;
  final String derpRegionCode;
  final int derpRegionId;
  final double? latencyMs;
  final int consecutiveDirectHits;
  final int restartRound;
  final int maxRestartRounds;
  final bool allowStackRotation;
  final bool identityConflict;
  final String? identityConflictReason;
  final List<TailscalePeerSnapshot> peers;
  final List<String> logs;
  final DateTime? cooldownUntil;

  const VpnRecoveryState({
    this.phase = VpnRecoveryPhase.idle,
    this.linkState = TailscaleLinkState.unknown,
    this.targetPeerIp = defaultTailscaleDirectPeerIp,
    this.proxyName = '',
    this.endpoint = '',
    this.derpRegionCode = '',
    this.derpRegionId = 0,
    this.latencyMs,
    this.consecutiveDirectHits = 0,
    this.restartRound = 0,
    this.maxRestartRounds = 2,
    this.allowStackRotation = false,
    this.identityConflict = false,
    this.identityConflictReason,
    this.peers = const [],
    this.logs = const [],
    this.cooldownUntil,
  });

  bool get isBusy => switch (phase) {
    VpnRecoveryPhase.probing ||
    VpnRecoveryPhase.waitingHolePunch ||
    VpnRecoveryPhase.confirmingStability ||
    VpnRecoveryPhase.restartingVpn ||
    VpnRecoveryPhase.rotatingStack => true,
    _ => false,
  };

  bool get isInCooldown {
    final until = cooldownUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  VpnRecoveryState copyWith({
    VpnRecoveryPhase? phase,
    TailscaleLinkState? linkState,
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
    bool? allowStackRotation,
    bool? identityConflict,
    String? identityConflictReason,
    bool clearIdentityConflictReason = false,
    List<TailscalePeerSnapshot>? peers,
    List<String>? logs,
    DateTime? cooldownUntil,
    bool clearCooldown = false,
  }) {
    return VpnRecoveryState(
      phase: phase ?? this.phase,
      linkState: linkState ?? this.linkState,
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
      allowStackRotation: allowStackRotation ?? this.allowStackRotation,
      identityConflict: identityConflict ?? this.identityConflict,
      identityConflictReason: clearIdentityConflictReason
          ? null
          : (identityConflictReason ?? this.identityConflictReason),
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
  var _busy = false;
  var _loadedSavedPeer = false;

  VpnRecoveryConfig get _config => ref.read(vpnRecoveryConfigProvider);

  @override
  VpnRecoveryState build() {
    return VpnRecoveryState(
      maxRestartRounds: _config.maxSameStackRestarts,
    );
  }

  Future<void> loadSavedPeer() async {
    if (_loadedSavedPeer) {
      return;
    }
    _loadedSavedPeer = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_savedPeerPrefKey)?.trim();
      if (ref.mounted && saved != null && saved.isNotEmpty) {
        state = state.copyWith(targetPeerIp: saved);
      }
    } catch (_) {}
  }

  Future<void> _saveLastSucceededPeer(String ip) async {
    final trimmed = ip.trim();
    if (trimmed.isEmpty) {
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_savedPeerPrefKey, trimmed);
    } catch (_) {}
  }

  void selectPeer(String peerIp) {
    final trimmed = peerIp.trim();
    if (trimmed.isEmpty || _busy) {
      return;
    }
    state = state.copyWith(targetPeerIp: trimmed);
    _recordLog('Selected target peer: $trimmed');
  }

  void setAllowStackRotation(bool enabled) {
    if (_busy) {
      return;
    }
    state = state.copyWith(allowStackRotation: enabled);
  }

  void cancelRecovery() {
    if (!_busy) {
      return;
    }
    _operationId++;
    _recordLog('Recovery cancelled by user', level: LogLevel.warning);
    state = state.copyWith(phase: VpnRecoveryPhase.cancelled);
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
    );
    try {
      final result = await _probeSingleSample(opId);
      if (_isCancelled(opId)) {
        return state.linkState;
      }
      if (state.identityConflict) {
        return TailscaleLinkState.offline;
      }
      state = state.copyWith(phase: VpnRecoveryPhase.idle);
      return result;
    } finally {
      _busy = false;
    }
  }

  Future<TailscaleLinkState> _probeSingleSample(int opId) async {
    if (!ref.read(isStartProvider)) {
      state = state.copyWith(
        linkState: TailscaleLinkState.offline,
        endpoint: '',
        derpRegionCode: '',
        derpRegionId: 0,
        clearLatency: true,
      );
      return TailscaleLinkState.offline;
    }

    final status = await fetchStatus();
    if (_isCancelled(opId)) {
      return state.linkState;
    }

    state = state.copyWith(
      proxyName: status.proxyName,
      peers: status.peers,
      identityConflict: status.identityConflict,
      identityConflictReason: status.identityConflictReason.isEmpty
          ? null
          : status.identityConflictReason,
      clearIdentityConflictReason: status.identityConflictReason.isEmpty,
    );

    if (status.identityConflict) {
      _recordLog(
        'Identity conflict detected (${status.identityConflictReason}); '
        'halting immediately without modifying NodeKey or StateDir',
        level: LogLevel.error,
      );
      state = state.copyWith(
        phase: VpnRecoveryPhase.identityConflict,
        linkState: TailscaleLinkState.offline,
      );
      return TailscaleLinkState.offline;
    }

    if (!status.available ||
        !status.started ||
        status.backendState != 'Running') {
      state = state.copyWith(
        linkState: TailscaleLinkState.offline,
        endpoint: '',
        derpRegionCode: '',
        derpRegionId: 0,
        clearLatency: true,
      );
      return TailscaleLinkState.offline;
    }

    final targetIp = state.targetPeerIp;
    final peer = status.findPeerByIp(targetIp);
    if (peer != null && !peer.online) {
      state = state.copyWith(
        linkState: TailscaleLinkState.offline,
        endpoint: peer.curAddr,
        derpRegionCode: peer.relay,
        derpRegionId: 0,
        clearLatency: true,
      );
      return TailscaleLinkState.offline;
    }

    final ping = await pingPeer(targetIp, proxyName: status.proxyName);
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
        '(${ping.latencyMs.toStringAsFixed(1)} ms)',
      );
      return TailscaleLinkState.directCandidate;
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
        'regionId=${ping.derpRegionId}, endpoint=${ping.endpoint})',
      );
      return TailscaleLinkState.derp;
    }

    state = state.copyWith(
      linkState: TailscaleLinkState.offline,
      endpoint: ping.endpoint,
      derpRegionCode: ping.derpRegionCode,
      derpRegionId: ping.derpRegionId,
      clearLatency: true,
    );
    _recordLog(
      'Probe $targetIp -> Offline (${ping.err})',
      level: LogLevel.warning,
    );
    return TailscaleLinkState.offline;
  }

  /// Requires [VpnRecoveryConfig.stabilityRequiredCount] consecutive IPv6
  /// Direct pings separated by [VpnRecoveryConfig.stabilityProbeInterval],
  /// followed by [VpnRecoveryConfig.stabilityObserveDuration] without
  /// regression to DERP/Offline or identity conflict.
  Future<bool> _confirmStableDirect(int opId) async {
    final required = _config.stabilityRequiredCount;
    state = state.copyWith(
      phase: VpnRecoveryPhase.confirmingStability,
      consecutiveDirectHits: 0,
    );
    _recordLog(
      'Confirming IPv6 Direct stability ($required consecutive probes + '
      '${_config.stabilityObserveDuration.inSeconds}s observation)',
    );

    for (var hit = 1; hit <= required; hit++) {
      final sample = await _probeSingleSample(opId);
      if (_isCancelled(opId) || state.identityConflict) {
        return false;
      }
      if (sample != TailscaleLinkState.directCandidate) {
        state = state.copyWith(consecutiveDirectHits: 0);
        _recordLog(
          'Stability check reset at $hit/$required (state=${sample.name})',
          level: LogLevel.warning,
        );
        return false;
      }
      state = state.copyWith(consecutiveDirectHits: hit);
      if (hit < required) {
        if (!await _delay(_config.stabilityProbeInterval, opId)) {
          return false;
        }
      }
    }

    _recordLog(
      '$required/$required IPv6 Direct probes passed; observing '
      '${_config.stabilityObserveDuration.inSeconds}s for regression',
    );
    if (!await _delay(_config.stabilityObserveDuration, opId)) {
      return false;
    }

    final finalCheck = await _probeSingleSample(opId);
    if (_isCancelled(opId) || state.identityConflict) {
      return false;
    }
    if (finalCheck != TailscaleLinkState.directCandidate) {
      state = state.copyWith(consecutiveDirectHits: 0);
      _recordLog(
        'Post-observation regression detected (state=${finalCheck.name})',
        level: LogLevel.warning,
      );
      return false;
    }

    state = state.copyWith(
      phase: VpnRecoveryPhase.directConfirmed,
      linkState: TailscaleLinkState.directStable,
      consecutiveDirectHits: required,
      clearCooldown: true,
    );
    await _saveLastSucceededPeer(state.targetPeerIp);
    _recordLog(
      'Stable IPv6 Direct confirmed: '
      '${state.targetPeerIp} via ${state.endpoint}',
    );
    return true;
  }

  Future<bool> _waitForHolePunch(int opId) async {
    state = state.copyWith(phase: VpnRecoveryPhase.waitingHolePunch);
    final totalWait = _config.holePunchWait;
    final poll = _config.holePunchPollInterval;
    _recordLog(
      'Waiting up to ${totalWait.inSeconds}s for automatic hole punch',
    );

    var elapsed = Duration.zero;
    while (elapsed < totalWait) {
      final step = (totalWait - elapsed) < poll ? (totalWait - elapsed) : poll;
      if (!await _delay(step, opId)) {
        return false;
      }
      elapsed += step;
      final sample = await _probeSingleSample(opId);
      if (_isCancelled(opId) || state.identityConflict) {
        return false;
      }
      if (sample == TailscaleLinkState.directCandidate) {
        if (await _confirmStableDirect(opId)) {
          return true;
        }
        if (_isCancelled(opId) || state.identityConflict) {
          return false;
        }
        state = state.copyWith(phase: VpnRecoveryPhase.waitingHolePunch);
      }
    }
    _recordLog('Automatic hole punch wait timed out (${totalWait.inSeconds}s)');
    return false;
  }

  Future<bool> _restartAndCheck(int opId) async {
    final restarted = await ref
        .read(setupActionProvider.notifier)
        .restartVpnRounds(rounds: 1, allowDuringRecovery: true);
    if (_isCancelled(opId)) {
      return false;
    }
    if (!restarted) {
      _recordLog('VPN restart round failed', level: LogLevel.error);
      return false;
    }
    if (!await _delay(_config.postRestartSettle, opId)) {
      return false;
    }
    final sample = await _probeSingleSample(opId);
    if (_isCancelled(opId) || state.identityConflict) {
      return false;
    }
    if (sample == TailscaleLinkState.directCandidate) {
      return _confirmStableDirect(opId);
    }
    return false;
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
    if (!ref.read(isStartProvider)) {
      _recordLog(
        'Smart recovery skipped: VPN is not running',
        level: LogLevel.warning,
      );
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
    );
    _recordLog(
      'Started smart IPv6 Direct recovery (peer=${state.targetPeerIp}, '
      'allowStackRotation=${state.allowStackRotation})',
    );

    try {
      final initial = await _probeSingleSample(opId);
      if (_isCancelled(opId) || state.identityConflict) {
        return false;
      }
      if (initial == TailscaleLinkState.directCandidate &&
          await _confirmStableDirect(opId)) {
        return true;
      }
      if (_isCancelled(opId) || state.identityConflict) {
        return false;
      }

      if (await _waitForHolePunch(opId)) {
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
        _recordLog(
          'Same-stack VPN restart round $round/${_config.maxSameStackRestarts}',
        );
        if (await _restartAndCheck(opId)) {
          return true;
        }
        if (_isCancelled(opId) || state.identityConflict) {
          return false;
        }
      }

      if (state.allowStackRotation) {
        final initialStack = ref.read(patchClashConfigProvider).tun.stack;
        final candidates = _config.stackRotationOrder
            .where((stack) => stack != initialStack)
            .toList(growable: false);
        var rotated = false;
        for (final stack in candidates) {
          state = state.copyWith(phase: VpnRecoveryPhase.rotatingStack);
          _recordLog('Rotating TUN stack to ${stack.name} for bounded retry');
          ref
              .read(patchClashConfigProvider.notifier)
              .update((cfg) => cfg.copyWith.tun(stack: stack));
          rotated = true;
          if (!await _delay(_config.stackSyncDelay, opId)) {
            await _restoreInitialStack(initialStack);
            return false;
          }
          if (await _restartAndCheck(opId)) {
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
        state = state.copyWith(
          phase: VpnRecoveryPhase.failedCooldown,
          cooldownUntil: until,
        );
        _recordLog(
          'Smart recovery exhausted; entering '
          '${_config.cooldownDuration.inSeconds}s cooldown',
          level: LogLevel.warning,
        );
      }
      return false;
    } catch (error) {
      final message = compactError(error);
      _recordLog('Smart recovery failed: $message', level: LogLevel.error);
      if (ref.mounted && !state.identityConflict) {
        state = state.copyWith(
          phase: VpnRecoveryPhase.failedCooldown,
          cooldownUntil: DateTime.now().add(_config.cooldownDuration),
        );
      }
      return false;
    } finally {
      _busy = false;
    }
  }

  Future<void> _restoreInitialStack(TunStack initialStack) async {
    if (!ref.mounted) {
      return;
    }
    final current = ref.read(patchClashConfigProvider).tun.stack;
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
    if (ref.mounted && ref.read(isStartProvider)) {
      await ref
          .read(setupActionProvider.notifier)
          .restartVpnRounds(rounds: 1, allowDuringRecovery: true);
    }
  }
}

final vpnRecoveryProvider =
    NotifierProvider<VpnRecoveryNotifier, VpnRecoveryState>(
      VpnRecoveryNotifier.new,
    );
