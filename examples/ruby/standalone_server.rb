# typed: strict
# frozen_string_literal: true

# Standalone HTTP/2 + HTTP/1.1 SkirRPC server (`SkirRpc::RpcServer` from `skir-rpc`),
# backward-compatible with HTTP/1.1 clients (`Skir::SimpleRpcClient` / `Skir::ServiceClient`).
#
# Run with:
#   bundle exec ruby standalone_server.rb
#
# Then in another terminal try either:
#   bundle exec ruby streaming_client.rb  # `StreamingRpcClient` (HTTP/2, all 4 modes)
#   bundle exec ruby simple_client.rb     # `SimpleRpcClient` (HTTP/1.1 unary client)

require "sorbet-runtime"
require "skir"
require "skir_rpc"
require_relative "skirout/service_skir"
require_relative "skirout/user_skir"

module UserRpcExample
  extend T::Sig

  class AuthContext < T::Struct
    const :caller_name, String
  end

  sig { params(quiet: T::Boolean).returns(SkirRpc::RpcServer[AuthContext]) }
  def self.create_user_rpc_server(quiet: false)
    mutex = Mutex.new
    users = T.let({}, T::Hash[Integer, Skirout::UserSkir::User])
    watchers = T.let({}, T::Hash[Integer, Thread::Queue])
    next_watcher_id = 0

    store_user = lambda do |user|
      if user.user_id <= 0
        raise Skir::RpcError.new(
          :invalid_argument,
          "Invalid user_id: #{user.user_id}",
          detail: Skirout::ServiceSkir::InvalidUserDetail.serializer.to_json_code(
            Skirout::ServiceSkir::InvalidUserDetail.new(
              field: "user_id",
              reason: "user_id must be a positive integer"
            )
          )
        )
      end

      if user.name.strip.empty?
        raise Skir::RpcError.new(
          :invalid_argument,
          "User name must not be empty",
          detail: Skirout::ServiceSkir::InvalidUserDetail.serializer.to_json_code(
            Skirout::ServiceSkir::InvalidUserDetail.new(
              field: "name",
              reason: "name must not be empty"
            )
          )
        )
      end

      event = Skirout::ServiceSkir::UserAddedEvent.new(
        user: user,
        added_at: Time.now.utc
      )
      active_queues = T.let([], T::Array[Thread::Queue])
      total = 0
      mutex.synchronize do
        users[user.user_id] = user
        total = users.size
        active_queues = watchers.values
      end
      active_queues.each do |q|
        q << event
      rescue ClosedQueueError
        nil
      end
      total
    end

    server = SkirRpc::RpcServer[AuthContext].new(
      base_path: "/myapi",
      response_compression: "gzip",
      auth_extractor: lambda do |headers|
        AuthContext.new(caller_name: headers.get("x-client-name") || "anonymous")
      end
    )

    unless quiet
      server.use do |call, next_fn|
        Enumerator.new do |yielder|
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          begin
            next_fn.call(call.requests).each { |item| yielder << item }
          ensure
            elapsed_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000.0).round(1)
            puts "[#{call.context.protocol}] #{call.context.method.name} " \
                 "from '#{call.context.auth.caller_name}' finished in #{elapsed_ms}ms"
          end
        end
      end
    end

    # Report service-specific health (`check_health("users")`, `/myapi/healthz?service=users`).
    server.set_health_status("users", "SERVING")

    # 1. Unary: AddUser
    server.add_method(Skirout::ServiceSkir::AddUser) do |req, ctx|
      total = store_user.call(req.user)
      ctx.response_headers.set("x-handled-by", "rpc-server")
      ctx.response_trailers.set("x-total-users", total.to_s)
      Skirout::ServiceSkir::AddUserResponse::DEFAULT
    end

    # 2. Unary: GetUser
    server.add_method(Skirout::ServiceSkir::GetUser) do |req, ctx|
      ctx.response_headers.set("x-handled-by", "rpc-server")
      found = mutex.synchronize { users[req.user_id] }
      Skirout::ServiceSkir::GetUserResponse.new(user: found)
    end

    # 3. Response-streaming (push-writer style): WatchUsers
    server.add_method(
      Skirout::ServiceSkir::WatchUsers,
      SkirRpc.using_stream_writer do |req, writer, ctx|
        watch_req = T.cast(req, Skirout::ServiceSkir::WatchUsersRequest)
        ctx.response_headers.set("x-stream-mode", "live")
        ctx.flush_response_headers

        event_queue = Thread::Queue.new
        watcher_id = 0
        existing_snapshot = T.let([], T::Array[Skirout::UserSkir::User])
        mutex.synchronize do
          existing_snapshot = users.values if watch_req.include_existing
          next_watcher_id += 1
          watcher_id = next_watcher_id
          watchers[watcher_id] = event_queue
        end

        ctx.add_cancel_callback { event_queue.close }

        begin
          existing_snapshot.each do |existing|
            writer.write(
              Skirout::ServiceSkir::UserAddedEvent.new(
                user: existing,
                added_at: Time.now.utc
              )
            )
          end

          while (event = event_queue.pop)
            break if ctx.cancelled?

            writer.write(event)
          end
        ensure
          mutex.synchronize { watchers.delete(watcher_id) }
        end
      end
    )

    # 4. Request-streaming: BatchAddUsers
    server.add_method(Skirout::ServiceSkir::BatchAddUsers) do |requests, ctx|
      added_ids = T.let([], T::Array[Integer])
      requests.each do |user|
        store_user.call(user)
        added_ids << user.user_id
      end
      total = mutex.synchronize { users.size }
      ctx.response_trailers.set("x-total-users", total.to_s)
      Skirout::ServiceSkir::BatchAddUsersSummary.new(
        added_count: added_ids.length,
        user_ids: added_ids
      )
    end

    # 5. Full-duplex bidirectional streaming: SupportChat
    server.add_method(Skirout::ServiceSkir::SupportChat) do |messages, ctx|
      Enumerator.new do |yielder|
        yielder << Skirout::ServiceSkir::ChatMessage.new(
          sender: "bot",
          text: "Welcome #{ctx.auth.caller_name}! How can I help?"
        )
        messages.each do |incoming|
          known_users = mutex.synchronize { users.size }
          yielder << Skirout::ServiceSkir::ChatMessage.new(
            sender: "bot",
            text: "Echo to #{incoming.sender}: \"#{incoming.text}\" (currently #{known_users} users stored)"
          )
        end
      end
    end

    server
  end
end

if $PROGRAM_NAME == __FILE__
  server = UserRpcExample.create_user_rpc_server
  address = server.listen(port: 8787, host: "127.0.0.1")
  puts "SkirRPC standalone server listening at #{address.url}"
  puts "  - Skir Studio:  #{address.url}?studio"
  puts "  - Method list:  #{address.url}?list"
  puts "  - Health probe: #{address.url}/healthz?service=users"

  stop_queue = Thread::Queue.new
  trap("INT") { stop_queue << true }
  trap("TERM") { stop_queue << true }

  stop_queue.pop
  puts "\nDraining active RPCs and shutting down..."
  server.shutdown(grace_period_secs: 5.0)
end
