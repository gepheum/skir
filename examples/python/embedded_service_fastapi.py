# Starts an HTTP/1.1 SkirRPC `ServiceAsync` embedded in a FastAPI app (`skir-client`)
# at http://localhost:8787/myapi (Studio UI: http://localhost:8787/myapi?studio).
#
# For a standalone HTTP/2 + streaming SkirRPC server (`RpcServer` from
# `skir-rpc`), see `standalone_server.py`.
#
# Run with:
#   uvicorn embedded_service_fastapi:app --host localhost --port 8787
#
# Then call this service from another terminal with:
#   python simple_client.py

import urllib.parse

import skir
from fastapi import FastAPI, Request, Response

from skirout import service_skir, user_skir


class ServiceImpl:
    def __init__(self) -> None:
        self._id_to_user: dict[int, user_skir.User] = {}

    async def get_user(
        self, req: service_skir.GetUserRequest
    ) -> service_skir.GetUserResponse:
        user = self._id_to_user.get(req.user_id)
        return service_skir.GetUserResponse(user=user)

    async def add_user(
        self,
        req: service_skir.AddUserRequest,
        _req_headers: dict[str, str],
    ) -> service_skir.AddUserResponse:
        user = req.user
        if user.user_id <= 0:
            raise skir.RpcError("invalid_argument", "user_id must be positive")
        self._id_to_user[user.user_id] = user
        return service_skir.AddUserResponse.DEFAULT


def create_fastapi_app() -> FastAPI:
    fastapi_app = FastAPI()
    service_impl = ServiceImpl()

    skir_service = skir.ServiceAsync[dict[str, str]]()
    skir_service.add_method(service_skir.AddUser, service_impl.add_user)
    skir_service.add_method(service_skir.GetUser, service_impl.get_user)

    @fastapi_app.get("/")
    async def hello_world() -> str:
        return "Hello, World!"

    @fastapi_app.api_route("/myapi", methods=["GET", "POST"])
    async def myapi(request: Request) -> Response:
        if request.method == "POST":
            req_body = (await request.body()).decode("utf-8")
        else:
            req_body = urllib.parse.unquote(
                request.url.query.encode("utf-8").decode("utf-8")
            )
        req_headers = dict(request.headers)
        raw_response = await skir_service.handle_request(req_body, req_headers)
        return Response(
            content=raw_response.data,
            status_code=raw_response.status_code,
            media_type=raw_response.content_type,
        )

    return fastapi_app


app = create_fastapi_app()
