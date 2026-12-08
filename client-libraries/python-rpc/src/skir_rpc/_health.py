import asyncio
from collections.abc import AsyncIterator, Callable
from typing import Final, Literal

from skir import (
    Method,
    ResponseStreamingMethod,
    RpcError,
    primitive_serializer,
)

from skir_rpc._framing import AsyncPushQueue

ServingStatus = Literal["SERVING", "NOT_SERVING", "UNKNOWN", "SERVICE_UNKNOWN"]
"""Serving status values reported by SkirRPC's built-in health service."""

_STR_SER: Final = primitive_serializer("string")

HealthCheckMethod: Final[Method[str, str]] = Method(
    name="skir.health.Check",
    number=-1,
    request_serializer=_STR_SER,
    response_serializer=_STR_SER,
    doc="Checks the serving health status of a named service (or '' for the overall server).",
)
"""Built-in Health Check unary method (``service_name: str -> ServingStatus``).
Method number ``-1`` is reserved for SkirRPC health checks.
"""

HealthWatchMethod: Final[ResponseStreamingMethod[str, str]] = ResponseStreamingMethod(
    name="skir.health.Watch",
    number=-2,
    request_serializer=_STR_SER,
    response_serializer=_STR_SER,
    doc="Streams serving health status updates for a named service (or '' for the overall server).",
)
"""Built-in Health Watch server-streaming method
(``service_name: str -> stream ServingStatus``). Method number ``-2`` is
reserved for SkirRPC health watches; immediately emits the current status and
streams updates whenever health changes.
"""


class HealthRegistry:
    """Manages per-service health state and notifies active `HealthWatch` streams."""

    def __init__(self) -> None:
        self._statuses: dict[str, ServingStatus] = {"": "SERVING"}
        self._watchers: dict[str, set[Callable[[ServingStatus], None]]] = {}

    def set_status(self, service: str, status: ServingStatus) -> None:
        self._statuses[service] = status
        listeners = self._watchers.get(service)
        if listeners:
            for fn in list(listeners):
                fn(status)

    def get_status(self, service: str) -> ServingStatus | None:
        return self._statuses.get(service)

    def handle_check(self, service: str) -> str:
        status = self._statuses.get(service)
        if status is None:
            raise RpcError(
                "not_found",
                f"Unknown health service '{service}'",
            )
        return status

    async def handle_watch(
        self,
        service: str,
        cancelled_event: asyncio.Event,
    ) -> AsyncIterator[str]:
        if cancelled_event.is_set():
            return
        queue: AsyncPushQueue[ServingStatus] = AsyncPushQueue()
        initial: ServingStatus = self._statuses.get(service) or "SERVICE_UNKNOWN"
        queue.push(initial)
        last_sent = initial

        def on_change(next_status: ServingStatus) -> None:
            nonlocal last_sent
            if next_status != last_sent:
                last_sent = next_status
                queue.push(next_status)

        bucket = self._watchers.setdefault(service, set())
        bucket.add(on_change)

        async def watch_cancel() -> None:
            await cancelled_event.wait()
            bucket.discard(on_change)
            queue.close()

        cancel_task = asyncio.create_task(watch_cancel())
        try:
            async for status in queue:
                yield status
        finally:
            bucket.discard(on_change)
            cancel_task.cancel()
