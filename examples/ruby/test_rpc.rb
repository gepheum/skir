# typed: false
# frozen_string_literal: true

require "minitest/autorun"
require "net/http"
require "uri"
require_relative "standalone_server"

class RpcExampleTest < Minitest::Test
  def setup
    @server = UserRpcExample.create_user_rpc_server(quiet: true)
    @address = @server.listen(port: 0, host: "127.0.0.1")
    @client = SkirRpc::StreamingRpcClient.new(
      @address.url,
      headers: { "x-client-name" => "ruby-test-client" },
      request_compression: "gzip",
      default_timeout_secs: 5.0
    )
    @simple_client = Skir::SimpleRpcClient.new(
      @address.url,
      headers: { "x-client-name" => "simple-test-client" }
    )
  end

  def teardown
    @client&.close
    @server&.shutdown(grace_period_secs: 2.0)
  end

  def test_health_check
    assert_equal "SERVING", @client.check_health("users")
    assert_equal "SERVING", @client.check_health("")

    resp = Net::HTTP.get_response(URI("#{@address.url}/healthz?service=users"))
    assert_equal "200", resp.code
    assert_equal "SERVING", resp.body
  end

  def test_unary_add_and_get_user_with_headers_and_trailers
    headers_q = Thread::Queue.new
    trailers_q = Thread::Queue.new

    @client.invoke_remote(
      Skirout::ServiceSkir::AddUser,
      Skirout::ServiceSkir::AddUserRequest.new(user: Skirout::UserSkir::TARZAN),
      on_headers: ->(h) { headers_q << h.get("x-handled-by") },
      on_trailers: ->(t) { trailers_q << t.get("x-total-users") }
    )

    assert_equal "rpc-server", headers_q.pop
    assert_equal "1", trailers_q.pop

    fetched = @client.invoke_remote(
      Skirout::ServiceSkir::GetUser,
      Skirout::ServiceSkir::GetUserRequest.new(user_id: 123)
    )
    refute_nil fetched.user
    assert_equal "Tarzan", fetched.user.name

    missing = @client.invoke_remote(
      Skirout::ServiceSkir::GetUser,
      Skirout::ServiceSkir::GetUserRequest.new(user_id: 999)
    )
    assert_nil missing.user
  end

  def test_structured_error_detail_on_invalid_user
    err1 = assert_raises(Skir::RpcError) do
      @client.invoke_remote(
        Skirout::ServiceSkir::AddUser,
        Skirout::ServiceSkir::AddUserRequest.new(
          user: Skirout::UserSkir::User.partial(user_id: 0, name: "Bad Id")
        )
      )
    end
    assert_equal "invalid_argument", err1.code
    refute_empty err1.detail
    detail1 = Skirout::ServiceSkir::InvalidUserDetail.serializer.from_json_code(err1.detail)
    assert_equal "user_id", detail1.field

    err2 = assert_raises(Skir::RpcError) do
      @client.invoke_remote(
        Skirout::ServiceSkir::AddUser,
        Skirout::ServiceSkir::AddUserRequest.new(
          user: Skirout::UserSkir::User.partial(user_id: 5, name: "   ")
        )
      )
    end
    assert_equal "invalid_argument", err2.code
    refute_empty err2.detail
    detail2 = Skirout::ServiceSkir::InvalidUserDetail.serializer.from_json_code(err2.detail)
    assert_equal "name", detail2.field
  end

  def test_request_streaming_batch_add_users
    summary1 = @client.invoke_remote(
      Skirout::ServiceSkir::BatchAddUsers,
      [
        Skirout::UserSkir::User.partial(user_id: 10, name: "Jane"),
        Skirout::UserSkir::User.partial(user_id: 11, name: "Porter")
      ]
    )
    assert_equal 2, summary1.added_count
    assert_equal [10, 11], summary1.user_ids

    upload = @client.open_stream(Skirout::ServiceSkir::BatchAddUsers)
    upload.write(Skirout::UserSkir::User.partial(user_id: 12, name: "Kala"))
    upload.write(Skirout::UserSkir::User.partial(user_id: 13, name: "Terk"))
    upload.end_stream
    summary2 = upload.response
    assert_equal 2, summary2.added_count
    assert_equal [12, 13], summary2.user_ids
  end

  def test_response_streaming_watch_users_and_cancellation
    @client.invoke_remote(
      Skirout::ServiceSkir::AddUser,
      Skirout::ServiceSkir::AddUserRequest.new(
        user: Skirout::UserSkir::User.partial(user_id: 1, name: "Existing")
      )
    )

    watch_existing = @client.invoke_remote(
      Skirout::ServiceSkir::WatchUsers,
      Skirout::ServiceSkir::WatchUsersRequest.new(include_existing: true)
    )
    assert_equal "live", watch_existing.headers.get("x-stream-mode")
    first = nil
    watch_existing.each do |ev|
      first = ev
      break
    end
    refute_nil first
    assert_equal 1, first.user.user_id

    watch_live = @client.invoke_remote(
      Skirout::ServiceSkir::WatchUsers,
      Skirout::ServiceSkir::WatchUsersRequest.new(include_existing: false)
    )
    watch_live.headers

    insert_thread = Thread.new do
      @client.invoke_remote(
        Skirout::ServiceSkir::AddUser,
        Skirout::ServiceSkir::AddUserRequest.new(
          user: Skirout::UserSkir::User.partial(user_id: 99, name: "Tantor")
        )
      )
    end

    live_ev = nil
    watch_live.each do |ev|
      live_ev = ev
      break
    end
    insert_thread.join

    refute_nil live_ev
    assert_equal 99, live_ev.user.user_id
    assert_equal "Tantor", live_ev.user.name
  end

  def test_bidi_streaming_support_chat
    chat = @client.open_stream(Skirout::ServiceSkir::SupportChat)
    replies = []
    sent = false

    chat.each do |reply|
      replies << reply
      if !sent
        sent = true
        chat.write(Skirout::ServiceSkir::ChatMessage.new(sender: "alice", text: "Hello Ruby"))
      else
        chat.end_stream
      end
    end

    assert_equal 2, replies.length
    assert_includes replies[0].text, "ruby-test-client"
    assert_includes replies[1].text, 'Echo to alice: "Hello Ruby"'
  end

  def test_simple_rpc_client_against_standalone_server
    @simple_client.invoke_remote(
      Skirout::ServiceSkir::AddUser,
      Skirout::ServiceSkir::AddUserRequest.new(
        user: Skirout::UserSkir::User.partial(user_id: 42, name: "John Doe")
      )
    )
    got = @simple_client.invoke_remote(
      Skirout::ServiceSkir::GetUser,
      Skirout::ServiceSkir::GetUserRequest.new(user_id: 42)
    )
    refute_nil got.user
    assert_equal "John Doe", got.user.name
  end
end
