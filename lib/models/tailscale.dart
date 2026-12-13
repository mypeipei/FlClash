import 'package:flutter/foundation.dart' show immutable;

enum TailscaleAuthState {
  unknown,
  offline,
  needsLogin,
  authorizing,
  authorized,
  identityConflict;

  static TailscaleAuthState fromWire(String? raw) {
    return switch (raw?.trim()) {
      'offline' => TailscaleAuthState.offline,
      'needsLogin' => TailscaleAuthState.needsLogin,
      'authorizing' => TailscaleAuthState.authorizing,
      'authorized' => TailscaleAuthState.authorized,
      'identityConflict' => TailscaleAuthState.identityConflict,
      _ => TailscaleAuthState.unknown,
    };
  }
}

@immutable
class TailscalePeerSnapshot {
  final String hostName;
  final String dnsName;
  final List<String> tailscaleIps;
  final bool online;
  final bool active;
  final String curAddr;
  final String relay;

  const TailscalePeerSnapshot({
    this.hostName = '',
    this.dnsName = '',
    this.tailscaleIps = const [],
    this.online = false,
    this.active = false,
    this.curAddr = '',
    this.relay = '',
  });

  factory TailscalePeerSnapshot.fromJson(Map<String, Object?> json) {
    final rawIps = json['tailscaleIps'];
    return TailscalePeerSnapshot(
      hostName: json['hostName'] as String? ?? '',
      dnsName: json['dnsName'] as String? ?? '',
      tailscaleIps: rawIps is List
          ? rawIps.whereType<String>().toList(growable: false)
          : const [],
      online: json['online'] as bool? ?? false,
      active: json['active'] as bool? ?? false,
      curAddr: json['curAddr'] as String? ?? '',
      relay: json['relay'] as String? ?? '',
    );
  }

  String get primaryIp => tailscaleIps.isNotEmpty ? tailscaleIps.first : '';

  String get displayLabel {
    if (hostName.isNotEmpty && primaryIp.isNotEmpty) {
      return '$hostName ($primaryIp)';
    }
    if (primaryIp.isNotEmpty) {
      return primaryIp;
    }
    return hostName;
  }
}

@immutable
class TailscaleStatusResult {
  final bool available;
  final String proxyName;
  final List<String> proxyNames;
  final bool started;
  final String backendState;
  final TailscaleAuthState authState;
  final bool needsLogin;
  final String authUrl;
  final String stateDir;
  final List<String> selfIps;
  final List<String> health;
  final bool sharedStateDirConflict;
  final bool identityConflict;
  final String identityConflictReason;
  final List<TailscalePeerSnapshot> peers;

  const TailscaleStatusResult({
    this.available = false,
    this.proxyName = '',
    this.proxyNames = const [],
    this.started = false,
    this.backendState = '',
    this.authState = TailscaleAuthState.unknown,
    this.needsLogin = false,
    this.authUrl = '',
    this.stateDir = '',
    this.selfIps = const [],
    this.health = const [],
    this.sharedStateDirConflict = false,
    this.identityConflict = false,
    this.identityConflictReason = '',
    this.peers = const [],
  });

  factory TailscaleStatusResult.fromJson(Map<String, Object?> json) {
    List<String> stringList(String key) {
      final raw = json[key];
      if (raw is! List) {
        return const [];
      }
      return raw.whereType<String>().toList(growable: false);
    }

    final rawPeers = json['peers'];
    final peers = rawPeers is List
        ? rawPeers
              .whereType<Map>()
              .map(
                (item) => TailscalePeerSnapshot.fromJson(
                  Map<String, Object?>.from(item),
                ),
              )
              .toList(growable: false)
        : const <TailscalePeerSnapshot>[];

    final started = json['started'] as bool? ?? false;
    final backendState = json['backendState'] as String? ?? '';
    final authUrl = (json['authUrl'] as String? ?? '').trim();
    final identityConflict = json['identityConflict'] as bool? ?? false;
    var parsedAuthState = TailscaleAuthState.fromWire(
      json['authState'] as String?,
    );
    if (parsedAuthState == TailscaleAuthState.unknown) {
      if (identityConflict) {
        parsedAuthState = TailscaleAuthState.identityConflict;
      } else if (!started) {
        parsedAuthState = TailscaleAuthState.offline;
      } else if (backendState.toLowerCase() == 'running') {
        parsedAuthState = TailscaleAuthState.authorized;
      } else if (backendState.toLowerCase() == 'needslogin') {
        parsedAuthState = TailscaleAuthState.needsLogin;
      } else if (backendState.toLowerCase() == 'needsmachineauth') {
        parsedAuthState = TailscaleAuthState.authorizing;
      }
    }
    final needsLogin =
        json['needsLogin'] as bool? ??
        (parsedAuthState == TailscaleAuthState.needsLogin ||
            parsedAuthState == TailscaleAuthState.authorizing);

    return TailscaleStatusResult(
      available: json['available'] as bool? ?? false,
      proxyName: json['proxyName'] as String? ?? '',
      proxyNames: stringList('proxyNames'),
      started: started,
      backendState: backendState,
      authState: parsedAuthState,
      needsLogin: needsLogin,
      authUrl: authUrl,
      stateDir: json['stateDir'] as String? ?? '',
      selfIps: stringList('selfIps'),
      health: stringList('health'),
      sharedStateDirConflict: json['sharedStateDirConflict'] as bool? ?? false,
      identityConflict: identityConflict,
      identityConflictReason: json['identityConflictReason'] as String? ?? '',
      peers: peers,
    );
  }

  TailscaleAuthState get effectiveAuthState {
    if (identityConflict) {
      return TailscaleAuthState.identityConflict;
    }
    if (authState != TailscaleAuthState.unknown) {
      return authState;
    }
    if (!started) {
      return TailscaleAuthState.offline;
    }
    final lower = backendState.trim().toLowerCase();
    if (lower == 'running') {
      return TailscaleAuthState.authorized;
    }
    if (lower == 'needslogin') {
      return TailscaleAuthState.needsLogin;
    }
    if (lower == 'needsmachineauth') {
      return TailscaleAuthState.authorizing;
    }
    if (authUrl.trim().isNotEmpty) {
      return TailscaleAuthState.needsLogin;
    }
    return TailscaleAuthState.unknown;
  }

  bool get requiresAuthorization {
    final effective = effectiveAuthState;
    return effective == TailscaleAuthState.needsLogin ||
        effective == TailscaleAuthState.authorizing;
  }

  bool isSelfIp(String ip) {
    final normalized = ip.trim();
    return normalized.isNotEmpty && selfIps.contains(normalized);
  }

  List<TailscalePeerSnapshot> get remotePeers {
    return peers
        .where(
          (peer) =>
              peer.primaryIp.isNotEmpty &&
              !peer.tailscaleIps.any(selfIps.contains),
        )
        .toList(growable: false);
  }

  TailscalePeerSnapshot? findPeerByIp(String targetIp) {
    final normalized = targetIp.trim();
    if (normalized.isEmpty) {
      return null;
    }
    for (final peer in peers) {
      if (peer.tailscaleIps.contains(normalized)) {
        return peer;
      }
    }
    return null;
  }
}

@immutable
class TailscalePingResult {
  final String proxyName;
  final String ip;
  final String endpoint;
  final bool isIpv6Endpoint;
  final int derpRegionId;
  final String derpRegionCode;
  final double latencyMs;
  final bool isDirectCandidate;
  final String err;

  const TailscalePingResult({
    this.proxyName = '',
    this.ip = '',
    this.endpoint = '',
    this.isIpv6Endpoint = false,
    this.derpRegionId = 0,
    this.derpRegionCode = '',
    this.latencyMs = 0,
    this.isDirectCandidate = false,
    this.err = '',
  });

  factory TailscalePingResult.fromJson(Map<String, Object?> json) {
    final rawLatency = json['latencyMs'];
    return TailscalePingResult(
      proxyName: json['proxyName'] as String? ?? '',
      ip: json['ip'] as String? ?? '',
      endpoint: json['endpoint'] as String? ?? '',
      isIpv6Endpoint: json['isIpv6Endpoint'] as bool? ?? false,
      derpRegionId: (json['derpRegionId'] as num?)?.toInt() ?? 0,
      derpRegionCode: json['derpRegionCode'] as String? ?? '',
      latencyMs: rawLatency is num ? rawLatency.toDouble() : 0,
      isDirectCandidate: json['isDirectCandidate'] as bool? ?? false,
      err: json['err'] as String? ?? '',
    );
  }

  bool get isIpv6Direct => err.isEmpty && derpRegionId == 0 && isIpv6Endpoint;

  bool get isIpv4Direct =>
      err.isEmpty &&
      derpRegionId == 0 &&
      endpoint.isNotEmpty &&
      !isIpv6Endpoint;

  bool get isDerp =>
      err.isEmpty && (derpRegionId > 0 || derpRegionCode.isNotEmpty);

  bool get isTimeout {
    if (err.isEmpty) {
      return false;
    }
    final lower = err.toLowerCase();
    return lower.contains('timeout') ||
        lower.contains('timed out') ||
        lower.contains('deadline exceeded');
  }
}
