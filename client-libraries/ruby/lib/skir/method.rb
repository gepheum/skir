# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Skir
  class Serializer
    extend T::Sig
    extend T::Generic

    Elem = type_member
  end

  # Identifies a non-streaming (unary) procedure (`Request -> Response`) on both
  # the client side and the server side.
  class Method
    extend T::Sig
    extend T::Generic

    Request = type_member
    Response = type_member

    # Name of the procedure as specified in the `.skir` file.
    sig { returns(String) }
    attr_reader :name

    # A number which uniquely identifies this procedure.
    sig { returns(Integer) }
    attr_reader :number

    # Serializer of request objects.
    sig { returns(Serializer[Request]) }
    attr_reader :request_serializer

    # Serializer of response objects.
    sig { returns(Serializer[Response]) }
    attr_reader :response_serializer

    # Documentation for this procedure, specified as doc comments in the `.skir`
    # file. May be empty.
    sig { returns(String) }
    attr_reader :doc

    # Whether requests are streamed (`false` for unary methods).
    sig { returns(T::Boolean) }
    attr_reader :request_stream

    # Whether responses are streamed (`false` for unary methods).
    sig { returns(T::Boolean) }
    attr_reader :response_stream

    sig do
      params(
        name: String,
        number: Integer,
        request_serializer: Serializer[Request],
        response_serializer: Serializer[Response],
        doc: String
      ).void
    end
    def initialize(name:, number:, request_serializer:, response_serializer:, doc: "")
      @name = T.let(name.dup.freeze, String)
      @number = T.let(number, Integer)
      @request_serializer = T.let(request_serializer, Serializer[Request])
      @response_serializer = T.let(response_serializer, Serializer[Response])
      @doc = T.let(doc.dup.freeze, String)
      @request_stream = T.let(false, T::Boolean)
      @response_stream = T.let(false, T::Boolean)
      freeze
    end
  end

  # Identifies a response-streaming procedure (`Request -> stream Response`).
  #
  # Supported by SkirRPC (`skir-rpc`).
  class ResponseStreamingMethod
    extend T::Sig
    extend T::Generic

    Request = type_member
    Response = type_member

    # Name of the procedure as specified in the `.skir` file.
    sig { returns(String) }
    attr_reader :name

    # A number which uniquely identifies this procedure.
    sig { returns(Integer) }
    attr_reader :number

    # Serializer of request objects.
    sig { returns(Serializer[Request]) }
    attr_reader :request_serializer

    # Serializer of individual response stream items.
    sig { returns(Serializer[Response]) }
    attr_reader :response_serializer

    # Documentation for this procedure, specified as doc comments in the `.skir`
    # file. May be empty.
    sig { returns(String) }
    attr_reader :doc

    # Whether requests are streamed (`false` for response-streaming methods).
    sig { returns(T::Boolean) }
    attr_reader :request_stream

    # Whether responses are streamed (`true` for response-streaming methods).
    sig { returns(T::Boolean) }
    attr_reader :response_stream

    sig do
      params(
        name: String,
        number: Integer,
        request_serializer: Serializer[Request],
        response_serializer: Serializer[Response],
        doc: String
      ).void
    end
    def initialize(name:, number:, request_serializer:, response_serializer:, doc: "")
      @name = T.let(name.dup.freeze, String)
      @number = T.let(number, Integer)
      @request_serializer = T.let(request_serializer, Serializer[Request])
      @response_serializer = T.let(response_serializer, Serializer[Response])
      @doc = T.let(doc.dup.freeze, String)
      @request_stream = T.let(false, T::Boolean)
      @response_stream = T.let(true, T::Boolean)
      freeze
    end
  end

  # Identifies a request-streaming procedure (`stream Request -> Response`).
  #
  # Supported by SkirRPC (`skir-rpc`).
  class RequestStreamingMethod
    extend T::Sig
    extend T::Generic

    Request = type_member
    Response = type_member

    # Name of the procedure as specified in the `.skir` file.
    sig { returns(String) }
    attr_reader :name

    # A number which uniquely identifies this procedure.
    sig { returns(Integer) }
    attr_reader :number

    # Serializer of individual request stream items.
    sig { returns(Serializer[Request]) }
    attr_reader :request_serializer

    # Serializer of response objects.
    sig { returns(Serializer[Response]) }
    attr_reader :response_serializer

    # Documentation for this procedure, specified as doc comments in the `.skir`
    # file. May be empty.
    sig { returns(String) }
    attr_reader :doc

    # Whether requests are streamed (`true` for request-streaming methods).
    sig { returns(T::Boolean) }
    attr_reader :request_stream

    # Whether responses are streamed (`false` for request-streaming methods).
    sig { returns(T::Boolean) }
    attr_reader :response_stream

    sig do
      params(
        name: String,
        number: Integer,
        request_serializer: Serializer[Request],
        response_serializer: Serializer[Response],
        doc: String
      ).void
    end
    def initialize(name:, number:, request_serializer:, response_serializer:, doc: "")
      @name = T.let(name.dup.freeze, String)
      @number = T.let(number, Integer)
      @request_serializer = T.let(request_serializer, Serializer[Request])
      @response_serializer = T.let(response_serializer, Serializer[Response])
      @doc = T.let(doc.dup.freeze, String)
      @request_stream = T.let(true, T::Boolean)
      @response_stream = T.let(false, T::Boolean)
      freeze
    end
  end

  # Identifies a bidirectional-streaming procedure (`stream Request -> stream Response`).
  #
  # Supported by SkirRPC (`skir-rpc`).
  class BidiStreamingMethod
    extend T::Sig
    extend T::Generic

    Request = type_member
    Response = type_member

    # Name of the procedure as specified in the `.skir` file.
    sig { returns(String) }
    attr_reader :name

    # A number which uniquely identifies this procedure.
    sig { returns(Integer) }
    attr_reader :number

    # Serializer of individual request stream items.
    sig { returns(Serializer[Request]) }
    attr_reader :request_serializer

    # Serializer of individual response stream items.
    sig { returns(Serializer[Response]) }
    attr_reader :response_serializer

    # Documentation for this procedure, specified as doc comments in the `.skir`
    # file. May be empty.
    sig { returns(String) }
    attr_reader :doc

    # Whether requests are streamed (`true` for bidirectional-streaming methods).
    sig { returns(T::Boolean) }
    attr_reader :request_stream

    # Whether responses are streamed (`true` for bidirectional-streaming methods).
    sig { returns(T::Boolean) }
    attr_reader :response_stream

    sig do
      params(
        name: String,
        number: Integer,
        request_serializer: Serializer[Request],
        response_serializer: Serializer[Response],
        doc: String
      ).void
    end
    def initialize(name:, number:, request_serializer:, response_serializer:, doc: "")
      @name = T.let(name.dup.freeze, String)
      @number = T.let(number, Integer)
      @request_serializer = T.let(request_serializer, Serializer[Request])
      @response_serializer = T.let(response_serializer, Serializer[Response])
      @doc = T.let(doc.dup.freeze, String)
      @request_stream = T.let(true, T::Boolean)
      @response_stream = T.let(true, T::Boolean)
      freeze
    end
  end

  # Union of unary and streaming RPC procedure descriptors.
  AnyMethod = T.type_alias do
    T.any(
      Method[T.untyped, T.untyped],
      ResponseStreamingMethod[T.untyped, T.untyped],
      RequestStreamingMethod[T.untyped, T.untyped],
      BidiStreamingMethod[T.untyped, T.untyped]
    )
  end
end
