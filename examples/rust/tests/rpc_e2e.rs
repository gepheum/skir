use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use axum::body::Bytes;
use axum::extract::State;
use axum::http::{header, StatusCode};
use axum::response::IntoResponse;
use axum::routing::post;
use axum::Router;
use futures_util::StreamExt;
use skir_rpc::{
    using_stream_writer, CallOptions, RequestStream, RpcError, RpcErrorCode, RpcServer,
    RpcServerOptions, ServerCallContext, ServingStatus, StreamingRpcClient,
    StreamingRpcClientOptions,
};
use tokio::sync::{broadcast, RwLock};

use skir_rust_example::skir_client::{
    JsonFlavor, Service, ServiceBuilder, SimpleRpcClient, UnrecognizedValues,
};
use skir_rust_example::skirout::base::service::{
    add_user_method, batch_add_users_method, get_user_method, support_chat_method,
    watch_users_method, AddUserRequest, AddUserResponse, BatchAddUsersSummary, ChatMessage,
    GetUserRequest, GetUserResponse, InvalidUserDetail, UserAddedEvent, WatchUsersRequest,
};
use skir_rust_example::skirout::base::user::{tarzan_const, User};

#[derive(Clone, Debug)]
struct TestAuth {
    caller: String,
}

struct TestStore {
    users: RwLock<HashMap<i32, User>>,
    events_tx: broadcast::Sender<UserAddedEvent>,
}

impl TestStore {
    fn new() -> Arc<Self> {
        let (events_tx, _) = broadcast::channel(64);
        Arc::new(Self {
            users: RwLock::new(HashMap::new()),
            events_tx,
        })
    }

    async fn add(&self, user: User) -> Result<usize, RpcError> {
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

    async fn get(&self, id: i32) -> Option<User> {
        self.users.read().await.get(&id).cloned()
    }
}

#[tokio::test]
async fn embedded_service_with_simple_rpc_client() {
    let store = TestStore::new();
    let store_get = store.clone();
    let store_add = store.clone();

    let service = Arc::new(
        ServiceBuilder::<()>::new()
            .add_method(get_user_method(), move |req, _: ()| {
                let store = store_get.clone();
                async move {
                    Ok(GetUserResponse {
                        user: store.get(req.user_id).await,
                        ..Default::default()
                    })
                }
            })
            .unwrap()
            .add_method(add_user_method(), move |req, _: ()| {
                let store = store_add.clone();
                async move {
                    store
                        .add(req.user)
                        .await
                        .map_err(|e| anyhow::anyhow!(e.message))?;
                    Ok(AddUserResponse::default())
                }
            })
            .unwrap()
            .build(),
    );

    async fn handle_post(
        State(service): State<Arc<Service<()>>>,
        body: Bytes,
    ) -> impl IntoResponse {
        let body_str = std::str::from_utf8(&body).unwrap();
        let resp = service.handle_request(body_str, ()).await;
        let status =
            StatusCode::from_u16(resp.status_code).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
        (
            status,
            [(header::CONTENT_TYPE, resp.content_type)],
            resp.data,
        )
    }

    let app = Router::new()
        .route("/myapi", post(handle_post))
        .with_state(service);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server_task = tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });

    let client = SimpleRpcClient::new(format!("http://{addr}/myapi")).unwrap();
    let tarzan = tarzan_const().clone();
    client
        .invoke_remote(
            add_user_method(),
            &AddUserRequest {
                user: tarzan.clone(),
                ..Default::default()
            },
        )
        .await
        .unwrap();

    let got = client
        .invoke_remote(
            get_user_method(),
            &GetUserRequest {
                user_id: tarzan.user_id,
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(got.user.unwrap().name, "Tarzan");

    server_task.abort();
}

#[tokio::test]
async fn standalone_rpc_server_end_to_end() {
    let store = TestStore::new();

    let options = RpcServerOptions::<TestAuth>::new()
        .with_base_path("/myapi")
        .with_response_compression("gzip")
        .with_auth_extractor(|headers, _ctx| async move {
            let caller = headers
                .get_first("x-client-name")
                .unwrap_or("anonymous")
                .to_owned();
            Ok(TestAuth { caller })
        });

    let mut server = RpcServer::with_auth_options(options);
    server.set_health_status("users", ServingStatus::Serving);

    {
        let store = store.clone();
        server.add_method(add_user_method(), move |req, ctx| {
            let store = store.clone();
            async move {
                let total = store.add(req.user).await?;
                ctx.response_headers().set("x-handled-by", "rpc-server");
                ctx.response_trailers()
                    .set("x-total-users", total.to_string());
                Ok(AddUserResponse::default())
            }
        });
    }

    {
        let store = store.clone();
        server.add_method(get_user_method(), move |req, ctx| {
            let store = store.clone();
            async move {
                ctx.response_headers().set("x-handled-by", "rpc-server");
                Ok(GetUserResponse {
                    user: store.get(req.user_id).await,
                    ..Default::default()
                })
            }
        });
    }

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
                        for existing in store.users.read().await.values().cloned() {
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
                                Ok(ev) => writer.write(ev).await?,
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

    {
        let store = store.clone();
        server.add_method(
            batch_add_users_method(),
            move |mut requests: RequestStream<User>, _ctx| {
                let store = store.clone();
                async move {
                    let mut ids = Vec::new();
                    while let Some(u) = requests.next().await {
                        let u = u?;
                        let id = u.user_id;
                        store.add(u).await?;
                        ids.push(id);
                    }
                    Ok(BatchAddUsersSummary {
                        added_count: ids.len() as i32,
                        user_ids: ids,
                        ..Default::default()
                    })
                }
            },
        );
    }

    server.add_method(
        support_chat_method(),
        using_stream_writer(
            |mut requests: RequestStream<ChatMessage>, writer, ctx: ServerCallContext<TestAuth>| async move {
                writer
                    .write(ChatMessage {
                        sender: "bot".to_owned(),
                        text: format!("Welcome {}", ctx.auth().caller),
                        ..Default::default()
                    })
                    .await?;
                while let Some(msg) = requests.next().await {
                    let msg = msg?;
                    writer
                        .write(ChatMessage {
                            sender: "bot".to_owned(),
                            text: format!("Echo: {}", msg.text),
                            ..Default::default()
                        })
                        .await?;
                }
                Ok(())
            },
        ),
    );

    let addr = server.listen("127.0.0.1", 0).await.unwrap();

    // 1. StreamingRpcClient
    let client = StreamingRpcClient::with_options(
        &addr.url,
        StreamingRpcClientOptions::new()
            .with_default_header("x-client-name", "test-h2")
            .with_request_compression("gzip")
            .with_default_timeout(Duration::from_secs(5)),
    )
    .unwrap();

    // Health check
    assert_eq!(
        client.check_health("users").await.unwrap(),
        ServingStatus::Serving
    );

    // Unary AddUser + GetUser with headers & trailers
    let got_header = Arc::new(Mutex::new(String::new()));
    let got_trailer = Arc::new(Mutex::new(String::new()));
    let h_slot = got_header.clone();
    let t_slot = got_trailer.clone();

    let tarzan = tarzan_const().clone();
    client
        .invoke_remote_with_options(
            add_user_method(),
            &AddUserRequest {
                user: tarzan.clone(),
                ..Default::default()
            },
            CallOptions::new()
                .with_on_headers(move |h| {
                    *h_slot.lock().unwrap() = h.get_first("x-handled-by").unwrap_or("").to_owned();
                })
                .with_on_trailers(move |t| {
                    *t_slot.lock().unwrap() = t.get_first("x-total-users").unwrap_or("").to_owned();
                }),
        )
        .await
        .unwrap();
    assert_eq!(*got_header.lock().unwrap(), "rpc-server");
    assert_eq!(*got_trailer.lock().unwrap(), "1");

    let fetched = client
        .invoke_remote(
            get_user_method(),
            &GetUserRequest {
                user_id: tarzan.user_id,
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(fetched.user.unwrap().name, "Tarzan");

    // Structured RpcError + InvalidUserDetail
    let err = client
        .invoke_remote(
            add_user_method(),
            &AddUserRequest {
                user: User {
                    user_id: 0,
                    name: "Bad".to_owned(),
                    ..Default::default()
                },
                ..Default::default()
            },
        )
        .await
        .unwrap_err();
    assert_eq!(err.code, RpcErrorCode::InvalidArgument);
    assert!(!err.detail.is_empty());
    let detail = InvalidUserDetail::serializer()
        .from_json(&err.detail, UnrecognizedValues::Keep)
        .unwrap();
    assert_eq!(detail.field, "user_id");

    // Request-streaming BatchAddUsers
    let summary = client
        .invoke_remote(
            batch_add_users_method(),
            vec![
                User {
                    user_id: 10,
                    name: "Jane".to_owned(),
                    ..Default::default()
                },
                User {
                    user_id: 11,
                    name: "Kala".to_owned(),
                    ..Default::default()
                },
            ],
        )
        .await
        .unwrap();
    assert_eq!(summary.added_count, 2);
    assert_eq!(summary.user_ids, vec![10, 11]);

    // Response-streaming WatchUsers
    let mut watch = client.invoke_remote(
        watch_users_method(),
        &WatchUsersRequest {
            include_existing: false,
            ..Default::default()
        },
    );
    let _ = watch.headers().await.unwrap();

    let insert_client = client.clone();
    let insert_task = tokio::spawn(async move {
        insert_client
            .invoke_remote(
                add_user_method(),
                &AddUserRequest {
                    user: User {
                        user_id: 99,
                        name: "Tantor".to_owned(),
                        ..Default::default()
                    },
                    ..Default::default()
                },
            )
            .await
            .unwrap();
    });

    let ev = watch.next().await.unwrap().unwrap();
    assert_eq!(ev.user.user_id, 99);
    assert_eq!(ev.user.name, "Tantor");
    drop(watch);
    insert_task.await.unwrap();

    // Bidi-streaming SupportChat
    let mut chat = client.open_stream(support_chat_method());
    let welcome = chat.next().await.unwrap().unwrap();
    assert!(welcome.text.contains("test-h2"));
    chat.write(ChatMessage {
        sender: "alice".to_owned(),
        text: "hello".to_owned(),
        ..Default::default()
    })
    .await
    .unwrap();
    let echo = chat.next().await.unwrap().unwrap();
    assert_eq!(echo.text, "Echo: hello");
    chat.end();
    assert!(chat.next().await.is_none());

    // 2. HTTP/1.1 SimpleRpcClient interoperability against standalone RpcServer
    let simple_client = SimpleRpcClient::new(&addr.url).unwrap();
    let h1_resp = simple_client
        .invoke_remote(
            get_user_method(),
            &GetUserRequest {
                user_id: 99,
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(h1_resp.user.unwrap().name, "Tantor");

    client.close().await;
    server.shutdown(Duration::from_secs(5)).await;
}
