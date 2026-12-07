import datetime
import math
import re
import time
from typing import Final, Union

from skir import Timestamp

DeadlineInput = Union[datetime.datetime, Timestamp, float]

_TIMEOUT_HEADER_RE: Final[re.Pattern[str]] = re.compile(r"^([0-9]{1,8})([HMSeumn])$")


def deadline_to_epoch_millis(deadline: DeadlineInput) -> float:
    """Converts a deadline (`datetime`, Skir `Timestamp`, or Unix epoch seconds) into Unix epoch milliseconds."""
    if isinstance(deadline, Timestamp):
        return float(deadline.unix_millis)
    if isinstance(deadline, datetime.datetime):
        return deadline.timestamp() * 1000.0
    return float(deadline) * 1000.0


def format_timeout_header(timeout_ms: float) -> str:
    """Formats a duration in milliseconds into the compact `skir-timeout` wire grammar (`<1..8 digits><unit>`)."""
    clamped_ms = max(1, int(math.ceil(timeout_ms)))
    if clamped_ms < 100_000_000:
        return f"{clamped_ms}m"
    seconds = int(math.ceil(clamped_ms / 1_000.0))
    if seconds < 100_000_000:
        return f"{seconds}S"
    minutes = int(math.ceil(seconds / 60.0))
    if minutes < 100_000_000:
        return f"{minutes}M"
    hours = min(99_999_999, int(math.ceil(minutes / 60.0)))
    return f"{hours}H"


def parse_timeout_header(raw: str | None) -> float | None:
    """Parses a `skir-timeout` (or `grpc-timeout`) wire header into milliseconds, or `None` if absent/invalid."""
    if not raw:
        return None
    match = _TIMEOUT_HEADER_RE.match(raw.strip())
    if not match:
        return None
    value = int(match.group(1))
    unit = match.group(2)
    if unit == "H":
        return float(value * 3_600_000)
    if unit == "M":
        return float(value * 60_000)
    if unit == "S":
        return float(value * 1_000)
    if unit == "m":
        return float(value)
    if unit == "u":
        return float(max(1, int(math.ceil(value / 1_000.0))))
    if unit == "n":
        return float(max(1, int(math.ceil(value / 1_000_000.0))))
    return None


def resolve_effective_deadline_ms(
    *,
    timeout_secs: float | None = None,
    deadline: DeadlineInput | None = None,
    parent_deadline_epoch_ms: float | None = None,
    default_timeout_secs: float | None = None,
) -> float | None:
    result = parent_deadline_epoch_ms
    if deadline is not None:
        d_ms = deadline_to_epoch_millis(deadline)
        result = d_ms if result is None else min(result, d_ms)
    effective_timeout = timeout_secs
    if (
        effective_timeout is None
        and deadline is None
        and parent_deadline_epoch_ms is None
    ):
        effective_timeout = default_timeout_secs
    if effective_timeout is not None:
        d_ms = (time.time() * 1000.0) + (effective_timeout * 1000.0)
        result = d_ms if result is None else min(result, d_ms)
    return result
