// Sends unary RPCs over HTTP/1.1 using `SimpleRpcClient` (`skir-client`).
//
// `SimpleRpcClient` is compatible with BOTH:
//   - Embedded HTTP/1.1 `Service` (`cargo run --bin start-service`)
//   - Standalone HTTP/2 `RpcServer` (`cargo run --bin standalone-server`)
//
// For streaming RPCs, HTTP/2 multiplexing, compression, interceptors, trailing
// headers, and structured `RpcError` details, see `streaming-client`.
//
// Run with:
//
//     cargo run --bin call-service

use std::time::Duration;

use skir_rust_example::skir_client::{JsonFlavor, SimpleRpcClient, SimpleRpcClientOptions};
use skir_rust_example::skirout::base::service::{
    add_user_method, get_user_method, AddUserRequest, GetUserRequest,
};
use skir_rust_example::skirout::base::user::{tarzan_const, SubscriptionStatus, User};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let client = SimpleRpcClient::with_options(
        "http://localhost:8787/myapi",
        SimpleRpcClientOptions::new()
            .with_default_header("x-client-name", "rust-simple-client")
            .with_default_timeout(Duration::from_secs(5)),
    )?;

    // Add two users.
    for user in [
        User {
            user_id: 42,
            name: "John Doe".to_string(),
            quote: "Coffee is just a socially acceptable form of rage.".to_string(),
            pets: vec![],
            subscription_status: SubscriptionStatus::Free,
            _unrecognized: None,
        },
        tarzan_const().clone(),
    ] {
        let name = user.name.clone();
        let id = user.user_id;
        client
            .invoke_remote(
                add_user_method(),
                &AddUserRequest {
                    user,
                    _unrecognized: None,
                },
            )
            .await?;
        println!("Added user {:?} (id={})", name, id);
    }

    // Retrieve Tarzan.
    let tarzan = tarzan_const();
    let resp = client
        .invoke_remote(
            get_user_method(),
            &GetUserRequest {
                user_id: tarzan.user_id,
                _unrecognized: None,
            },
        )
        .await?;

    match resp.user {
        Some(user) => println!(
            "Got user: {}",
            User::serializer().to_json(&user, JsonFlavor::Readable)
        ),
        None => println!("User not found"),
    }

    Ok(())
}
