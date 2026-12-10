using System.Buffers.Binary;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using SkirClient;

namespace SkirRpc;

/// <summary>
/// Wire protocol constants, 5-byte length-prefixed envelope framing, timeout header encoding/parsing,
/// and reserved header filtering for SkirRPC (<c>application/skir</c>).
/// </summary>
public static partial class WireProtocol
{
    /// <summary>Default maximum uncompressed message payload size (4 MiB).</summary>
    public const int DefaultMaxMessageBytes = 4 * 1024 * 1024;

    /// <summary>Default minimum uncompressed payload size (bytes) before applying compression.</summary>
    public const int DefaultMinCompressionBytes = 256;

    /// <summary>Frame flag bit 0 (<c>0x01</c>): payload is compressed with negotiated <c>skir-encoding</c>.</summary>
    public const byte FrameFlagCompressed = 0x01;

    /// <summary>Frame flag bit 1 (<c>0x02</c>): terminal End-Of-Stream JSON envelope frame.</summary>
    public const byte FrameFlagEndStream = 0x02;

    /// <summary>Canonical MIME content-type for SkirRPC framed streams.</summary>
    public const string ContentTypeSkir = "application/skir";

    /// <summary>Reserved HTTP / SkirRPC protocol headers excluded from user metadata maps.</summary>
    public static readonly IReadOnlySet<string> ReservedProtocolHeaders = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
    {
        "content-type",
        "content-length",
        "content-encoding",
        "transfer-encoding",
        "connection",
        "keep-alive",
        "upgrade",
        "host",
        "te",
        "skir-status",
        "skir-message",
        "skir-error-details-bin",
        "skir-status-details-bin",
        "skir-encoding",
        "skir-accept-encoding",
        "skir-timeout",
    };

    [GeneratedRegex("^[a-z0-9._-]+$", RegexOptions.CultureInvariant)]
    private static partial Regex ValidHeaderKeyRegex();

    [GeneratedRegex("^([0-9]{1,8})([HMSumn])$", RegexOptions.CultureInvariant)]
    private static partial Regex TimeoutHeaderRegex();

    /// <summary>Returns <see langword="true"/> if <paramref name="contentType"/> is <c>application/skir</c>.</summary>
    public static bool IsFramedContentType(string? contentType)
    {
        if (string.IsNullOrWhiteSpace(contentType))
            return false;
        int semi = contentType.IndexOf(';');
        string mediaType = (semi >= 0 ? contentType[..semi] : contentType).Trim();
        return string.Equals(mediaType, ContentTypeSkir, StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>
    /// Rejects JSON whose container nesting exceeds <paramref name="maxNestingDepth"/>,
    /// without recursive parsing.
    /// </summary>
    internal static void ExpectJsonDepthWithinLimit(string jsonCode, int maxNestingDepth)
    {
        if (maxNestingDepth < 0)
            throw new ArgumentException("maxNestingDepth must be non-negative", nameof(maxNestingDepth));

        int depth = 0;
        bool inString = false;
        bool escaped = false;
        foreach (char c in jsonCode)
        {
            if (inString)
            {
                if (escaped)
                {
                    escaped = false;
                }
                else if (c == '\\')
                {
                    escaped = true;
                }
                else if (c == '"')
                {
                    inString = false;
                }
            }
            else
            {
                switch (c)
                {
                    case '"':
                        inString = true;
                        break;
                    case '[':
                    case '{':
                        depth++;
                        if (depth > maxNestingDepth)
                            throw new ArgumentException($"Maximum JSON nesting depth {maxNestingDepth} exceeded");
                        break;
                    case ']':
                    case '}':
                        depth--;
                        if (depth < 0)
                            throw new ArgumentException("Unmatched JSON closing delimiter");
                        break;
                }
            }
        }
        if (inString || depth != 0)
            throw new ArgumentException("Unterminated JSON string or container");
    }

    /// <summary>Serializes a Skir message into compact Skir binary bytes.</summary>
    public static byte[] SerializeMessage<T>(Serializer<T> serializer, T value) =>
        serializer.ToBytes(value);

    /// <summary>
    /// Deserializes uncompressed payload bytes into a Skir message via <see cref="Serializer{T}.FromBytes"/>
    /// (which transparently accepts both Skir binary and UTF-8 JSON payloads).
    /// </summary>
    public static T DeserializeMessage<T>(
        Serializer<T> serializer,
        byte[] payload,
        bool keepUnrecognizedValues,
        int maxNestingDepth = -1)
    {
        try
        {
            return serializer.FromBytes(
                payload,
                keepUnrecognizedValues: keepUnrecognizedValues,
                maxNestingDepth: maxNestingDepth);
        }
        catch (Exception ex)
        {
            throw new RpcException(
                RpcErrorCode.InvalidArgument,
                $"Failed to decode Skir message: {ex.Message}",
                innerException: ex);
        }
    }

    /// <summary>Encodes an uncompressed message payload into a 5-byte length-prefixed frame.</summary>
    public static byte[] EncodeEnvelopeFrame(
        ReadOnlySpan<byte> uncompressedPayload,
        ICompressionCodec? codec = null,
        int minCompressionBytes = DefaultMinCompressionBytes,
        int maxSendMessageBytes = DefaultMaxMessageBytes)
    {
        if (uncompressedPayload.Length > maxSendMessageBytes)
        {
            throw new RpcException(
                RpcErrorCode.ResourceExhausted,
                $"Outbound message size ({uncompressedPayload.Length} bytes) exceeds maximum ({maxSendMessageBytes} bytes)");
        }

        codec ??= CompressionCodecs.Identity;
        byte flags = 0;
        byte[] wirePayload;
        if (!string.Equals(codec.Name, "identity", StringComparison.OrdinalIgnoreCase) &&
            uncompressedPayload.Length >= minCompressionBytes)
        {
            wirePayload = codec.Compress(uncompressedPayload);
            flags |= FrameFlagCompressed;
        }
        else
        {
            wirePayload = uncompressedPayload.ToArray();
        }

        return BuildRawFrame(flags, wirePayload);
    }

    /// <summary>Encodes a terminal <c>0x02</c> End-Of-Stream status and trailers envelope frame.</summary>
    public static byte[] EncodeEndStreamFrame(
        EndStreamEnvelope envelope,
        ICompressionCodec? codec = null,
        int minCompressionBytes = DefaultMinCompressionBytes,
        int maxSendMessageBytes = DefaultMaxMessageBytes)
    {
        var obj = new JsonObject
        {
            ["code"] = envelope.Code.HasValue ? envelope.Code.Value.ToWireNumber() : 0,
        };
        if (!string.IsNullOrEmpty(envelope.Message))
            obj["message"] = envelope.Message;
        if (envelope.Details.Count > 0)
            obj["details"] = RpcException.EncodeErrorDetailsBase64(envelope.Details);

        var trailersObj = HeadersToJsonObject(envelope.Trailers);
        if (trailersObj.Count > 0)
            obj["trailers"] = trailersObj;

        byte[] uncompressed = Encoding.UTF8.GetBytes(obj.ToJsonString());
        if (uncompressed.Length > maxSendMessageBytes)
        {
            throw new RpcException(
                RpcErrorCode.ResourceExhausted,
                $"End-of-stream frame ({uncompressed.Length} bytes) exceeds maximum ({maxSendMessageBytes} bytes)");
        }

        codec ??= CompressionCodecs.Identity;
        byte flags = FrameFlagEndStream;
        byte[] wirePayload;
        if (!string.Equals(codec.Name, "identity", StringComparison.OrdinalIgnoreCase) &&
            uncompressed.Length >= minCompressionBytes)
        {
            wirePayload = codec.Compress(uncompressed);
            flags |= FrameFlagCompressed;
        }
        else
        {
            wirePayload = uncompressed;
        }

        return BuildRawFrame(flags, wirePayload);
    }

    /// <summary>Decodes an uncompressed <c>0x02</c> End-Of-Stream JSON payload.</summary>
    public static EndStreamEnvelope DecodeEndStreamPayload(ReadOnlySpan<byte> payload)
    {
        JsonNode? root;
        try
        {
            root = JsonNode.Parse(payload);
        }
        catch (Exception ex)
        {
            throw new RpcException(
                RpcErrorCode.Internal,
                $"Invalid JSON in SkirRPC end-of-stream frame: {ex.Message}",
                innerException: ex);
        }

        if (root is not JsonObject obj)
            throw new RpcException(RpcErrorCode.Internal, "Malformed SkirRPC end-of-stream frame payload");

        RpcErrorCode? code = null;
        if (obj.TryGetPropertyValue("code", out JsonNode? codeNode) && codeNode is JsonValue codeVal)
        {
            if (codeVal.TryGetValue<int>(out int num))
            {
                code = num == 0 ? null : RpcErrorCodeExtensions.FromWireNumber(num);
            }
            else if (codeVal.TryGetValue<string>(out string? str))
            {
                if (string.Equals(str.Trim(), "ok", StringComparison.OrdinalIgnoreCase) || str.Trim() == "0")
                    code = null;
                else
                    code = RpcErrorCodeExtensions.TryParse(str, out var parsed) ? parsed : RpcErrorCode.Unknown;
            }
        }
        else
        {
            code = RpcErrorCode.Unknown;
        }

        string? message = null;
        if (obj.TryGetPropertyValue("message", out JsonNode? msgNode) &&
            msgNode is JsonValue msgVal &&
            msgVal.TryGetValue<string>(out string? msgStr))
        {
            message = msgStr;
        }

        IReadOnlyList<PackedErrorDetail> details = Array.Empty<PackedErrorDetail>();
        if (obj.TryGetPropertyValue("details", out JsonNode? detNode) &&
            detNode is JsonValue detVal &&
            detVal.TryGetValue<string>(out string? detB64) &&
            !string.IsNullOrEmpty(detB64))
        {
            try
            {
                details = RpcException.DecodeErrorDetailsBase64(detB64);
            }
            catch (Exception ex)
            {
                throw new RpcException(
                    RpcErrorCode.Internal,
                    $"Malformed error details in end-of-stream frame: {ex.Message}",
                    innerException: ex);
            }
        }

        var trailersBuilder = new Headers.Builder();
        if (obj.TryGetPropertyValue("trailers", out JsonNode? trNode) && trNode is JsonObject trObj)
        {
            foreach (var kv in trObj)
            {
                string key = kv.Key.ToLowerInvariant();
                if (ReservedProtocolHeaders.Contains(key) || !ValidHeaderKeyRegex().IsMatch(key))
                    continue;
                if (kv.Value is JsonArray arr)
                {
                    foreach (var item in arr)
                    {
                        if (item is JsonValue v && v.TryGetValue<string>(out string? s))
                            trailersBuilder.Append(key, s);
                    }
                }
            }
        }

        return new EndStreamEnvelope(code, message, details, trailersBuilder.Build());
    }

    /// <summary>Builds a raw 5-byte length-prefixed frame.</summary>
    public static byte[] BuildRawFrame(byte flags, ReadOnlySpan<byte> payload)
    {
        byte[] frame = new byte[5 + payload.Length];
        frame[0] = flags;
        BinaryPrimitives.WriteUInt32BigEndian(frame.AsSpan(1, 4), (uint)payload.Length);
        payload.CopyTo(frame.AsSpan(5));
        return frame;
    }

    /// <summary>Formats a timeout duration in milliseconds into the <c>skir-timeout</c> wire format.</summary>
    public static string FormatTimeoutHeader(long timeoutMs)
    {
        long clampedMs = Math.Max(1L, timeoutMs);
        if (clampedMs < 100_000_000L)
            return $"{clampedMs}m";
        long seconds = (clampedMs + 999L) / 1000L;
        if (seconds < 100_000_000L)
            return $"{seconds}S";
        long minutes = (seconds + 59L) / 60L;
        if (minutes < 100_000_000L)
            return $"{minutes}M";
        long hours = Math.Min(99_999_999L, (minutes + 59L) / 60L);
        return $"{hours}H";
    }

    /// <summary>Parses a <c>skir-timeout</c> (or <c>grpc-timeout</c>) header into a <see cref="TimeSpan"/>.</summary>
    public static TimeSpan? ParseTimeoutHeader(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return null;
        var match = TimeoutHeaderRegex().Match(raw.Trim());
        if (!match.Success)
            return null;
        long value = long.Parse(match.Groups[1].Value);
        return match.Groups[2].Value switch
        {
            "H" => TimeSpan.FromHours(value),
            "M" => TimeSpan.FromMinutes(value),
            "S" => TimeSpan.FromSeconds(value),
            "m" => TimeSpan.FromMilliseconds(value),
            "u" => TimeSpan.FromMilliseconds(Math.Max(1L, (value + 999L) / 1000L)),
            "n" => TimeSpan.FromMilliseconds(Math.Max(1L, (value + 999_999L) / 1_000_000L)),
            _ => null,
        };
    }

    /// <summary>Filters incoming HTTP headers, removing pseudo-headers and reserved SkirRPC protocol headers.</summary>
    public static Headers FilterIncomingHeaders(IEnumerable<KeyValuePair<string, IEnumerable<string>>> rawHeaders)
    {
        var builder = new Headers.Builder();
        foreach (var kv in rawHeaders)
        {
            if (kv.Key.StartsWith(':'))
                continue;
            string key = kv.Key.Trim().ToLowerInvariant();
            if (ReservedProtocolHeaders.Contains(key) || !ValidHeaderKeyRegex().IsMatch(key))
                continue;
            foreach (string val in kv.Value)
                builder.Append(key, val);
        }
        return builder.Build();
    }

    private static JsonObject HeadersToJsonObject(Headers headers)
    {
        var obj = new JsonObject();
        foreach (var kv in headers.ToMultiMap())
        {
            string key = kv.Key.ToLowerInvariant();
            if (ReservedProtocolHeaders.Contains(key) || kv.Value.Count == 0)
                continue;
            var arr = new JsonArray();
            foreach (string val in kv.Value)
                arr.Add(val);
            obj[key] = arr;
        }
        return obj;
    }
}

/// <summary>
/// Terminal End-Of-Stream status and trailing headers decoded from a <c>0x02</c> frame.
/// <see cref="Code"/> is <see langword="null"/> when status is <c>0</c> (<c>"ok"</c>).
/// </summary>
public sealed record EndStreamEnvelope(
    RpcErrorCode? Code,
    string? Message,
    IReadOnlyList<PackedErrorDetail> Details,
    Headers Trailers)
{
    /// <summary>Returns <see langword="true"/> when the RPC completed with status <c>ok</c> (<c>0</c>).</summary>
    public bool IsOk => !Code.HasValue;
}

/// <summary>One decoded frame emitted by <see cref="FrameDecoder"/>.</summary>
public sealed class DecodedFrame
{
    /// <summary>True when this frame is a terminal <c>0x02</c> End-Of-Stream envelope.</summary>
    public bool IsEndStream { get; }

    /// <summary>Uncompressed Skir message bytes (non-null when <see cref="IsEndStream"/> is false).</summary>
    public byte[]? MessagePayload { get; }

    /// <summary>Decoded End-Of-Stream envelope (non-null when <see cref="IsEndStream"/> is true).</summary>
    public EndStreamEnvelope? EndStream { get; }

    private DecodedFrame(byte[] payload)
    {
        IsEndStream = false;
        MessagePayload = payload;
    }

    private DecodedFrame(EndStreamEnvelope envelope)
    {
        IsEndStream = true;
        EndStream = envelope;
    }

    /// <summary>Creates a message frame.</summary>
    public static DecodedFrame Message(byte[] payload) => new(payload);

    /// <summary>Creates an End-Of-Stream frame.</summary>
    public static DecodedFrame EndOfStream(EndStreamEnvelope envelope) => new(envelope);
}

/// <summary>
/// Stateful streaming decoder for 5-byte length-prefixed SkirRPC frames.
/// Handles arbitrary chunk boundaries, decompression, size limits, and truncated-frame detection.
/// </summary>
public sealed class FrameDecoder
{
    private readonly int _maxReceiveMessageBytes;
    private readonly ICompressionCodec _codec;
    private byte[] _buffer = Array.Empty<byte>();
    private int _offset;
    private int _count;

    /// <summary>Whether a terminal <c>0x02</c> End-Of-Stream frame has been decoded.</summary>
    public bool HasReceivedEndStream { get; private set; }

    /// <summary>Number of unconsumed buffered bytes remaining.</summary>
    public int BufferedBytes => _count;

    /// <summary>Creates a new <see cref="FrameDecoder"/>.</summary>
    public FrameDecoder(
        int maxReceiveMessageBytes = WireProtocol.DefaultMaxMessageBytes,
        ICompressionCodec? codec = null)
    {
        _maxReceiveMessageBytes = maxReceiveMessageBytes;
        _codec = codec ?? CompressionCodecs.Identity;
    }

    /// <summary>Pushes an incoming byte chunk and returns all complete frames decoded so far.</summary>
    public List<DecodedFrame> Push(ReadOnlySpan<byte> chunk)
    {
        if (chunk.Length > 0)
            Append(chunk);

        var frames = new List<DecodedFrame>();
        while (_count >= 5)
        {
            byte flags = _buffer[_offset];
            if ((flags & ~0x03) != 0)
            {
                throw new RpcException(
                    RpcErrorCode.Internal,
                    $"Unknown SkirRPC frame flag bits: 0x{flags:X2}");
            }

            uint wireLenU32 = BinaryPrimitives.ReadUInt32BigEndian(_buffer.AsSpan(_offset + 1, 4));
            if (wireLenU32 > (uint)_maxReceiveMessageBytes)
            {
                throw new RpcException(
                    RpcErrorCode.ResourceExhausted,
                    $"Inbound frame size ({wireLenU32} bytes) exceeds maximum ({_maxReceiveMessageBytes} bytes)");
            }

            int wireLen = (int)wireLenU32;
            if (_count < 5 + wireLen)
                break;

            ReadOnlySpan<byte> wirePayload = _buffer.AsSpan(_offset + 5, wireLen);
            bool isCompressed = (flags & WireProtocol.FrameFlagCompressed) != 0;
            bool isEndStream = (flags & WireProtocol.FrameFlagEndStream) != 0;

            byte[] uncompressed = isCompressed
                ? _codec.Decompress(wirePayload, _maxReceiveMessageBytes)
                : wirePayload.ToArray();

            Consume(5 + wireLen);

            if (isEndStream)
            {
                HasReceivedEndStream = true;
                frames.Add(DecodedFrame.EndOfStream(WireProtocol.DecodeEndStreamPayload(uncompressed)));
            }
            else
            {
                frames.Add(DecodedFrame.Message(uncompressed));
            }
        }

        return frames;
    }

    /// <summary>
    /// Verifies that no partial trailing frame bytes remain at EOF; throws
    /// <see cref="RpcErrorCode.DataLoss"/> if truncated bytes exist.
    /// </summary>
    public void Finish()
    {
        if (_count > 0)
        {
            throw new RpcException(
                RpcErrorCode.DataLoss,
                $"Truncated SkirRPC frame at end of stream ({_count} trailing bytes)");
        }
    }

    private void Append(ReadOnlySpan<byte> chunk)
    {
        if (_count == 0)
            _offset = 0;

        if (_offset + _count + chunk.Length > _buffer.Length)
        {
            int required = _count + chunk.Length;
            int newSize = Math.Max(required, Math.Max(256, _buffer.Length * 2));
            byte[] next = new byte[newSize];
            if (_count > 0)
                Buffer.BlockCopy(_buffer, _offset, next, 0, _count);
            _buffer = next;
            _offset = 0;
        }

        chunk.CopyTo(_buffer.AsSpan(_offset + _count));
        _count += chunk.Length;
    }

    private void Consume(int bytes)
    {
        _offset += bytes;
        _count -= bytes;
        if (_count == 0)
            _offset = 0;
    }
}
