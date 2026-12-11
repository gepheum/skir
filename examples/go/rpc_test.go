package main

import (
	"context"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	skir "github.com/gepheum/skir-go-client"
	svc "github.com/gepheum/skir-go-example/skirout/service"
	user "github.com/gepheum/skir-go-example/skirout/user"
	skirrpc "github.com/gepheum/skir-go-rpc"
)

type testAuth struct {
	caller string
}

type testUserStore struct {
	mu       sync.RWMutex
	users    map[int32]user.User
	watchers map[chan svc.UserAddedEvent]struct{}
}

func newTestUserStore() *testUserStore {
	return &testUserStore{
		users:    make(map[int32]user.User),
		watchers: make(map[chan svc.UserAddedEvent]struct{}),
	}
}

func (s *testUserStore) add(u user.User) (int, error) {
	if u.UserId() <= 0 {
		detail := svc.InvalidUserDetail_builder().
			SetField("user_id").
			SetReason("user_id must be a positive integer").
			Build()
		return 0, skir.NewRpcError(
			skir.RpcErrorCodeInvalidArgument,
			fmt.Sprintf("Invalid user_id: %d", u.UserId()),
		).WithDetail(svc.InvalidUserDetail_serializer().ToJson(detail))
	}
	s.mu.Lock()
	s.users[u.UserId()] = u
	total := len(s.users)
	ev := svc.UserAddedEvent_builder().
		SetAddedAt(time.Now().UTC()).
		SetUser(u).
		Build()
	for ch := range s.watchers {
		select {
		case ch <- ev:
		default:
		}
	}
	s.mu.Unlock()
	return total, nil
}

func (s *testUserStore) get(id int32) (user.User, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	u, ok := s.users[id]
	return u, ok
}

func (s *testUserStore) count() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.users)
}

func (s *testUserStore) subscribe(includeExisting bool) ([]user.User, chan svc.UserAddedEvent, func()) {
	ch := make(chan svc.UserAddedEvent, 32)
	s.mu.Lock()
	var existing []user.User
	if includeExisting {
		for _, u := range s.users {
			existing = append(existing, u)
		}
	}
	s.watchers[ch] = struct{}{}
	s.mu.Unlock()
	return existing, ch, func() {
		s.mu.Lock()
		delete(s.watchers, ch)
		s.mu.Unlock()
	}
}

func TestEmbeddedServiceWithSimpleRpcClient(t *testing.T) {
	store := newTestUserStore()

	b := skir.NewServiceBuilder[struct{}]()
	skir.AddMethod(b, svc.GetUser(), func(_ context.Context, req svc.GetUserRequest, _ struct{}) (svc.GetUserResponse, error) {
		if u, ok := store.get(req.UserId()); ok {
			return svc.GetUserResponse_partialBuilder().SetUser_Present(u).Build(), nil
		}
		return svc.GetUserResponse_partialBuilder().SetUser_Absent().Build(), nil
	})
	skir.AddMethod(b, svc.AddUser(), func(_ context.Context, req svc.AddUserRequest, _ struct{}) (svc.AddUserResponse, error) {
		if _, err := store.add(req.User()); err != nil {
			return svc.AddUserResponse_default(), err
		}
		return svc.AddUserResponse_default(), nil
	})
	service := b.Build()

	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		service.HandleRequestFromStandardLib(r, struct{}{}).ServeHttp(w)
	}))
	defer ts.Close()

	client, err := skir.NewSimpleRpcClient(ts.URL + "/myapi")
	if err != nil {
		t.Fatalf("NewSimpleRpcClient: %v", err)
	}
	defer client.Close()

	ctx := context.Background()
	tarzan := user.Tarzan_const()
	if _, err := skir.InvokeSimple(ctx, client, svc.AddUser(), svc.AddUserRequest_builder().SetUser(tarzan).Build()); err != nil {
		t.Fatalf("AddUser: %v", err)
	}
	got, err := skir.InvokeSimple(ctx, client, svc.GetUser(), svc.GetUserRequest_builder().SetUserId(tarzan.UserId()).Build())
	if err != nil {
		t.Fatalf("GetUser: %v", err)
	}
	if !got.User().IsPresent() || got.User().Get().Name() != "Tarzan" {
		t.Fatalf("expected Tarzan, got %v", got)
	}
}

func TestStandaloneRpcServerEndToEnd(t *testing.T) {
	store := newTestUserStore()

	server := skirrpc.NewRpcServerWithAuth(skirrpc.RpcServerOptions[testAuth]{
		BasePath:            "/myapi",
		ResponseCompression: "gzip",
		AuthExtractor: func(_ context.Context, headers skir.Headers, _ *x509.Certificate) (testAuth, error) {
			caller := headers.Get("x-client-name")
			if caller == "" {
				caller = "anonymous"
			}
			return testAuth{caller: caller}, nil
		},
	})
	server.SetHealthStatus("users", skirrpc.ServingStatusServing)

	_ = skirrpc.AddMethod(server, svc.AddUser(), func(req svc.AddUserRequest, ctx *skirrpc.ServerCallContext[testAuth]) (svc.AddUserResponse, error) {
		total, err := store.add(req.User())
		if err != nil {
			return svc.AddUserResponse_default(), err
		}
		ctx.ResponseHeaders.Set("x-handled-by", "rpc-server")
		ctx.ResponseTrailers.Set("x-total-users", strconv.Itoa(total))
		return svc.AddUserResponse_default(), nil
	})
	_ = skirrpc.AddMethod(server, svc.GetUser(), func(req svc.GetUserRequest, ctx *skirrpc.ServerCallContext[testAuth]) (svc.GetUserResponse, error) {
		ctx.ResponseHeaders.Set("x-handled-by", "rpc-server")
		if u, ok := store.get(req.UserId()); ok {
			return svc.GetUserResponse_partialBuilder().SetUser_Present(u).Build(), nil
		}
		return svc.GetUserResponse_partialBuilder().SetUser_Absent().Build(), nil
	})
	_ = skirrpc.AddResponseStreamingMethod(server, svc.WatchUsers(), func(
		req svc.WatchUsersRequest,
		stream *skirrpc.ServerStreamWriter[svc.UserAddedEvent],
		ctx *skirrpc.ServerCallContext[testAuth],
	) error {
		ctx.ResponseHeaders.Set("x-stream-mode", "live")
		ctx.FlushResponseHeaders()
		existing, events, unsubscribe := store.subscribe(req.IncludeExisting())
		defer unsubscribe()
		for _, u := range existing {
			ev := svc.UserAddedEvent_builder().SetAddedAt(time.Now().UTC()).SetUser(u).Build()
			if err := stream.Write(ev); err != nil {
				return err
			}
		}
		for {
			select {
			case <-ctx.Context().Done():
				return nil
			case ev := <-events:
				if err := stream.Write(ev); err != nil {
					return err
				}
			}
		}
	})
	_ = skirrpc.AddRequestStreamingMethod(server, svc.BatchAddUsers(), func(
		requests *skirrpc.StreamReader[user.User],
		ctx *skirrpc.ServerCallContext[testAuth],
	) (svc.BatchAddUsersSummary, error) {
		var ids []int32
		for u, err := range requests.All() {
			if err != nil {
				return svc.BatchAddUsersSummary_default(), err
			}
			if _, err := store.add(u); err != nil {
				return svc.BatchAddUsersSummary_default(), err
			}
			ids = append(ids, u.UserId())
		}
		ctx.ResponseTrailers.Set("x-total-users", strconv.Itoa(store.count()))
		return svc.BatchAddUsersSummary_builder().
			SetAddedCount(int32(len(ids))).
			SetUserIds(ids).
			Build(), nil
	})
	_ = skirrpc.AddBidiStreamingMethod(server, svc.SupportChat(), func(
		requests *skirrpc.StreamReader[svc.ChatMessage],
		stream *skirrpc.ServerStreamWriter[svc.ChatMessage],
		ctx *skirrpc.ServerCallContext[testAuth],
	) error {
		welcome := svc.ChatMessage_builder().
			SetSender("bot").
			SetText("Welcome " + ctx.Auth.caller).
			Build()
		if err := stream.Write(welcome); err != nil {
			return err
		}
		for {
			msg, err := requests.Recv()
			if err == io.EOF {
				return nil
			}
			if err != nil {
				return err
			}
			reply := svc.ChatMessage_builder().
				SetSender("bot").
				SetText("Echo: " + msg.Text()).
				Build()
			if err := stream.Write(reply); err != nil {
				return err
			}
		}
	})

	addr, err := server.Listen(skirrpc.ListenOptions{Host: "127.0.0.1", Port: 0})
	if err != nil {
		t.Fatalf("Listen: %v", err)
	}
	defer func() {
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = server.Shutdown(shutdownCtx)
	}()

	ctx := context.Background()

	// 1. StreamingRpcClient
	client, err := skirrpc.NewStreamingRpcClient(addr.URL, skirrpc.StreamingRpcClientOptions{
		DefaultHeaders:     skir.HeadersFromMap(map[string]string{"x-client-name": "test-h2"}),
		RequestCompression: "gzip",
		DefaultTimeout:     5 * time.Second,
	})
	if err != nil {
		t.Fatalf("NewStreamingRpcClient: %v", err)
	}
	defer client.Close()

	// Health check
	status, err := client.CheckHealth(ctx, "users")
	if err != nil {
		t.Fatalf("CheckHealth: %v", err)
	}
	if status != skirrpc.ServingStatusServing {
		t.Fatalf("expected SERVING, got %v", status)
	}

	// Unary AddUser + GetUser with headers & trailers
	var gotHeader, gotTrailer string
	tarzan := user.Tarzan_const()
	_, err = skirrpc.InvokeRemote(
		ctx,
		client,
		svc.AddUser(),
		svc.AddUserRequest_builder().SetUser(tarzan).Build(),
		skirrpc.CallOptions{
			OnHeaders:  func(h skir.Headers) { gotHeader = h.Get("x-handled-by") },
			OnTrailers: func(tr skir.Headers) { gotTrailer = tr.Get("x-total-users") },
		},
	)
	if err != nil {
		t.Fatalf("AddUser: %v", err)
	}
	if gotHeader != "rpc-server" || gotTrailer != "1" {
		t.Fatalf("unexpected header/trailer: %q / %q", gotHeader, gotTrailer)
	}

	fetched, err := skirrpc.InvokeRemote(
		ctx,
		client,
		svc.GetUser(),
		svc.GetUserRequest_builder().SetUserId(tarzan.UserId()).Build(),
	)
	if err != nil {
		t.Fatalf("GetUser: %v", err)
	}
	if !fetched.User().IsPresent() || fetched.User().Get().Name() != "Tarzan" {
		t.Fatalf("expected Tarzan, got %v", fetched)
	}

	// Structured RpcError + InvalidUserDetail
	_, err = skirrpc.InvokeRemote(
		ctx,
		client,
		svc.AddUser(),
		svc.AddUserRequest_builder().
			SetUser(user.User_partialBuilder().SetUserId(0).SetName("Bad").Build()).
			Build(),
	)
	var rpcErr *skir.RpcError
	if !errors.As(err, &rpcErr) || rpcErr.Code != skir.RpcErrorCodeInvalidArgument {
		t.Fatalf("expected invalid_argument RpcError, got %v", err)
	}
	if rpcErr.Detail == "" {
		t.Fatalf("expected non-empty Detail on RpcError")
	}
	detail, decErr := svc.InvalidUserDetail_serializer().FromJson(rpcErr.Detail)
	if decErr != nil || detail.Field() != "user_id" {
		t.Fatalf("expected InvalidUserDetail(user_id), got err=%v detail=%v", decErr, detail)
	}

	// Request-streaming BatchAddUsers
	upload, err := skirrpc.OpenClientStream(ctx, client, svc.BatchAddUsers())
	if err != nil {
		t.Fatalf("OpenClientStream: %v", err)
	}
	for _, u := range []user.User{
		user.User_partialBuilder().SetUserId(10).SetName("Jane").Build(),
		user.User_partialBuilder().SetUserId(11).SetName("Kala").Build(),
	} {
		if err := upload.Write(u); err != nil {
			t.Fatalf("upload.Write: %v", err)
		}
	}
	summary, err := upload.CloseAndRecv()
	if err != nil {
		t.Fatalf("CloseAndRecv: %v", err)
	}
	if summary.AddedCount() != 2 {
		t.Fatalf("expected 2 added users, got %d", summary.AddedCount())
	}

	// Response-streaming WatchUsers
	watch, err := skirrpc.InvokeServerStream(
		ctx,
		client,
		svc.WatchUsers(),
		svc.WatchUsersRequest_builder().SetIncludeExisting(false).Build(),
	)
	if err != nil {
		t.Fatalf("InvokeServerStream: %v", err)
	}
	if _, err := watch.Headers(); err != nil {
		t.Fatalf("watch.Headers: %v", err)
	}

	insertErrCh := make(chan error, 1)
	go func() {
		_, err := skirrpc.InvokeRemote(
			ctx,
			client,
			svc.AddUser(),
			svc.AddUserRequest_builder().
				SetUser(user.User_partialBuilder().SetUserId(99).SetName("Tantor").Build()).
				Build(),
		)
		insertErrCh <- err
	}()

	var gotEvent svc.UserAddedEvent
	for ev, err := range watch.All() {
		if err != nil {
			t.Fatalf("watch.All: %v", err)
		}
		gotEvent = ev
		break
	}
	if err := <-insertErrCh; err != nil {
		t.Fatalf("concurrent AddUser: %v", err)
	}
	if gotEvent == nil || gotEvent.User().UserId() != 99 {
		t.Fatalf("expected WatchUsers event for user 99, got %v", gotEvent)
	}

	// Bidi-streaming SupportChat
	chat, err := skirrpc.OpenBidiStream(ctx, client, svc.SupportChat())
	if err != nil {
		t.Fatalf("OpenBidiStream: %v", err)
	}
	welcome, err := chat.Recv()
	if err != nil || !strings.Contains(welcome.Text(), "test-h2") {
		t.Fatalf("unexpected welcome: %v (err=%v)", welcome, err)
	}
	if err := chat.Write(svc.ChatMessage_builder().SetSender("alice").SetText("hello").Build()); err != nil {
		t.Fatalf("chat.Write: %v", err)
	}
	echo, err := chat.Recv()
	if err != nil || echo.Text() != "Echo: hello" {
		t.Fatalf("unexpected echo: %v (err=%v)", echo, err)
	}
	if err := chat.End(); err != nil {
		t.Fatalf("chat.End: %v", err)
	}
	if _, err := chat.Recv(); err != io.EOF {
		t.Fatalf("expected EOF after chat.End, got %v", err)
	}

	// 2. HTTP/1.1 SimpleRpcClient interoperability against standalone RpcServer
	simpleClient, err := skir.NewSimpleRpcClient(addr.URL)
	if err != nil {
		t.Fatalf("NewSimpleRpcClient: %v", err)
	}
	defer simpleClient.Close()

	h1Resp, err := skir.InvokeSimple(
		ctx,
		simpleClient,
		svc.GetUser(),
		svc.GetUserRequest_builder().SetUserId(99).Build(),
	)
	if err != nil {
		t.Fatalf("SimpleRpcClient GetUser: %v", err)
	}
	if !h1Resp.User().IsPresent() || h1Resp.User().Get().Name() != "Tantor" {
		t.Fatalf("expected Tantor over HTTP/1.1, got %v", h1Resp)
	}
}
