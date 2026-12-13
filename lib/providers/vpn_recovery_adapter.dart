import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/desktop/helper_client.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum RecoveryPrecheckStatus {
  ready,
  notRunning,
  coreNotConnected,
  tunDisabled,
  tunNotAuthorized,
  helperNotReady,
  unsupportedPlatform,
}

@immutable
class RecoveryPrecheckResult {
  final RecoveryPrecheckStatus status;
  final String? reason;

  const RecoveryPrecheckResult(this.status, {this.reason});

  bool get canRecover => status == RecoveryPrecheckStatus.ready;
}

abstract interface class TailscaleRecoveryPlatformAdapter {
  String get platformName;

  bool isTunnelActive(Ref ref);

  Future<RecoveryPrecheckResult> checkRecoveryPreconditions(Ref ref);

  Future<bool> restartTunnel(
    Ref ref, {
    required TunStack targetStack,
    required bool stackChanged,
  });
}

class AndroidTailscaleRecoveryAdapter
    implements TailscaleRecoveryPlatformAdapter {
  const AndroidTailscaleRecoveryAdapter();

  @override
  String get platformName => 'android';

  @override
  bool isTunnelActive(Ref ref) => ref.read(isStartProvider);

  @override
  Future<RecoveryPrecheckResult> checkRecoveryPreconditions(Ref ref) async {
    if (!ref.read(isStartProvider)) {
      return const RecoveryPrecheckResult(
        RecoveryPrecheckStatus.notRunning,
        reason: 'VPN is not running',
      );
    }
    return const RecoveryPrecheckResult(RecoveryPrecheckStatus.ready);
  }

  @override
  Future<bool> restartTunnel(
    Ref ref, {
    required TunStack targetStack,
    required bool stackChanged,
  }) {
    return ref
        .read(setupActionProvider.notifier)
        .restartVpnRounds(rounds: 1, allowDuringRecovery: true);
  }
}

typedef HelperReadinessReader = Future<HelperReadiness> Function();

class WindowsTailscaleRecoveryAdapter
    implements TailscaleRecoveryPlatformAdapter {
  final HelperReadinessReader _readHelperReadiness;

  WindowsTailscaleRecoveryAdapter({HelperReadinessReader? readHelperReadiness})
    : _readHelperReadiness =
          readHelperReadiness ?? (() => helperClient.readiness());

  @override
  String get platformName => 'windows';

  @override
  bool isTunnelActive(Ref ref) {
    return ref.read(isStartProvider) &&
        ref.read(coreStatusProvider) == CoreStatus.connected;
  }

  @override
  Future<RecoveryPrecheckResult> checkRecoveryPreconditions(Ref ref) async {
    if (!ref.read(isStartProvider)) {
      return const RecoveryPrecheckResult(
        RecoveryPrecheckStatus.notRunning,
        reason: 'Core listener is not running',
      );
    }
    if (ref.read(coreStatusProvider) != CoreStatus.connected) {
      return const RecoveryPrecheckResult(
        RecoveryPrecheckStatus.coreNotConnected,
        reason: 'Core is not connected',
      );
    }
    if (!ref.read(patchClashConfigProvider).tun.enable) {
      return const RecoveryPrecheckResult(
        RecoveryPrecheckStatus.tunDisabled,
        reason: 'Windows TUN is disabled; read-only monitoring only',
      );
    }
    final authState = ref.read(authorizedTunEnableProvider);
    if (authState != TunAuthorizationState.authorized) {
      return const RecoveryPrecheckResult(
        RecoveryPrecheckStatus.tunNotAuthorized,
        reason: 'Windows TUN is not authorized; refusing automatic elevation',
      );
    }
    final readiness = await _safeReadHelperReadiness();
    if (readiness != HelperReadiness.ready) {
      return RecoveryPrecheckResult(
        RecoveryPrecheckStatus.helperNotReady,
        reason:
            'FlClashHelperService is not ready (${readiness.name}); '
            'refusing TUN recovery',
      );
    }
    return const RecoveryPrecheckResult(RecoveryPrecheckStatus.ready);
  }

  Future<HelperReadiness> _safeReadHelperReadiness() async {
    try {
      return await _readHelperReadiness();
    } catch (_) {
      return HelperReadiness.notReady;
    }
  }

  @override
  Future<bool> restartTunnel(
    Ref ref, {
    required TunStack targetStack,
    required bool stackChanged,
  }) async {
    final precheck = await checkRecoveryPreconditions(ref);
    if (!precheck.canRecover) {
      commonPrint.log(
        '[TailscaleRecovery] Windows TUN rebuild blocked: ${precheck.reason}',
        logLevel: LogLevel.warning,
      );
      return false;
    }
    final setup = ref.read(setupActionProvider.notifier);
    if (stackChanged) {
      await setup.updateConfig();
      return ref.mounted && isTunnelActive(ref);
    }
    return setup.restartVpnRounds(rounds: 1, allowDuringRecovery: true);
  }
}

class ReadOnlyDesktopTailscaleRecoveryAdapter
    implements TailscaleRecoveryPlatformAdapter {
  @override
  final String platformName;

  const ReadOnlyDesktopTailscaleRecoveryAdapter(this.platformName);

  @override
  bool isTunnelActive(Ref ref) {
    return ref.read(isStartProvider) &&
        ref.read(coreStatusProvider) == CoreStatus.connected;
  }

  @override
  Future<RecoveryPrecheckResult> checkRecoveryPreconditions(Ref ref) async {
    if (!ref.read(isStartProvider)) {
      return const RecoveryPrecheckResult(
        RecoveryPrecheckStatus.notRunning,
        reason: 'Core listener is not running',
      );
    }
    if (ref.read(coreStatusProvider) != CoreStatus.connected) {
      return const RecoveryPrecheckResult(
        RecoveryPrecheckStatus.coreNotConnected,
        reason: 'Core is not connected',
      );
    }
    return RecoveryPrecheckResult(
      RecoveryPrecheckStatus.unsupportedPlatform,
      reason: '$platformName TUN auto-recovery is read-only in this release',
    );
  }

  @override
  Future<bool> restartTunnel(
    Ref ref, {
    required TunStack targetStack,
    required bool stackChanged,
  }) async {
    return false;
  }
}

final tailscaleRecoveryAdapterProvider =
    Provider<TailscaleRecoveryPlatformAdapter>((ref) {
      if (system.isWindows) {
        return WindowsTailscaleRecoveryAdapter();
      }
      if (system.isMacOS) {
        return const ReadOnlyDesktopTailscaleRecoveryAdapter('macos');
      }
      if (system.isLinux) {
        return const ReadOnlyDesktopTailscaleRecoveryAdapter('linux');
      }
      return const AndroidTailscaleRecoveryAdapter();
    });
