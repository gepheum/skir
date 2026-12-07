from dataclasses import dataclass
from typing import Generic, Literal, TypeAlias, TypeVar, Union

from skir._impl.serializer import Serializer

Request = TypeVar("Request")
Response = TypeVar("Response")


@dataclass(frozen=True)
class Method(Generic[Request, Response]):
    """Identifies a non-streaming procedure (the "P" in "RPC") on both client side and server side."""

    name: str
    number: int
    request_serializer: Serializer[Request]
    response_serializer: Serializer[Response]
    doc: str = ""
    request_stream: Literal[False] = False
    response_stream: Literal[False] = False


@dataclass(frozen=True)
class ResponseStreamingMethod(Generic[Request, Response]):
    """Identifies a response-streaming procedure (`Request -> stream Response`)."""

    name: str
    number: int
    request_serializer: Serializer[Request]
    response_serializer: Serializer[Response]
    doc: str = ""
    request_stream: Literal[False] = False
    response_stream: Literal[True] = True


@dataclass(frozen=True)
class RequestStreamingMethod(Generic[Request, Response]):
    """Identifies a request-streaming procedure (`stream Request -> Response`)."""

    name: str
    number: int
    request_serializer: Serializer[Request]
    response_serializer: Serializer[Response]
    doc: str = ""
    request_stream: Literal[True] = True
    response_stream: Literal[False] = False


@dataclass(frozen=True)
class BidiStreamingMethod(Generic[Request, Response]):
    """Identifies a bidirectional-streaming procedure (`stream Request -> stream Response`)."""

    name: str
    number: int
    request_serializer: Serializer[Request]
    response_serializer: Serializer[Response]
    doc: str = ""
    request_stream: Literal[True] = True
    response_stream: Literal[True] = True


AnyMethod: TypeAlias = Union[
    Method[Request, Response],
    ResponseStreamingMethod[Request, Response],
    RequestStreamingMethod[Request, Response],
    BidiStreamingMethod[Request, Response],
]
