# typed: strict
# frozen_string_literal: true

require "skir"
require "sorbet-runtime"
require_relative "types"

module SkirRpc
  # Serving status string reported by SkirRPC's built-in health service
  # (`"SERVING"`, `"NOT_SERVING"`, `"UNKNOWN"`, or `"SERVICE_UNKNOWN"`).
  ServingStatus = T.type_alias { String }

  module HealthStatus
    SERVING = T.let("SERVING", String)
    NOT_SERVING = T.let("NOT_SERVING", String)
    UNKNOWN = T.let("UNKNOWN", String)
    SERVICE_UNKNOWN = T.let("SERVICE_UNKNOWN", String)
  end

  # Built-in Health Check unary method (`service_name: String -> ServingStatus`).
  # Method number `-1` is reserved for SkirRPC health checks.
  HealthCheckMethod = T.let(
    Skir::Method.new(
      name: "skir.health.Check",
      number: -1,
      request_serializer: Skir.primitive_serializer("string"),
      response_serializer: Skir.primitive_serializer("string"),
      doc: "Checks the serving health status of a named service (or '' for the overall server)."
    ),
    Skir::Method[String, String]
  )

  # Built-in Health Watch response-streaming method
  # (`service_name: String -> stream ServingStatus`).
  # Method number `-2` is reserved for SkirRPC health watches; immediately emits
  # the current status and streams updates whenever health changes.
  HealthWatchMethod = T.let(
    Skir::ResponseStreamingMethod.new(
      name: "skir.health.Watch",
      number: -2,
      request_serializer: Skir.primitive_serializer("string"),
      response_serializer: Skir.primitive_serializer("string"),
      doc: "Streams serving health status updates for a named service (or '' for the overall server)."
    ),
    Skir::ResponseStreamingMethod[String, String]
  )

  # Thread-safe per-service health registry notifying active `HealthWatch` streams.
  class HealthRegistry
    extend T::Sig

    sig { void }
    def initialize
      @mutex = T.let(Mutex.new, Mutex)
      @statuses = T.let({ "" => HealthStatus::SERVING }, T::Hash[String, ServingStatus])
      @watchers = T.let({}, T::Hash[String, T::Hash[Integer, T.proc.params(arg0: ServingStatus).void]])
      @next_watcher_id = T.let(0, Integer)
    end

    sig { params(service: String, status: ServingStatus).void }
    def set_status(service, status)
      listeners = T.let([], T::Array[T.proc.params(arg0: ServingStatus).void])
      @mutex.synchronize do
        @statuses[service] = status
        bucket = @watchers[service]
        listeners = bucket.values if bucket
      end
      listeners.each do |fn|
        fn.call(status)
      rescue StandardError
        nil
      end
    end

    sig { params(service: String).returns(T.nilable(ServingStatus)) }
    def get_status(service)
      @mutex.synchronize { @statuses[service] }
    end

    sig { params(service: String).returns(ServingStatus) }
    def handle_check(service)
      status = get_status(service)
      if status.nil?
        raise Skir::RpcError.new("not_found", "Unknown health service '#{service}'")
      end

      status
    end

    sig { params(service: String, cancel_token: CancelToken).returns(T::Enumerable[ServingStatus]) }
    def handle_watch(service, cancel_token)
      queue = StreamQueue[ServingStatus].new
      return Enumerator.new { |_y| } if cancel_token.cancelled?

      watcher_id = T.let(0, Integer)
      last_sent = T.let("", ServingStatus)

      @mutex.synchronize do
        initial = @statuses[service] || HealthStatus::SERVICE_UNKNOWN
        last_sent = initial
        queue.push_nonblock(initial)

        @next_watcher_id += 1
        watcher_id = @next_watcher_id
        bucket = (@watchers[service] ||= {})
        bucket[watcher_id] = lambda do |next_status|
          should_push = T.let(false, T::Boolean)
          @mutex.synchronize do
            if next_status != last_sent
              last_sent = next_status
              should_push = true
            end
          end
          queue.push_nonblock(next_status) if should_push
        end
      end

      unsub_cancel = cancel_token.add_callback do
        remove_watcher(service, watcher_id)
        queue.close
      end

      Enumerator.new do |yielder|
        begin
          queue.each do |status|
            break if cancel_token.cancelled?

            yielder << status
          end
        ensure
          unsub_cancel.call
          remove_watcher(service, watcher_id)
          queue.close
        end
      end
    end

    private

    sig { params(service: String, watcher_id: Integer).void }
    def remove_watcher(service, watcher_id)
      @mutex.synchronize do
        bucket = @watchers[service]
        if bucket
          bucket.delete(watcher_id)
          @watchers.delete(service) if bucket.empty?
        end
      end
    end
  end
end
