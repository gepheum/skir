// Rust HTTP/2 SkirRPC client (`StreamingRpcClient` from `skir-rpc`).
//
// Demonstrates all 4 RPC modes over a multiplexed HTTP/2 connection:
//   1. Built-in health check (`check_health`)
//   2. Unary RPCs (`AddUser`, `GetUser`) with response headers & trailers
//   3. Structured `RpcError` handling + JSON `InvalidUserDetail` decoding
//   4. Request-streaming RPC (`BatchAddUsers`) via both `invoke_remote` and `open_stream`
//   5. Real-time response-streaming RPC (`WatchUsers`) with automatic cancellation
//   6. Full-duplex bidirectional-streaming RPC (`SupportChat`) via `open_stream`
//
// Prerequisite — start the standalone server in another terminal:
//
//     cargo run --bin standalone-server
//
// Then run:
//
//     cargo run --bin streaming-client

use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::StreamExt;
use skir_rpc::{CallOptions, RpcErrorCode, StreamingRpcClient, StreamingRpcClientOptions};

use skir_rust_example::skir_client::UnrecognizedValues;

use skir_rust_example::skirout::base::service::{
    add_user_method, batch_add_users_method, get_user_method, support_chat_method,
    watch_users_method, AddUserRequest, ChatMessage, GetUserRequest, InvalidUserDetail,
    WatchUsersRequest,
};
use skir_rust_example::skirout::base::user::{tarzan_const, User};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let client = StreamingRpcClient::with_options(
        "http://127.0.0.1:8787/myapi",
        StreamingRpcClientOptions::new()
            .with_default_header("x-client-name", "rust-h2-client")
            .with_request_compression("gzip")
            .with_default_timeout(Duration::from_secs(5)),
    )?;

    // 1. Built-in health check.
    let health = client.check_health("users").await?;
    println!("1. Health status of 'users': {health}");

    // 2. Unary RPCs with response headers & trailers.
    let total_users_trailer = Arc::new(Mutex::new("?".to_owned()));
    let trailer_slot = total_users_trailer.clone();
    client
        .invoke_remote_with_options(
            add_user_method(),
            &AddUserRequest {
                user: tarzan_const().clone(),
                ..Default::default()
            },
            CallOptions::new()
                .with_on_headers(|h| {
                    println!(
                        "2. AddUser handled by: {}",
                        h.get_first("x-handled-by").unwrap_or("?")
                    );
                })
                .with_on_trailers(move |t| {
                    if let Some(val) = t.get_first("x-total-users") {
                        *trailer_slot.lock().unwrap() = val.to_owned();
                    }
                }),
        )
        .await?;

    let fetched = client
        .invoke_remote(
            get_user_method(),
            &GetUserRequest {
                user_id: tarzan_const().user_id,
                ..Default::default()
            },
        )
        .await?;
    println!(
        "   Retrieved user: {:?} (total users trailer: {})",
        fetched.user.as_ref().map(|u| u.name.as_str()),
        total_users_trailer.lock().unwrap()
    );

    // 3. Structured `RpcError` with JSON `InvalidUserDetail` payload.
    match client
        .invoke_remote(
            add_user_method(),
            &AddUserRequest {
                user: User {
                    user_id: 0,
                    name: "Invalid".to_owned(),
                    ..Default::default()
                },
                ..Default::default()
            },
        )
        .await
    {
        Ok(_) => panic!("expected invalid_argument error"),
        Err(err) if err.code == RpcErrorCode::InvalidArgument => {
            let detail = (!err.detail.is_empty())
                .then(|| {
                    InvalidUserDetail::serializer()
                        .from_json(&err.detail, UnrecognizedValues::Keep)
                        .ok()
                })
                .flatten();
            println!(
                "3. Caught expected {}: {:?} -> detail: {:?}",
                err.code, err.message, detail
            );
        }
        Err(err) => return Err(err.into()),
    }

    // 4a. Request-streaming RPC (`BatchAddUsers`) via `invoke_remote` with a Vec.
    let summary1 = client
        .invoke_remote(
            batch_add_users_method(),
            vec![
                User {
                    user_id: 10,
                    name: "Jane Porter".to_owned(),
                    ..Default::default()
                },
                User {
                    user_id: 11,
                    name: "Professor Porter".to_owned(),
                    ..Default::default()
                },
            ],
        )
        .await?;
    println!(
        "4a. BatchAddUsers (vec): added {} users ({:?})",
        summary1.added_count, summary1.user_ids
    );

    // 4b. Request-streaming RPC (`BatchAddUsers`) via `open_stream`.
    let upload = client.open_stream(batch_add_users_method());
    upload
        .write(User {
            user_id: 12,
            name: "Kala".to_owned(),
            ..Default::default()
        })
        .await?;
    upload
        .write(User {
            user_id: 13,
            name: "Terk".to_owned(),
            ..Default::default()
        })
        .await?;
    upload.end();
    let summary2 = upload.response().await?;
    println!(
        "4b. BatchAddUsers (open_stream): added {} users ({:?})",
        summary2.added_count, summary2.user_ids
    );

    // 5. Response-streaming RPC (`WatchUsers`).
    let mut watch = client.invoke_remote(
        watch_users_method(),
        &WatchUsersRequest {
            include_existing: false,
            ..Default::default()
        },
    );
    let _ = watch.headers().await?;

    let client_for_insert = client.clone();
    let insert_task = tokio::spawn(async move {
        client_for_insert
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
    });

    if let Some(event) = watch.next().await {
        let event = event?;
        println!(
            "5. WatchUsers live event: user #{} ({})",
            event.user.user_id, event.user.name
        );
    }
    drop(watch); // Sends RST_STREAM(CANCEL) automatically on Drop.
    insert_task.await??;

    // 6. Full-duplex bidirectional-streaming RPC (`SupportChat`).
    let mut chat = client.open_stream(support_chat_method());
    let outgoing = ["Hi there!", "Are my users saved?"];
    let mut out_idx = 0;

    while let Some(reply) = chat.next().await {
        let reply = reply?;
        println!("6. SupportChat [{}]: {}", reply.sender, reply.text);
        if out_idx < outgoing.len() {
            let text = outgoing[out_idx];
            out_idx += 1;
            chat.write(ChatMessage {
                sender: "alice".to_owned(),
                text: text.to_owned(),
                ..Default::default()
            })
            .await?;
        } else {
            chat.end();
        }
    }

    client.close().await;
    Ok(())
}
