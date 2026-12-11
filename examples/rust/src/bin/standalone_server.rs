// Standalone HTTP/2 SkirRPC server (`RpcServer` from `skir-rpc`),
// backward-compatible with HTTP/1.1 clients (`SimpleRpcClient`).
//
// Demonstrates:
//   1. Unary RPCs (`AddUser`, `GetUser`) with response headers, trailers, and
//      structured `RpcError` validation details (`InvalidUserDetail`)
//   2. Response-streaming RPC (`WatchUsers`) via `using_stream_writer` pushing
//      live user-creation events until the client cancels (`ctx.cancelled()`)
//   3. Request-streaming RPC (`BatchAddUsers`) consuming a `RequestStream<User>`
//   4. Full-duplex bidirectional-streaming RPC (`SupportChat`)
//   5. Auth header extraction (`with_auth_extractor`), server interceptors,
//      gzip compression, health status (`users`), Skir Studio (`/myapi?studio`),
//      and HTTP/1.1 client compatibility on the same port.
//
// Run with:
//
//     cargo run --bin standalone-server
//
// Then in another terminal try either:
//
//     cargo run --bin streaming-client  # `StreamingRpcClient` (HTTP/2, all 4 modes)
//     cargo run --bin call-service      # `SimpleRpcClient` (HTTP/1.1 client)

use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use futures_util::StreamExt;
use skir_rpc::{
    using_stream_writer, BoxServerStream, RequestStream, RpcError, RpcErrorCode, RpcServer,
    RpcServerOptions, ServerCallContext, ServerInterceptorNext, ServingStatus,
};
use skir_rust_example::skir_client::JsonFlavor;
use tokio::sync::{broadcast, RwLock};

use skir_rust_example::skirout::base::service::{
    add_user_method, batch_add_users_method, get_user_method, support_chat_method,
    watch_users_method, AddUserResponse, BatchAddUsersSummary, ChatMessage, GetUserResponse,
    InvalidUserDetail, UserAddedEvent, WatchUsersRequest,
};
use skir_rust_example::skirout::base::user::User;

#[derive(Clone, Debug)]
struct AuthContext {
    caller_name: String,
}

struct UserStore {
    users: RwLock<HashMap<i32, User>>,
    events_tx: broadcast::Sender<UserAddedEvent>,
}

impl UserStore {
    fn new() -> Arc<Self> {
        let (events_tx, _) = broadcast::channel(64);
        Arc::new(Self {
            users: RwLock::new(HashMap::new()),
            events_tx,
        })
    }

    async fn add_user(&self, user: User) -> Result<usize, RpcError> {
        if user.user_id <= 0 {
            let detail_json = InvalidUserDetail::serializer().to_json(
                &InvalidUserDetail {
                    field: "user_id".to_owned(),
                    reason: "user_id must be a positive integer".to_owned(),
                    ..Default::default()
                },
                JsonFlavor::Dense,
            );
            return Err(RpcError::new(
                RpcErrorCode::InvalidArgument,
                format!("Invalid user_id: {}", user.user_id),
            )
            .with_detail(detail_json));
        }

        let mut guard = self.users.write().await;
        guard.insert(user.user_id, user.clone());
        let total = guard.len();
        drop(guard);

        let _ = self.events_tx.send(UserAddedEvent {
            user,
            added_at: SystemTime::now(),
            ..Default::default()
        });
        Ok(total)
    }

    async fn get_user(&self, user_id: i32) -> Option<User> {
        self.users.read().await.get(&user_id).cloned()
    }

    async fn snapshot(&self) -> Vec<User> {
        self.users.read().await.values().cloned().collect()
    }

    async fn count(&self) -> usize {
        self.users.read().await.len()
    }
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let store = UserStore::new();

    let options = RpcServerOptions::<AuthContext>::new()
        .with_base_path("/myapi")
        .with_response_compression("gzip")
        .with_auth_extractor(|headers, _ctx| async move {
            let caller_name = headers
                .get_first("x-client-name")
                .unwrap_or("anonymous")
                .to_owned();
            Ok(AuthContext { caller_name })
        });

    let mut server = RpcServer::with_auth_options(options);

    // Unified logging interceptor wrapping both unary and streaming RPCs.
    server.add_interceptor(
        |requests: BoxServerStream,
         ctx: ServerCallContext<AuthContext>,
         next: ServerInterceptorNext<AuthContext>| {
            println!(
                "[{}] {} from '{}'",
                ctx.protocol(),
                ctx.method().name(),
                ctx.auth().caller_name
            );
            next(requests, ctx)
        },
    );

    // Report service-specific health (`check_health("users")`, `/myapi/healthz?service=users`).
    server.set_health_status("users", ServingStatus::Serving);

    // 1. Unary: AddUser
    {
        let store = store.clone();
        server.add_method(add_user_method(), move |req, ctx| {
            let store = store.clone();
            async move {
                let total = store.add_user(req.user).await?;
                ctx.response_headers().set("x-handled-by", "rpc-server");
                ctx.response_trailers()
                    .set("x-total-users", total.to_string());
                Ok(AddUserResponse::default())
            }
        });
    }

    // 2. Unary: GetUser
    {
        let store = store.clone();
        server.add_method(get_user_method(), move |req, ctx| {
            let store = store.clone();
            async move {
                ctx.response_headers().set("x-handled-by", "rpc-server");
                let user = store.get_user(req.user_id).await;
                Ok(GetUserResponse {
                    user,
                    ..Default::default()
                })
            }
        });
    }

    // 3. Response-streaming: WatchUsers
    {
        let store = store.clone();
        server.add_method(
            watch_users_method(),
            using_stream_writer(move |req: WatchUsersRequest, writer, ctx| {
                let store = store.clone();
                async move {
                    let mut rx = store.events_tx.subscribe();
                    ctx.response_headers().set("x-stream-mode", "live");
                    ctx.flush_response_headers();

                    if req.include_existing {
                        for existing in store.snapshot().await {
                            writer
                                .write(UserAddedEvent {
                                    user: existing,
                                    added_at: SystemTime::now(),
                                    ..Default::default()
                                })
                                .await?;
                        }
                    }

                    loop {
                        tokio::select! {
                            _ = ctx.cancelled() => break,
                            recv = rx.recv() => match recv {
                                Ok(event) => writer.write(event).await?,
                                Err(broadcast::error::RecvError::Lagged(_)) => continue,
                                Err(broadcast::error::RecvError::Closed) => break,
                            }
                        }
                    }
                    Ok(())
                }
            }),
        );
    }

    // 4. Request-streaming: BatchAddUsers
    {
        let store = store.clone();
        server.add_method(
            batch_add_users_method(),
            move |mut requests: RequestStream<User>, ctx| {
                let store = store.clone();
                async move {
                    let mut added_ids = Vec::new();
                    while let Some(user) = requests.next().await {
                        let user = user?;
                        let id = user.user_id;
                        store.add_user(user).await?;
                        added_ids.push(id);
                    }
                    let total = store.count().await;
                    ctx.response_trailers()
                        .set("x-total-users", total.to_string());
                    Ok(BatchAddUsersSummary {
                        added_count: added_ids.len() as i32,
                        user_ids: added_ids,
                        ..Default::default()
                    })
                }
            },
        );
    }

    // 5. Full-duplex bidirectional streaming: SupportChat
    {
        let store = store.clone();
        server.add_method(
            support_chat_method(),
            using_stream_writer(
                move |mut messages: RequestStream<ChatMessage>,
                      writer,
                      ctx: ServerCallContext<AuthContext>| {
                    let store = store.clone();
                    async move {
                        writer
                            .write(ChatMessage {
                                sender: "bot".to_owned(),
                                text: format!(
                                    "Welcome {}! How can I help?",
                                    ctx.auth().caller_name
                                ),
                                ..Default::default()
                            })
                            .await?;

                        while let Some(incoming) = messages.next().await {
                            let incoming = incoming?;
                            let known_users = store.count().await;
                            writer
                                .write(ChatMessage {
                                    sender: "bot".to_owned(),
                                    text: format!(
                                        "Echo to {}: {:?} (currently {} users stored)",
                                        incoming.sender, incoming.text, known_users
                                    ),
                                    ..Default::default()
                                })
                                .await?;
                        }
                        Ok(())
                    }
                },
            ),
        );
    }

    let addr = server.listen("127.0.0.1", 8787).await?;
    println!("SkirRPC standalone server listening at {}", addr.url);
    println!("  - Skir Studio:  {}?studio", addr.url);
    println!("  - Method list:  {}?list", addr.url);
    println!("  - Health probe: {}/healthz?service=users", addr.url);

    tokio::signal::ctrl_c().await?;
    println!("\nDraining active RPCs and shutting down...");
    server.shutdown(Duration::from_secs(10)).await;
    Ok(())
}
