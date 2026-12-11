# typed: strict
# frozen_string_literal: true

# Ruby HTTP/2 SkirRPC client (`SkirRpc::StreamingRpcClient` from `skir-rpc`).
#
# Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal:
#   bundle exec ruby standalone_server.rb
#
# Then run:
#   bundle exec ruby streaming_client.rb

require "sorbet-runtime"
require "skir"
require "skir_rpc"
require_relative "skirout/service_skir"
require_relative "skirout/user_skir"

service_url = ENV.fetch("SKIR_URL", "http://127.0.0.1:8787/myapi")

client = SkirRpc::StreamingRpcClient.new(
  service_url,
  headers: { "x-client-name" => "ruby-h2-client" },
  request_compression: "gzip",
  default_timeout_secs: 5.0
)

begin
  # 1. Built-in health check
  health = client.check_health("users")
  puts "1. Health status of 'users': #{health}"

  # 2. Unary RPCs with response headers & trailers
  total_users_trailer = T.let("?", String)
  client.invoke_remote(
    Skirout::ServiceSkir::AddUser,
    Skirout::ServiceSkir::AddUserRequest.new(user: Skirout::UserSkir::TARZAN),
    on_headers: lambda do |headers|
      puts "2. AddUser handled by: #{headers.get('x-handled-by') || '?'}"
    end,
    on_trailers: lambda do |trailers|
      total_users_trailer = (trailers.get("x-total-users") || "?").to_s
    end
  )

  fetched = client.invoke_remote(
    Skirout::ServiceSkir::GetUser,
    Skirout::ServiceSkir::GetUserRequest.new(user_id: Skirout::UserSkir::TARZAN.user_id)
  )
  fetched_name = fetched.user&.name
  puts "   Retrieved user: #{fetched_name} (total users trailer: #{total_users_trailer})"

  # 3. Structured `Skir::RpcError` with JSON detail payload
  begin
    client.invoke_remote(
      Skirout::ServiceSkir::AddUser,
      Skirout::ServiceSkir::AddUserRequest.new(
        user: Skirout::UserSkir::User.partial(user_id: 0, name: "Invalid")
      )
    )
  rescue Skir::RpcError => e
    raise unless e.code == "invalid_argument"

    detail = e.detail.empty? ? nil : Skirout::ServiceSkir::InvalidUserDetail.serializer.from_json_code(e.detail)
    puts "3. Caught expected #{e.code}: \"#{e.message}\" -> " \
         "detail: field='#{detail&.field}', reason='#{detail&.reason}'"
  end

  # 4. Request-streaming RPC (`BatchAddUsers`)
  # Option A: pass an Enumerable directly to `invoke_remote`
  summary1 = client.invoke_remote(
    Skirout::ServiceSkir::BatchAddUsers,
    [
      Skirout::UserSkir::User.partial(user_id: 10, name: "Jane Porter"),
      Skirout::UserSkir::User.partial(user_id: 11, name: "Professor Porter")
    ]
  )
  puts "4a. BatchAddUsers (enumerable): added #{summary1.added_count} users (#{summary1.user_ids.join(', ')})"

  # Option B: push messages imperatively with `open_stream`
  upload = T.cast(
    client.open_stream(Skirout::ServiceSkir::BatchAddUsers),
    SkirRpc::ClientWritableCall[Skirout::UserSkir::User, Skirout::ServiceSkir::BatchAddUsersSummary]
  )
  upload.write(Skirout::UserSkir::User.partial(user_id: 12, name: "Kala"))
  upload.write(Skirout::UserSkir::User.partial(user_id: 13, name: "Terk"))
  upload.end_stream
  summary2 = upload.response
  puts "4b. BatchAddUsers (open_stream): added #{summary2.added_count} users (#{summary2.user_ids.join(', ')})"

  # 5. Response-streaming RPC (`WatchUsers`)
  watch_call = client.invoke_remote(
    Skirout::ServiceSkir::WatchUsers,
    Skirout::ServiceSkir::WatchUsersRequest.new(include_existing: false)
  )
  watch_call.headers

  insert_thread = Thread.new do
    client.invoke_remote(
      Skirout::ServiceSkir::AddUser,
      Skirout::ServiceSkir::AddUserRequest.new(
        user: Skirout::UserSkir::User.partial(user_id: 99, name: "Tantor")
      )
    )
  end

  watch_call.each do |event|
    puts "5. WatchUsers live event: user ##{event.user.user_id} " \
         "(#{event.user.name}) added at #{event.added_at.iso8601}"
    # Breaking out of `.each` automatically sends HTTP/2 RST_STREAM(CANCEL)!
    break
  end
  insert_thread.join

  # 6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
  chat = T.cast(
    client.open_stream(Skirout::ServiceSkir::SupportChat),
    SkirRpc::BidiDuplexCall[Skirout::ServiceSkir::ChatMessage, Skirout::ServiceSkir::ChatMessage]
  )
  outgoing_messages = T.let(["Hi there!", "Are my users saved?"], T::Array[String])
  out_idx = 0

  chat.each do |reply|
    puts "6. SupportChat [#{reply.sender}]: #{reply.text}"
    if out_idx < outgoing_messages.length
      text = T.must(outgoing_messages[out_idx])
      out_idx += 1
      chat.write(Skirout::ServiceSkir::ChatMessage.new(sender: "alice", text: text))
    else
      chat.end_stream
    end
  end
ensure
  client.close
end
