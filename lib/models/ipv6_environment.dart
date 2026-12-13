import 'package:flutter/foundation.dart' show immutable;

enum Ipv6EnvironmentStatus {
  unknown,
  available,
  ipv6Disabled,
  noPublicAddress,
  noDefaultRoute,
  udpUnreachable,
  timeout;

  static Ipv6EnvironmentStatus fromWire(String? raw) {
    return switch (raw?.trim()) {
      'available' => Ipv6EnvironmentStatus.available,
      'ipv6Disabled' => Ipv6EnvironmentStatus.ipv6Disabled,
      'noPublicAddress' => Ipv6EnvironmentStatus.noPublicAddress,
      'noDefaultRoute' => Ipv6EnvironmentStatus.noDefaultRoute,
      'udpUnreachable' => Ipv6EnvironmentStatus.udpUnreachable,
      'timeout' => Ipv6EnvironmentStatus.timeout,
      _ => Ipv6EnvironmentStatus.unknown,
    };
  }

  bool get isConfirmedUnavailable => switch (this) {
    Ipv6EnvironmentStatus.ipv6Disabled ||
    Ipv6EnvironmentStatus.noPublicAddress ||
    Ipv6EnvironmentStatus.noDefaultRoute ||
    Ipv6EnvironmentStatus.udpUnreachable => true,
    Ipv6EnvironmentStatus.unknown ||
    Ipv6EnvironmentStatus.available ||
    Ipv6EnvironmentStatus.timeout => false,
  };

  bool get isAvailable => this == Ipv6EnvironmentStatus.available;
}

@immutable
class Ipv6EnvironmentResult {
  final Ipv6EnvironmentStatus status;
  final bool hasSystemIpv6;
  final bool hasPublicIpv6;
  final bool hasDefaultRoute;
  final bool udpReachable;
  final List<String> publicAddresses;
  final List<String> physicalInterfaces;
  final List<String> ignoredVirtualInterfaces;
  final double? latencyMs;
  final String detail;
  final DateTime? checkedAt;

  const Ipv6EnvironmentResult({
    this.status = Ipv6EnvironmentStatus.unknown,
    this.hasSystemIpv6 = false,
    this.hasPublicIpv6 = false,
    this.hasDefaultRoute = false,
    this.udpReachable = false,
    this.publicAddresses = const [],
    this.physicalInterfaces = const [],
    this.ignoredVirtualInterfaces = const [],
    this.latencyMs,
    this.detail = '',
    this.checkedAt,
  });

  factory Ipv6EnvironmentResult.fromJson(Map<String, Object?> json) {
    List<String> stringList(String key) {
      final raw = json[key];
      if (raw is! List) {
        return const [];
      }
      return raw.whereType<String>().toList(growable: false);
    }

    final rawLatency = json['latencyMs'];
    return Ipv6EnvironmentResult(
      status: Ipv6EnvironmentStatus.fromWire(json['status'] as String?),
      hasSystemIpv6: json['hasSystemIpv6'] as bool? ?? false,
      hasPublicIpv6: json['hasPublicIpv6'] as bool? ?? false,
      hasDefaultRoute: json['hasDefaultRoute'] as bool? ?? false,
      udpReachable: json['udpReachable'] as bool? ?? false,
      publicAddresses: stringList('publicAddresses'),
      physicalInterfaces: stringList('physicalInterfaces'),
      ignoredVirtualInterfaces: stringList('ignoredVirtualInterfaces'),
      latencyMs: rawLatency is num && rawLatency > 0
          ? rawLatency.toDouble()
          : null,
      detail: json['detail'] as String? ?? '',
      checkedAt: DateTime.now(),
    );
  }
}
