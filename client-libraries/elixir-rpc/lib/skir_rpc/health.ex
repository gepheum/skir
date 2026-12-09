defmodule SkirRpc.Health do
  @moduledoc """
  Built-in SkirRPC health-checking method descriptors (`skir.health.Check` and
  `skir.health.Watch`) and canonical serving status strings.
  """

  alias Skir.{Method, ResponseStreamingMethod}

  @serving "SERVING"
  @not_serving "NOT_SERVING"
  @unknown "UNKNOWN"
  @service_unknown "SERVICE_UNKNOWN"

  @type serving_status :: String.t()

  @doc "Service is healthy and accepting traffic."
  @spec serving() :: String.t()
  def serving, do: @serving

  @doc "Service is unhealthy or draining."
  @spec not_serving() :: String.t()
  def not_serving, do: @not_serving

  @doc "Service health is unknown."
  @spec unknown() :: String.t()
  def unknown, do: @unknown

  @doc "Requested service name is not registered (used by `Watch`)."
  @spec service_unknown() :: String.t()
  def service_unknown, do: @service_unknown

  @doc "Unary health-check method descriptor (`skir.health.Check`, number `-1`)."
  @spec health_check_method() :: Method.t()
  def health_check_method do
    %Method{
      name: "skir.health.Check",
      number: -1,
      doc: "Checks the serving status of a named service (\"\" for overall server health).",
      request: :string,
      response: :string
    }
  end

  @doc "Response-streaming health-watch method descriptor (`skir.health.Watch`, number `-2`)."
  @spec health_watch_method() :: ResponseStreamingMethod.t()
  def health_watch_method do
    %ResponseStreamingMethod{
      name: "skir.health.Watch",
      number: -2,
      doc: "Streams serving status updates for a named service.",
      request: :string,
      response: :string
    }
  end
end
