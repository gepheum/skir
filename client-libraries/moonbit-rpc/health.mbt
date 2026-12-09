///|
/// Canonical SkirRPC health-check serving status values.
#derive(Eq, Hash, Debug)
pub(all) enum ServingStatus {
  Unknown
  Serving
  NotServing
  ServiceUnknown
}

///|
/// Converts a `ServingStatus` to its canonical wire string.
pub fn ServingStatus::to_string(self : ServingStatus) -> String {
  match self {
    Unknown => "UNKNOWN"
    Serving => "SERVING"
    NotServing => "NOT_SERVING"
    ServiceUnknown => "SERVICE_UNKNOWN"
  }
}

///|
/// Parses a wire string into a `ServingStatus`.
pub fn ServingStatus::from_string(s : String) -> ServingStatus {
  match s.trim().to_owned().to_upper() {
    "SERVING" => Serving
    "NOT_SERVING" => NotServing
    "SERVICE_UNKNOWN" => ServiceUnknown
    _ => Unknown
  }
}

///|
pub impl Show for ServingStatus with fn output(self, logger) {
  logger.write_string(self.to_string())
}

///|
/// Built-in unary health check method descriptor (`name = "skir.health.Check"`,
/// `number = -1`).
pub fn health_check_method() -> @client.Method[String, String] {
  {
    name: "skir.health.Check",
    number: -1,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Returns the current ServingStatus for a named service (or \"\" for overall server health).",
  }
}

///|
/// Built-in streaming health watch method descriptor (`name = "skir.health.Watch"`,
/// `number = -2`).
pub fn health_watch_method() -> @client.ResponseStreamingMethod[String, String] {
  {
    name: "skir.health.Watch",
    number: -2,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Streams ServingStatus updates for a named service until cancelled.",
  }
}
