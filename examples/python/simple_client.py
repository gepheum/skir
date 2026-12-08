# Sends unary RPCs over HTTP/1.1 using `SimpleRpcClient` (`skir-client`),
# which has zero third-party dependencies and supports both synchronous
# (`invoke_remote`) and asynchronous (`await invoke_remote_async`) calls.
#
# As an HTTP/1.1 SkirRPC client, `SimpleRpcClient` is compatible with BOTH:
#   - Embedded HTTP/1.1 services (`embedded_service_flask.py`,
#     `embedded_service_fastapi.py`, `embedded_service_litestar.py`)
#   - Standalone HTTP/2 `RpcServer` (`standalone_server.py` from `skir-rpc`)
#
# For streaming RPCs, HTTP/2 multiplexing, compression, interceptors, trailing
# headers, and typed `RpcError` details, see `streaming_client.py`.
#
# Run with:
#   python simple_client.py

from skir import SimpleRpcClient

from skirout import service_skir, user_skir


def run_simple_client_demo(
    service_url: str = "http://localhost:8787/myapi",
) -> None:
    client = SimpleRpcClient(
        service_url,
        headers={"x-client-name": "simple-client"},
    )

    print("Adding 2 users: John Doe and Tarzan")

    client.invoke_remote(
        service_skir.AddUser,
        service_skir.AddUserRequest(
            user=user_skir.User.partial(
                user_id=42,
                name="John Doe",
            )
        ),
    )

    client.invoke_remote(
        service_skir.AddUser,
        service_skir.AddUserRequest(user=user_skir.TARZAN),
    )

    print("Done")

    found_user = client.invoke_remote(
        service_skir.GetUser,
        service_skir.GetUserRequest(user_id=123),
        http_method="GET",
        # ^ defaults to "POST"; `http_method="GET"` sends a cacheable GET query
    )

    # Log the retrieved user (Tarzan)
    print(f"Found user: {found_user.user}")


if __name__ == "__main__":
    run_simple_client_demo()
