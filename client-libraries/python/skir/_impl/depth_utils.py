from skir._impl.binary import decode_int64
from skir._impl.type_adapter import ByteStream


def expect_json_depth_within_limit(json_code: str, max_nesting_depth: int) -> None:
    """
    Rejects JSON whose container nesting exceeds max_nesting_depth, without
    recursive parsing. Scalars have depth 0; arrays and objects add one level,
    even when empty. This is a depth check, not a full JSON validator.
    """
    if max_nesting_depth < 0:
        raise ValueError("max_nesting_depth must be non-negative")
    depth = 0
    in_string = False
    escaped = False
    for ch in json_code:
        if in_string:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
        else:
            if ch == '"':
                in_string = True
            elif ch == "[" or ch == "{":
                depth += 1
                if depth > max_nesting_depth:
                    raise ValueError(
                        f"Maximum JSON nesting depth {max_nesting_depth} exceeded"
                    )
            elif ch == "]" or ch == "}":
                depth -= 1
                if depth < 0:
                    raise ValueError("Unmatched JSON closing delimiter")
    if in_string or depth != 0:
        raise ValueError("Unterminated JSON string or container")


def _skip(stream: ByteStream, count: int) -> None:
    if count < 0 or count > len(stream.buffer) - stream.position:
        raise ValueError("Truncated binary payload")
    stream.position += count


def _decode_length(stream: ByteStream, error_message: str) -> int:
    if stream.position >= len(stream.buffer):
        raise ValueError("Truncated binary payload")
    value = decode_int64(stream)
    if value < 0:
        raise ValueError(error_message)
    return value


def expect_binary_depth_within_limit(
    data: bytes, offset: int, max_nesting_depth: int
) -> None:
    """
    Checks Skir binary data starting at offset (positioned right after the
    "skir" prefix when called from from_bytes). Does not mutate the caller's
    buffer or stream. Binary arrays and value-bearing enum wrappers add one
    nesting level; scalar values have depth 0.
    """
    if max_nesting_depth < 0:
        raise ValueError("max_nesting_depth must be non-negative")
    stream = ByteStream(data, position=offset, keep_unrecognized_values=False)
    end = len(data)
    remaining: list[int] = [1]
    while remaining:
        if remaining[-1] == 0:
            remaining.pop()
            continue
        remaining[-1] -= 1
        if stream.position >= end:
            raise ValueError("Truncated binary payload")
        wire = stream.buffer[stream.position]
        stream.position += 1
        children = 0
        if wire == 232 or wire == 236:
            _skip(stream, 2)
        elif wire == 233 or wire == 237 or wire == 240:
            _skip(stream, 4)
        elif wire == 234 or wire == 238 or wire == 239 or wire == 241:
            _skip(stream, 8)
        elif wire == 235:
            _skip(stream, 1)
        elif wire == 243 or wire == 245:
            length = _decode_length(stream, "Negative binary byte length")
            _skip(stream, length)
        elif wire == 247 or 251 <= wire <= 254:
            children = 1
        elif wire == 248:
            children = 2
        elif wire == 249:
            children = 3
        elif wire == 250:
            children = _decode_length(stream, "Negative binary element count")
        if 246 <= wire <= 254:
            if len(remaining) > max_nesting_depth:
                raise ValueError(
                    f"Maximum binary nesting depth {max_nesting_depth} exceeded"
                )
        if children > 0:
            remaining.append(children)
    if stream.position != end:
        raise ValueError("Extra bytes after binary value")
