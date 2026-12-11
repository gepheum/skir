// Go HTTP/2 SkirRPC client (`StreamingRpcClient` from `skir-go-rpc`).
//
// Demonstrates all 4 RPC modes over a multiplexed HTTP/2 connection:
//  1. Built-in health check (`CheckHealth`)
//  2. Unary RPCs (`AddUser`, `GetUser`) with response headers & trailers
//  3. Structured `RpcError` handling + JSON `InvalidUserDetail` decoding
//  4. Request-streaming RPC (`BatchAddUsers`)
//  5. Real-time response-streaming RPC (`WatchUsers`) with automatic cancellation
//  6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
//
// Prerequisite — start the standalone server in another terminal:
//
//	go run ./cmd/standalone-server
//
// Then run:
//
//	go run ./cmd/streaming-client
package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"time"

	skir "github.com/gepheum/skir-go-client"
	svc "github.com/gepheum/skir-go-example/skirout/service"
	user "github.com/gepheum/skir-go-example/skirout/user"
	skirrpc "github.com/gepheum/skir-go-rpc"
)

func main() {
	ctx := context.Background()

	client, err := skirrpc.NewStreamingRpcClient(
		"http://127.0.0.1:8787/myapi",
		skirrpc.StreamingRpcClientOptions{
			DefaultHeaders:     skir.HeadersFromMap(map[string]string{"x-client-name": "go-h2-client"}),
			RequestCompression: "gzip",
			DefaultTimeout:     5 * time.Second,
		},
	)
	if err != nil {
		panic(err)
	}
	defer client.Close()

	// 1. Built-in health check.
	health, err := client.CheckHealth(ctx, "users")
	if err != nil {
		panic(err)
	}
	fmt.Printf("1. Health status of 'users': %s\n", health)

	// 2. Unary RPCs with response headers & trailers.
	totalUsersTrailer := "?"
	_, err = skirrpc.InvokeRemote(
		ctx,
		client,
		svc.AddUser(),
		svc.AddUserRequest_builder().SetUser(user.Tarzan_const()).Build(),
		skirrpc.CallOptions{
			OnHeaders: func(h skir.Headers) {
				fmt.Printf("2. AddUser handled by: %s\n", h.Get("x-handled-by"))
			},
			OnTrailers: func(t skir.Headers) {
				totalUsersTrailer = t.Get("x-total-users")
			},
		},
	)
	if err != nil {
		panic(err)
	}

	fetched, err := skirrpc.InvokeRemote(
		ctx,
		client,
		svc.GetUser(),
		svc.GetUserRequest_builder().SetUserId(user.Tarzan_const().UserId()).Build(),
	)
	if err != nil {
		panic(err)
	}
	if fetched.User().IsPresent() {
		fmt.Printf(
			"   Retrieved user: %s (total users trailer: %s)\n",
			fetched.User().Get().Name(),
			totalUsersTrailer,
		)
	}

	// 3. Structured `RpcError` with JSON `InvalidUserDetail` payload.
	_, err = skirrpc.InvokeRemote(
		ctx,
		client,
		svc.AddUser(),
		svc.AddUserRequest_builder().
			SetUser(user.User_partialBuilder().SetUserId(0).SetName("Invalid").Build()).
			Build(),
	)
	var rpcErr *skir.RpcError
	if errors.As(err, &rpcErr) && rpcErr.Code == skir.RpcErrorCodeInvalidArgument {
		if rpcErr.Detail != "" {
			if detail, decErr := svc.InvalidUserDetail_serializer().FromJson(rpcErr.Detail); decErr == nil {
				fmt.Printf(
					"3. Caught expected %s: %q -> detail: field=%q, reason=%q\n",
					rpcErr.Code,
					rpcErr.Message,
					detail.Field(),
					detail.Reason(),
				)
			}
		}
	} else if err != nil {
		panic(err)
	}

	// 4. Request-streaming RPC (`BatchAddUsers`).
	upload, err := skirrpc.OpenClientStream(ctx, client, svc.BatchAddUsers())
	if err != nil {
		panic(err)
	}
	for _, u := range []user.User{
		user.User_partialBuilder().SetUserId(10).SetName("Jane Porter").Build(),
		user.User_partialBuilder().SetUserId(11).SetName("Professor Porter").Build(),
		user.User_partialBuilder().SetUserId(12).SetName("Kala").Build(),
	} {
		if err := upload.Write(u); err != nil {
			panic(err)
		}
	}
	summary, err := upload.CloseAndRecv()
	if err != nil {
		panic(err)
	}
	fmt.Printf(
		"4. BatchAddUsers: added %d users (%v)\n",
		summary.AddedCount(),
		summary.UserIds().ToSlice(),
	)

	// 5. Response-streaming RPC (`WatchUsers`).
	// Wait for initial response headers so the server watcher is registered,
	// then trigger a live user insertion concurrently.
	watchStream, err := skirrpc.InvokeServerStream(
		ctx,
		client,
		svc.WatchUsers(),
		svc.WatchUsersRequest_builder().SetIncludeExisting(false).Build(),
	)
	if err != nil {
		panic(err)
	}
	if _, err := watchStream.Headers(); err != nil {
		panic(err)
	}

	insertDone := make(chan error, 1)
	go func() {
		_, err := skirrpc.InvokeRemote(
			ctx,
			client,
			svc.AddUser(),
			svc.AddUserRequest_builder().
				SetUser(user.User_partialBuilder().SetUserId(99).SetName("Tantor").Build()).
				Build(),
		)
		insertDone <- err
	}()

	for ev, err := range watchStream.All() {
		if err != nil {
			panic(err)
		}
		fmt.Printf(
			"5. WatchUsers live event: user #%d (%s) added at %s\n",
			ev.User().UserId(),
			ev.User().Name(),
			ev.AddedAt().Format(time.RFC3339),
		)
		// Breaking out of All() automatically cancels the HTTP/2 stream!
		break
	}
	if err := <-insertDone; err != nil {
		panic(err)
	}

	// 6. Full-duplex bidirectional-streaming RPC (`SupportChat`).
	chat, err := skirrpc.OpenBidiStream(ctx, client, svc.SupportChat())
	if err != nil {
		panic(err)
	}
	outgoing := []string{"Hi there!", "Are my users saved?"}
	outIdx := 0
	for {
		reply, err := chat.Recv()
		if err == io.EOF {
			break
		}
		if err != nil {
			panic(err)
		}
		fmt.Printf("6. SupportChat [%s]: %s\n", reply.Sender(), reply.Text())
		if outIdx < len(outgoing) {
			msg := svc.ChatMessage_builder().
				SetSender("alice").
				SetText(outgoing[outIdx]).
				Build()
			outIdx++
			if err := chat.Write(msg); err != nil {
				panic(err)
			}
		} else {
			if err := chat.End(); err != nil {
				panic(err)
			}
		}
	}
}
