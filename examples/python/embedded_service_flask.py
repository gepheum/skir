# Starts an HTTP/1.1 SkirRPC `Service` embedded in a Flask app (`skir-client`)
# at http://localhost:8787/myapi (Studio UI: http://localhost:8787/myapi?studio).
#
# Use `Service` (or `ServiceAsync`) from `skir-client` when you want a
# zero-dependency HTTP/1.1 unary RPC dispatcher embedded into an existing web
# framework (Flask, FastAPI, Litestar, Django, serverless handlers, etc.).
#
# For a standalone HTTP/2 + streaming SkirRPC server (`RpcServer` from
# `skir-rpc`), see `standalone_server.py`.
#
# Run with:
#   python embedded_service_flask.py
#
# Then call this service from another terminal with:
#   python simple_client.py

import urllib.parse

import skir
from flask import Flask, Response, request
from werkzeug.datastructures import Headers

from skirout import service_skir, user_skir


class ServiceImpl:
    def __init__(self) -> None:
        self._id_to_user: dict[int, user_skir.User] = {}

    def get_user(
        self, req: service_skir.GetUserRequest
    ) -> service_skir.GetUserResponse:
        user = self._id_to_user.get(req.user_id)
        return service_skir.GetUserResponse(user=user)

    def add_user(
        self,
        req: service_skir.AddUserRequest,
        # Optional 2nd parameter receives the metadata passed to `handle_request`
        _req_headers: Headers,
    ) -> service_skir.AddUserResponse:
        user = req.user
        if user.user_id <= 0:
            raise skir.RpcError("invalid_argument", "user_id must be positive")
        self._id_to_user[user.user_id] = user
        return service_skir.AddUserResponse.DEFAULT


def create_flask_app() -> Flask:
    flask_app = Flask(__name__)
    service_impl = ServiceImpl()

    skir_service = skir.Service[Headers]()
    skir_service.add_method(service_skir.AddUser, service_impl.add_user)
    skir_service.add_method(service_skir.GetUser, service_impl.get_user)

    @flask_app.route("/")
    def hello_world() -> str:
        return "Hello, World!"

    @flask_app.route("/myapi", methods=["GET", "POST"])
    def myapi() -> Response:
        if request.method == "POST":
            req_body = request.get_data(as_text=True)
        else:
            req_body = urllib.parse.unquote(request.query_string.decode("utf-8"))
        raw_response = skir_service.handle_request(req_body, request.headers)
        return Response(
            raw_response.data,
            status=raw_response.status_code,
            content_type=raw_response.content_type,
        )

    return flask_app


app = create_flask_app()

if __name__ == "__main__":
    app.run(debug=True, host="localhost", port=8787)
