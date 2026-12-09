import 'dart:async';

import 'package:skir_client/skir_client.dart';

/// Health status values returned by SkirRPC health checking.
enum ServingStatus {
  /// The service is healthy and serving traffic.
  serving('SERVING'),

  /// The service is currently not serving traffic (e.g. shutting down).
  notServing('NOT_SERVING'),

  /// Health status is unknown.
  unknown('UNKNOWN'),

  /// The requested service name is not registered (emitted by `Watch`).
  serviceUnknown('SERVICE_UNKNOWN');

  /// Canonical wire string representation.
  final String wireValue;

  const ServingStatus(this.wireValue);

  /// Parses a wire string into a [ServingStatus].
  static ServingStatus fromWireValue(String value) {
    switch (value.trim().toUpperCase()) {
      case 'SERVING':
        return ServingStatus.serving;
      case 'NOT_SERVING':
        return ServingStatus.notServing;
      case 'SERVICE_UNKNOWN':
        return ServingStatus.serviceUnknown;
      case 'UNKNOWN':
      default:
        return ServingStatus.unknown;
    }
  }
}

/// Built-in unary health check method (`skir.health.Check`, number `-1`).
final Method<String, String> healthCheckMethod = Method<String, String>(
  'skir.health.Check',
  -1,
  Serializers.string,
  Serializers.string,
  'Checks the serving status of a service (empty string for overall server health).',
);

/// Built-in streaming health watch method (`skir.health.Watch`, number `-2`).
final ResponseStreamingMethod<String, String> healthWatchMethod =
    ResponseStreamingMethod<String, String>(
      'skir.health.Watch',
      -2,
      Serializers.string,
      Serializers.string,
      'Watches serving status changes for a service.',
    );

/// Manages per-service health statuses and notifies active watchers.
final class HealthRegistry {
  final Map<String, ServingStatus> _statuses = <String, ServingStatus>{
    '': ServingStatus.serving,
  };
  final Map<String, Set<StreamController<ServingStatus>>> _watchers =
      <String, Set<StreamController<ServingStatus>>>{};

  /// Gets the registered status for [service], or `null` if unregistered.
  ServingStatus? getStatus(String service) => _statuses[service];

  /// Sets the status for [service] and notifies watchers if changed.
  void setStatus(String service, ServingStatus status) {
    final prev = _statuses[service];
    _statuses[service] = status;
    if (prev == status) return;
    final listeners = _watchers[service];
    if (listeners != null) {
      for (final controller in List<StreamController<ServingStatus>>.of(
        listeners,
      )) {
        if (!controller.isClosed) {
          controller.add(status);
        }
      }
    }
  }

  /// Watches status updates for [service], immediately emitting the current
  /// status (or [ServingStatus.serviceUnknown] if unregistered) and subsequent
  /// deduplicated changes.
  Stream<ServingStatus> watch(String service) {
    late final StreamController<ServingStatus> controller;
    controller = StreamController<ServingStatus>(
      onListen: () {
        final current = _statuses[service] ?? ServingStatus.serviceUnknown;
        controller.add(current);
        _watchers
            .putIfAbsent(service, () => <StreamController<ServingStatus>>{})
            .add(controller);
      },
      onCancel: () {
        final set = _watchers[service];
        if (set != null) {
          set.remove(controller);
          if (set.isEmpty) {
            _watchers.remove(service);
          }
        }
      },
    );
    return controller.stream;
  }

  /// Closes all active watcher streams.
  void closeAll() {
    for (final set in _watchers.values) {
      for (final controller in set) {
        if (!controller.isClosed) {
          controller.close();
        }
      }
    }
    _watchers.clear();
  }
}
