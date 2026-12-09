import SkirClient

/// Health serving status returned by built-in SkirRPC health checking (`Check`, `Watch`, `/healthz`).
public enum ServingStatus: String, Sendable, CaseIterable, Hashable, CustomStringConvertible {
  case unknown = "UNKNOWN"
  case serving = "SERVING"
  case notServing = "NOT_SERVING"
  case serviceUnknown = "SERVICE_UNKNOWN"

  public var description: String { rawValue }

  public static func parse(_ raw: String) -> ServingStatus {
    ServingStatus(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
      ?? .unknown
  }
}

/// Built-in unary health check method (`number = -1`).
public let healthCheckMethod = Method<String, String>(
  name: "skir.health.Check",
  number: -1,
  requestSerializer: Serializers.string,
  responseSerializer: Serializers.string,
  doc: "Built-in SkirRPC health check method."
)

/// Built-in streaming health watch method (`number = -2`).
public let healthWatchMethod = ResponseStreamingMethod<String, String>(
  name: "skir.health.Watch",
  number: -2,
  requestSerializer: Serializers.string,
  responseSerializer: Serializers.string,
  doc: "Built-in SkirRPC health watch method."
)
