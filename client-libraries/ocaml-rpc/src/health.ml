(** Built-in SkirRPC Health Service descriptors ([skir.health.Check] = -1,
    [skir.health.Watch] = -2) and {!serving_status}. *)

type serving_status =
  | Serving
  | Not_serving
  | Service_unknown
  | Unknown

let serving_status_to_string = function
  | Serving -> "SERVING"
  | Not_serving -> "NOT_SERVING"
  | Service_unknown -> "SERVICE_UNKNOWN"
  | Unknown -> "UNKNOWN"

let serving_status_of_string s =
  match String.uppercase_ascii (String.trim s) with
  | "SERVING" -> Serving
  | "NOT_SERVING" -> Not_serving
  | "SERVICE_UNKNOWN" -> Service_unknown
  | _ -> Unknown

let health_check_method : (string, string) Skir.Method.t =
  {
    name = "skir.health.Check";
    number = -1L;
    request_serializer = Skir.string_serializer;
    response_serializer = Skir.string_serializer;
    doc = "Built-in SkirRPC health check method.";
  }

let health_watch_method : (string, string) Skir.Response_streaming_method.t =
  {
    name = "skir.health.Watch";
    number = -2L;
    request_serializer = Skir.string_serializer;
    response_serializer = Skir.string_serializer;
    doc = "Built-in SkirRPC streaming health watch method.";
  }
