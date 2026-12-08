from dataclasses import dataclass
from typing import Generic, Literal, TypeAlias, TypeVar, Union

from skir._impl.serializer import Serializer

Request = TypeVar("Request")
Response = TypeVar("Response")


@dataclass(frozen=True)
class Method(Generic[Request, Response]):
    """Identifies a non-streaming (unary) procedure (``Request -> Response``) on
    both the client side and the server side.
    """

    name: str
    """Name of the procedure as specified in the ``.skir`` file."""

    number: int
    """A number which uniquely identifies this procedure.

    When it is not specified in the ``.skir`` file, it is obtained by hashing
    the procedure name.
    """

    request_serializer: Serializer[Request]
    """Serializer of request objects."""

    response_serializer: Serializer[Response]
    """Serializer of response objects."""

    doc: str = ""
    """Documentation for this procedure, specified as doc comments in the
    ``.skir`` file. May be empty.
    """

    request_stream: Literal[False] = False
    response_stream: Literal[False] = False


@dataclass(frozen=True)
class ResponseStreamingMethod(Generic[Request, Response]):
    """Identifies a response-streaming procedure (``Request -> stream Response``).

    Supported by SkirRPC (``skir-rpc``).
    """

    name: str
    """Name of the procedure as specified in the ``.skir`` file."""

    number: int
    """A number which uniquely identifies this procedure.

    When it is not specified in the ``.skir`` file, it is obtained by hashing
    the procedure name.
    """

    request_serializer: Serializer[Request]
    """Serializer of request objects."""

    response_serializer: Serializer[Response]
    """Serializer of individual response stream items."""

    doc: str = ""
    """Documentation for this procedure, specified as doc comments in the
    ``.skir`` file. May be empty.
    """

    request_stream: Literal[False] = False
    response_stream: Literal[True] = True


@dataclass(frozen=True)
class RequestStreamingMethod(Generic[Request, Response]):
    """Identifies a request-streaming procedure (``stream Request -> Response``).

    Supported by SkirRPC (``skir-rpc``).
    """

    name: str
    """Name of the procedure as specified in the ``.skir`` file."""

    number: int
    """A number which uniquely identifies this procedure.

    When it is not specified in the ``.skir`` file, it is obtained by hashing
    the procedure name.
    """

    request_serializer: Serializer[Request]
    """Serializer of individual request stream items."""

    response_serializer: Serializer[Response]
    """Serializer of response objects."""

    doc: str = ""
    """Documentation for this procedure, specified as doc comments in the
    ``.skir`` file. May be empty.
    """

    request_stream: Literal[True] = True
    response_stream: Literal[False] = False


@dataclass(frozen=True)
class BidiStreamingMethod(Generic[Request, Response]):
    """Identifies a bidirectional-streaming procedure
    (``stream Request -> stream Response``).

    Supported by SkirRPC (``skir-rpc``).
    """

    name: str
    """Name of the procedure as specified in the ``.skir`` file."""

    number: int
    """A number which uniquely identifies this procedure.

    When it is not specified in the ``.skir`` file, it is obtained by hashing
    the procedure name.
    """

    request_serializer: Serializer[Request]
    """Serializer of individual request stream items."""

    response_serializer: Serializer[Response]
    """Serializer of individual response stream items."""

    doc: str = ""
    """Documentation for this procedure, specified as doc comments in the
    ``.skir`` file. May be empty.
    """

    request_stream: Literal[True] = True
    response_stream: Literal[True] = True


AnyMethod: TypeAlias = Union[
    Method[Request, Response],
    ResponseStreamingMethod[Request, Response],
    RequestStreamingMethod[Request, Response],
    BidiStreamingMethod[Request, Response],
]
"""Union of unary and streaming RPC procedure descriptors."""
