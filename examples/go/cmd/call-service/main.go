// Sends unary RPCs over HTTP/1.1 using `SimpleRpcClient` (`skir-go-client`).
//
// `SimpleRpcClient` has zero extra third-party networking dependencies and is
// compatible with BOTH:
//   - Embedded HTTP/1.1 `Service` (`cmd/start-service`)
//   - Standalone HTTP/2 `RpcServer` (`cmd/standalone-server`)
//
// For streaming RPCs, HTTP/2 multiplexing, compression, interceptors, trailing
// headers, and structured `RpcError` details, see `cmd/streaming-client`.
//
// Run with:
//
//	go run ./cmd/call-service
package main

import (
	"context"
	"fmt"
	"time"

	skir "github.com/gepheum/skir-go-client"
	svc "github.com/gepheum/skir-go-example/skirout/service"
	user "github.com/gepheum/skir-go-example/skirout/user"
)

func main() {
	ctx := context.Background()
	client, err := skir.NewSimpleRpcClient(
		"http://localhost:8787/myapi",
		skir.WithSimpleDefaultHeaders(skir.HeadersFromMap(map[string]string{
			"x-client-name": "go-simple-client",
		})),
		skir.WithSimpleDefaultTimeout(5*time.Second),
	)
	if err != nil {
		panic(err)
	}
	defer client.Close()

	// Add two users.
	for _, u := range []user.User{
		user.User_builder().
			SetName("John Doe").
			SetPets(nil).
			SetQuote("Coffee is just a socially acceptable form of rage.").
			SetSubscriptionStatus(user.SubscriptionStatus_freeConst()).
			SetUserId(42).
			Build(),
		user.Tarzan_const(),
	} {
		_, err := skir.InvokeSimple(
			ctx,
			client,
			svc.AddUser(),
			svc.AddUserRequest_builder().SetUser(u).Build(),
		)
		if err != nil {
			panic(err)
		}
		fmt.Printf("Added user %q (id=%d)\n", u.Name(), u.UserId())
	}

	// Retrieve Tarzan.
	tarzan := user.Tarzan_const()
	resp, err := skir.InvokeSimple(
		ctx,
		client,
		svc.GetUser(),
		svc.GetUserRequest_builder().SetUserId(tarzan.UserId()).Build(),
	)
	if err != nil {
		panic(err)
	}
	if resp.User().IsPresent() {
		fmt.Printf("Got user: %v\n", user.User_serializer().ToJson(resp.User().Get(), skir.Readable{}))
	} else {
		fmt.Println("User not found")
	}
}
