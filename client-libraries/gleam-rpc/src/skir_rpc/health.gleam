import gleam/string
import skir_client
import skir_client/method.{type Method, type ResponseStreamingMethod}

/// Health serving status returned by built-in SkirRPC health methods
/// (`skir.health.Check` and `skir.health.Watch`).
pub type ServingStatus {
  /// Health status is unknown.
  Unknown
  /// The service is healthy and serving requests.
  Serving
  /// The service is not currently serving requests (e.g. during graceful
  /// shutdown).
  NotServing
  /// The requested service name is not registered (returned by `Watch`).
  ServiceUnknown
}

/// Converts a `ServingStatus` to its canonical wire string.
pub fn serving_status_to_string(status: ServingStatus) -> String {
  case status {
    Unknown -> "UNKNOWN"
    Serving -> "SERVING"
    NotServing -> "NOT_SERVING"
    ServiceUnknown -> "SERVICE_UNKNOWN"
  }
}

/// Parses a canonical health wire string into a `ServingStatus`.
pub fn serving_status_from_string(raw: String) -> ServingStatus {
  case string.uppercase(string.trim(raw)) {
    "SERVING" -> Serving
    "NOT_SERVING" -> NotServing
    "SERVICE_UNKNOWN" -> ServiceUnknown
    _ -> Unknown
  }
}

/// Built-in unary health check method (`name = "skir.health.Check"`,
/// `number = -1`).
pub fn health_check_method() -> Method(String, String) {
  method.Method(
    name: "skir.health.Check",
    number: -1,
    doc: "Built-in SkirRPC health check method.",
    request_serializer: skir_client.string_serializer(),
    response_serializer: skir_client.string_serializer(),
  )
}

/// Built-in response-streaming health watch method (`name = "skir.health.Watch"`,
/// `number = -2`).
pub fn health_watch_method() -> ResponseStreamingMethod(String, String) {
  method.ResponseStreamingMethod(
    name: "skir.health.Watch",
    number: -2,
    doc: "Built-in SkirRPC health watch method.",
    request_serializer: skir_client.string_serializer(),
    response_serializer: skir_client.string_serializer(),
  )
}
