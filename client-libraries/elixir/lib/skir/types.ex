defmodule Skir.Unknown do
  @moduledoc "Preserved data whose type is unknown to this schema version. Treat as opaque."
  @enforce_keys [:format, :value]
  defstruct [:format, :value]
  @type t :: %__MODULE__{format: :dense | :binary, value: term()}
end

defmodule Skir.Method do
  @moduledoc """
  Descriptor for a unary SkirRPC method (single request -> single response).

  Fields:
  - `:name` — method name as declared in the `.skir` schema.
  - `:number` — stable integer identifier for the method used on the wire for rename-proof routing.
  - `:doc` — optional documentation string from the `.skir` schema.
  - `:request` — `Skir.type()` for encoding/decoding the request payload.
  - `:response` — `Skir.type()` for encoding/decoding the response payload.
  - `:request_stream` — always `false`.
  - `:response_stream` — always `false`.
  """
  @enforce_keys [:name, :number, :request, :response]
  defstruct [
    :name,
    :number,
    :doc,
    :request,
    :response,
    request_stream: false,
    response_stream: false
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          number: integer(),
          doc: String.t() | nil,
          request: Skir.type(),
          response: Skir.type(),
          request_stream: false,
          response_stream: false
        }
end

defmodule Skir.ResponseStreamingMethod do
  @moduledoc """
  Descriptor for a server-streaming (response-streaming) SkirRPC method
  (single request -> stream of responses).

  Fields:
  - `:name` — method name as declared in the `.skir` schema.
  - `:number` — stable integer identifier for the method used on the wire for rename-proof routing.
  - `:doc` — optional documentation string from the `.skir` schema.
  - `:request` — `Skir.type()` for encoding/decoding the request payload.
  - `:response` — `Skir.type()` for encoding/decoding each response item.
  - `:request_stream` — always `false`.
  - `:response_stream` — always `true`.
  """
  @enforce_keys [:name, :number, :request, :response]
  defstruct [
    :name,
    :number,
    :doc,
    :request,
    :response,
    request_stream: false,
    response_stream: true
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          number: integer(),
          doc: String.t() | nil,
          request: Skir.type(),
          response: Skir.type(),
          request_stream: false,
          response_stream: true
        }
end

defmodule Skir.RequestStreamingMethod do
  @moduledoc """
  Descriptor for a client-streaming (request-streaming) SkirRPC method
  (stream of requests -> single response).

  Fields:
  - `:name` — method name as declared in the `.skir` schema.
  - `:number` — stable integer identifier for the method used on the wire for rename-proof routing.
  - `:doc` — optional documentation string from the `.skir` schema.
  - `:request` — `Skir.type()` for encoding/decoding each request item.
  - `:response` — `Skir.type()` for encoding/decoding the response payload.
  - `:request_stream` — always `true`.
  - `:response_stream` — always `false`.
  """
  @enforce_keys [:name, :number, :request, :response]
  defstruct [
    :name,
    :number,
    :doc,
    :request,
    :response,
    request_stream: true,
    response_stream: false
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          number: integer(),
          doc: String.t() | nil,
          request: Skir.type(),
          response: Skir.type(),
          request_stream: true,
          response_stream: false
        }
end

defmodule Skir.BidiStreamingMethod do
  @moduledoc """
  Descriptor for a bidirectional-streaming SkirRPC method
  (stream of requests -> stream of responses).

  Fields:
  - `:name` — method name as declared in the `.skir` schema.
  - `:number` — stable integer identifier for the method used on the wire for rename-proof routing.
  - `:doc` — optional documentation string from the `.skir` schema.
  - `:request` — `Skir.type()` for encoding/decoding each request item.
  - `:response` — `Skir.type()` for encoding/decoding each response item.
  - `:request_stream` — always `true`.
  - `:response_stream` — always `true`.
  """
  @enforce_keys [:name, :number, :request, :response]
  defstruct [
    :name,
    :number,
    :doc,
    :request,
    :response,
    request_stream: true,
    response_stream: true
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          number: integer(),
          doc: String.t() | nil,
          request: Skir.type(),
          response: Skir.type(),
          request_stream: true,
          response_stream: true
        }
end

defmodule Skir.AnyMethod do
  @moduledoc """
  Type and helpers covering all four SkirRPC method descriptor structs:
  `Skir.Method`, `Skir.ResponseStreamingMethod`, `Skir.RequestStreamingMethod`,
  and `Skir.BidiStreamingMethod`.
  """

  @type t ::
          Skir.Method.t()
          | Skir.ResponseStreamingMethod.t()
          | Skir.RequestStreamingMethod.t()
          | Skir.BidiStreamingMethod.t()

  @type cardinality :: :unary | :response_streaming | :request_streaming | :bidi_streaming

  @doc "Returns `true` if `term` is any of the four SkirRPC method descriptor structs."
  @spec method?(term()) :: boolean()
  def method?(%Skir.Method{}), do: true
  def method?(%Skir.ResponseStreamingMethod{}), do: true
  def method?(%Skir.RequestStreamingMethod{}), do: true
  def method?(%Skir.BidiStreamingMethod{}), do: true
  def method?(_), do: false

  @doc "Returns `true` if the method streams requests."
  @spec request_stream?(t()) :: boolean()
  def request_stream?(%Skir.Method{}), do: false
  def request_stream?(%Skir.ResponseStreamingMethod{}), do: false
  def request_stream?(%Skir.RequestStreamingMethod{}), do: true
  def request_stream?(%Skir.BidiStreamingMethod{}), do: true

  @doc "Returns `true` if the method streams responses."
  @spec response_stream?(t()) :: boolean()
  def response_stream?(%Skir.Method{}), do: false
  def response_stream?(%Skir.ResponseStreamingMethod{}), do: true
  def response_stream?(%Skir.RequestStreamingMethod{}), do: false
  def response_stream?(%Skir.BidiStreamingMethod{}), do: true

  @doc "Returns the streaming cardinality atom for the method descriptor."
  @spec cardinality(t()) :: cardinality()
  def cardinality(%Skir.Method{}), do: :unary
  def cardinality(%Skir.ResponseStreamingMethod{}), do: :response_streaming
  def cardinality(%Skir.RequestStreamingMethod{}), do: :request_streaming
  def cardinality(%Skir.BidiStreamingMethod{}), do: :bidi_streaming
end
