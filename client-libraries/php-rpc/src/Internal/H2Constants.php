<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

/**
 * RFC 9113 HTTP/2 constants (preface, frame types, flags, settings IDs, and error codes).
 *
 * @internal
 */
final class H2Constants
{
    public const string CLIENT_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
    public const int CLIENT_PREFACE_LEN = 24;

    // Frame types
    public const int FRAME_DATA = 0x00;
    public const int FRAME_HEADERS = 0x01;
    public const int FRAME_PRIORITY = 0x02;
    public const int FRAME_RST_STREAM = 0x03;
    public const int FRAME_SETTINGS = 0x04;
    public const int FRAME_PUSH_PROMISE = 0x05;
    public const int FRAME_PING = 0x06;
    public const int FRAME_GOAWAY = 0x07;
    public const int FRAME_WINDOW_UPDATE = 0x08;
    public const int FRAME_CONTINUATION = 0x09;

    // Frame flags
    public const int FLAG_END_STREAM = 0x01;
    public const int FLAG_ACK = 0x01;
    public const int FLAG_END_HEADERS = 0x04;
    public const int FLAG_PADDED = 0x08;
    public const int FLAG_PRIORITY = 0x20;

    // Settings identifiers
    public const int SETTINGS_HEADER_TABLE_SIZE = 0x01;
    public const int SETTINGS_ENABLE_PUSH = 0x02;
    public const int SETTINGS_MAX_CONCURRENT_STREAMS = 0x03;
    public const int SETTINGS_INITIAL_WINDOW_SIZE = 0x04;
    public const int SETTINGS_MAX_FRAME_SIZE = 0x05;
    public const int SETTINGS_MAX_HEADER_LIST_SIZE = 0x06;

    // Error codes
    public const int NO_ERROR = 0x00;
    public const int PROTOCOL_ERROR = 0x01;
    public const int INTERNAL_ERROR = 0x02;
    public const int FLOW_CONTROL_ERROR = 0x03;
    public const int SETTINGS_TIMEOUT = 0x04;
    public const int STREAM_CLOSED = 0x05;
    public const int FRAME_SIZE_ERROR = 0x06;
    public const int REFUSED_STREAM = 0x07;
    public const int CANCEL = 0x08;
    public const int COMPRESSION_ERROR = 0x09;
    public const int CONNECT_ERROR = 0x0a;
    public const int ENHANCE_YOUR_CALM = 0x0b;
    public const int INADEQUATE_SECURITY = 0x0c;
    public const int HTTP_1_1_REQUIRED = 0x0d;

    public const int DEFAULT_INITIAL_WINDOW_SIZE = 65_535;
    public const int DEFAULT_MAX_FRAME_SIZE = 16_384;
    public const int MAX_ALLOWED_FRAME_SIZE = 16_777_215;
    public const int MAX_FLOW_CONTROL_WINDOW = 0x7fffffff;

    private function __construct() {}
}
