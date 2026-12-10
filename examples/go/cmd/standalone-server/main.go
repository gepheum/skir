// Standalone HTTP/2 SkirRPC server (`RpcServer` from `skir-go-rpc`),
// backward-compatible with HTTP/1.1 clients (`SimpleRpcClient`).
//
// Demonstrates:
//  1. Unary RPCs (`AddUser`, `GetUser`) with response headers, trailers, and
//     typed `RpcError` validation details (`InvalidUserDetail`)
//  2. Response-streaming RPC (`WatchUsers`) pushing live user-creation events
//     until the client cancels (`ctx.Context().Done()`)
//  3. Request-streaming RPC (`BatchAddUsers`) consuming a stream of `User`s
//  4. Full-duplex bidirectional-streaming RPC (`SupportChat`)
//  5. Auth header extraction (`AuthExtractor`), server interceptors, gzip
//     compression, health status (`users`), Skir Studio (`/myapi?studio`),
//     and HTTP/1.1 client compatibility on the same port.
//
// Run with:
//
//	go run ./cmd/standalone-server
//
// Then in another terminal try either:
//
//	go run ./cmd/streaming-client  # `StreamingRpcClient` (HTTP/2, all 4 modes)
//	go run ./cmd/call-service      # `SimpleRpcClient` (HTTP/1.1 client)
package main

import (
	"context"
	"crypto/x509"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strconv"
	"sync"
	"syscall"
	"time"

	skir "github.com/gepheum/skir-go-client"
	svc "github.com/gepheum/skir-go-example/skirout/service"
	user "github.com/gepheum/skir-go-example/skirout/user"
	skirrpc "github.com/gepheum/skir-go-rpc"
)

// AuthContext holds per-call caller metadata extracted from request headers.
type AuthContext struct {
	CallerName string
}

type userStore struct {
	mu       sync.RWMutex
	users    map[int32]user.User
	watchers map[chan svc.UserAddedEvent]struct{}
}

func newUserStore() *userStore {
	return &userStore{
		users:    make(map[int32]user.User),
		watchers: make(map[chan svc.UserAddedEvent]struct{}),
	}
}

func (s *userStore) addUser(u user.User) (int, error) {
	if u.UserId() <= 0 {
		err := skir.NewRpcError(
			skir.RpcErrorCodeInvalidArgument,
			fmt.Sprintf("Invalid user_id: %d", u.UserId()),
		)
		detail := svc.InvalidUserDetail_builder().
			SetField("user_id").
			SetReason("user_id must be a positive integer").
			Build()
		return 0, skir.WithErrorDetail(err, svc.InvalidUserDetail_serializer(), detail)
	}

	s.mu.Lock()
	s.users[u.UserId()] = u
	total := len(s.users)
	event := svc.UserAddedEvent_builder().
		SetAddedAt(time.Now().UTC()).
		SetUser(u).
		Build()
	for ch := range s.watchers {
		select {
		case ch <- event:
		default:
		}
	}
	s.mu.Unlock()
	return total, nil
}

func (s *userStore) getUser(id int32) (user.User, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	u, ok := s.users[id]
	return u, ok
}

func (s *userStore) count() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.users)
}

func (s *userStore) subscribe(includeExisting bool) ([]user.User, chan svc.UserAddedEvent, func()) {
	ch := make(chan svc.UserAddedEvent, 32)
	s.mu.Lock()
	var existing []user.User
	if includeExisting {
		existing = make([]user.User, 0, len(s.users))
		for _, u := range s.users {
			existing = append(existing, u)
		}
	}
	s.watchers[ch] = struct{}{}
	s.mu.Unlock()

	unsubscribe := func() {
		s.mu.Lock()
		delete(s.watchers, ch)
		s.mu.Unlock()
	}
	return existing, ch, unsubscribe
}

func main() {
	store := newUserStore()

	server := skirrpc.NewRpcServerWithAuth(skirrpc.RpcServerOptions[AuthContext]{
		BasePath:            "/myapi",
		ResponseCompression: "gzip",
		AuthExtractor: func(_ context.Context, headers skir.Headers, _ *x509.Certificate) (AuthContext, error) {
			caller := headers.Get("x-client-name")
			if caller == "" {
				caller = "anonymous"
			}
			return AuthContext{CallerName: caller}, nil
		},
	})

	// Unified logging interceptor wrapping both unary and streaming RPCs.
	server.Use(func(
		call *skirrpc.ServerInterceptCall[AuthContext],
		writer *skirrpc.ServerStreamWriter[any],
		next func(*skirrpc.StreamReader[any], *skirrpc.ServerStreamWriter[any]) error,
	) error {
		start := time.Now()
		err := next(call.Requests, writer)
		fmt.Printf(
			"[%s] %s from %q finished in %v (err=%v)\n",
			call.Context.Protocol,
			call.Context.Method.Name(),
			call.Context.Auth.CallerName,
			time.Since(start).Round(time.Microsecond),
			err,
		)
		return err
	})

	// Report service-specific health (`CheckHealth("users")`, `/myapi/healthz?service=users`).
	server.SetHealthStatus("users", skirrpc.ServingStatusServing)

	// 1. Unary: AddUser
	_ = skirrpc.AddMethod(server, svc.AddUser(), func(
		req svc.AddUserRequest,
		ctx *skirrpc.ServerCallContext[AuthContext],
	) (svc.AddUserResponse, error) {
		total, err := store.addUser(req.User())
		if err != nil {
			return svc.AddUserResponse_default(), err
		}
		ctx.ResponseHeaders.Set("x-handled-by", "rpc-server")
		ctx.ResponseTrailers.Set("x-total-users", strconv.Itoa(total))
		return svc.AddUserResponse_default(), nil
	})

	// 2. Unary: GetUser
	_ = skirrpc.AddMethod(server, svc.GetUser(), func(
		req svc.GetUserRequest,
		ctx *skirrpc.ServerCallContext[AuthContext],
	) (svc.GetUserResponse, error) {
		ctx.ResponseHeaders.Set("x-handled-by", "rpc-server")
		if u, ok := store.getUser(req.UserId()); ok {
			return svc.GetUserResponse_partialBuilder().SetUser_Present(u).Build(), nil
		}
		return svc.GetUserResponse_partialBuilder().SetUser_Absent().Build(), nil
	})

	// 3. Response-streaming: WatchUsers
	_ = skirrpc.AddResponseStreamingMethod(server, svc.WatchUsers(), func(
		req svc.WatchUsersRequest,
		stream *skirrpc.ServerStreamWriter[svc.UserAddedEvent],
		ctx *skirrpc.ServerCallContext[AuthContext],
	) error {
		ctx.ResponseHeaders.Set("x-stream-mode", "live")
		ctx.FlushResponseHeaders()

		existing, events, unsubscribe := store.subscribe(req.IncludeExisting())
		defer unsubscribe()

		for _, u := range existing {
			ev := svc.UserAddedEvent_builder().
				SetAddedAt(time.Now().UTC()).
				SetUser(u).
				Build()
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

	// 4. Request-streaming: BatchAddUsers
	_ = skirrpc.AddRequestStreamingMethod(server, svc.BatchAddUsers(), func(
		requests *skirrpc.StreamReader[user.User],
		ctx *skirrpc.ServerCallContext[AuthContext],
	) (svc.BatchAddUsersSummary, error) {
		var addedIDs []int32
		for u, err := range requests.All() {
			if err != nil {
				return svc.BatchAddUsersSummary_default(), err
			}
			if _, err := store.addUser(u); err != nil {
				return svc.BatchAddUsersSummary_default(), err
			}
			addedIDs = append(addedIDs, u.UserId())
		}
		ctx.ResponseTrailers.Set("x-total-users", strconv.Itoa(store.count()))
		return svc.BatchAddUsersSummary_builder().
			SetAddedCount(int32(len(addedIDs))).
			SetUserIds(addedIDs).
			Build(), nil
	})

	// 5. Full-duplex bidirectional streaming: SupportChat
	_ = skirrpc.AddBidiStreamingMethod(server, svc.SupportChat(), func(
		requests *skirrpc.StreamReader[svc.ChatMessage],
		stream *skirrpc.ServerStreamWriter[svc.ChatMessage],
		ctx *skirrpc.ServerCallContext[AuthContext],
	) error {
		welcome := svc.ChatMessage_builder().
			SetSender("bot").
			SetText(fmt.Sprintf("Welcome %s! How can I help?", ctx.Auth.CallerName)).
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
				SetText(fmt.Sprintf(
					"Echo to %s: %q (currently %d users stored)",
					msg.Sender(),
					msg.Text(),
					store.count(),
				)).
				Build()
			if err := stream.Write(reply); err != nil {
				return err
			}
		}
	})

	addr, err := server.Listen(skirrpc.ListenOptions{Host: "127.0.0.1", Port: 8787})
	if err != nil {
		panic(err)
	}
	fmt.Printf("SkirRPC standalone server listening at %s\n", addr.URL)
	fmt.Printf("  - Skir Studio:  %s?studio\n", addr.URL)
	fmt.Printf("  - Method list:  %s?list\n", addr.URL)
	fmt.Printf("  - Health probe: %s/healthz?service=users\n", addr.URL)

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	<-sigCh

	fmt.Println("\nDraining active RPCs and shutting down...")
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = server.Shutdown(shutdownCtx)
}
