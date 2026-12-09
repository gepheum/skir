using System.Buffers.Binary;
using System.Diagnostics.CodeAnalysis;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace SkirClient;

/// <summary>
/// Serialized typed error detail attached to an <see cref="RpcException"/>.
/// </summary>
public sealed class PackedErrorDetail
{
    /// <summary>
    /// Deterministic Skir type identifier (for example <c>"record:errors.skir:QuotaFailure"</c>
    /// or <c>"primitive:string"</c>).
    /// </summary>
    public string TypeId { get; }

    /// <summary>
    /// Encoded payload bytes (dense JSON UTF-8 on write; decoded via <see cref="Serializer{T}.FromBytes"/>).
    /// </summary>
    public byte[] Payload { get; }

    /// <summary>Creates a new packed error detail.</summary>
    public PackedErrorDetail(string typeId, byte[] payload)
    {
        TypeId = typeId ?? throw new ArgumentNullException(nameof(typeId));
        Payload = payload ?? throw new ArgumentNullException(nameof(payload));
    }
}

/// <summary>
/// Canonical exception thrown by SkirRPC handlers, interceptors, and clients
/// (<see cref="SimpleRpcClient"/> and <c>StreamingRpcClient</c> in <c>SkirRpc</c>).
/// <para>
/// Carries one of the 16 canonical <see cref="RpcErrorCode"/> values, optional trailing
/// <see cref="Headers"/>, and zero or more typed Skir error detail payloads attached via
/// <see cref="WithDetail{T}"/> and extracted via <see cref="GetDetail{T}"/>,
/// <see cref="TryGetDetail{T}"/>, or <see cref="GetDetails{T}"/>.
/// </para>
/// </summary>
public sealed class RpcException : Exception
{
    private readonly List<PackedErrorDetail> _details;

    /// <summary>The canonical SkirRPC error code.</summary>
    public RpcErrorCode Code { get; }

    /// <summary>Optional response/trailing headers associated with this error (never null).</summary>
    public Headers Headers { get; }

    /// <summary>Raw packed error details attached to this exception.</summary>
    public IReadOnlyList<PackedErrorDetail> RawDetails => _details;

    /// <summary>Creates a new <see cref="RpcException"/>.</summary>
    public RpcException(
        RpcErrorCode code,
        string message,
        Headers? headers = null,
        IEnumerable<PackedErrorDetail>? details = null,
        Exception? innerException = null)
        : base(message, innerException)
    {
        Code = code;
        Headers = headers ?? Headers.Empty;
        _details = details is null ? [] : [.. details];
    }

    /// <summary>
    /// Attaches a typed Skir error detail payload to this exception and returns <see langword="this"/>
    /// for fluent chaining.
    /// </summary>
    public RpcException WithDetail<T>(Serializer<T> serializer, T detail)
    {
        ArgumentNullException.ThrowIfNull(serializer);
        _details.Add(PackErrorDetail(serializer, detail));
        return this;
    }

    /// <summary>
    /// Returns the first attached detail matching <paramref name="serializer"/>'s Skir type,
    /// or <see langword="default"/> if none is present.
    /// </summary>
    public T? GetDetail<T>(Serializer<T> serializer)
    {
        return TryGetDetail(serializer, out T? value) ? value : default;
    }

    /// <summary>
    /// Attempts to decode the first attached detail matching <paramref name="serializer"/>'s Skir type.
    /// </summary>
    public bool TryGetDetail<T>(Serializer<T> serializer, [MaybeNullWhen(false)] out T value)
    {
        ArgumentNullException.ThrowIfNull(serializer);
        string targetId = GetSerializerTypeId(serializer);
        foreach (var item in _details)
        {
            if (string.Equals(item.TypeId, targetId, StringComparison.Ordinal))
            {
                value = serializer.FromBytes(item.Payload, keepUnrecognizedValues: true);
                return true;
            }
        }
        value = default;
        return false;
    }

    /// <summary>
    /// Returns all attached details matching <paramref name="serializer"/>'s Skir type in order.
    /// </summary>
    public IReadOnlyList<T> GetDetails<T>(Serializer<T> serializer)
    {
        ArgumentNullException.ThrowIfNull(serializer);
        string targetId = GetSerializerTypeId(serializer);
        var result = new List<T>();
        foreach (var item in _details)
        {
            if (string.Equals(item.TypeId, targetId, StringComparison.Ordinal))
            {
                result.Add(serializer.FromBytes(item.Payload, keepUnrecognizedValues: true));
            }
        }
        return result;
    }

    /// <summary>
    /// Computes the deterministic cross-language Skir type identifier for <paramref name="serializer"/>.
    /// </summary>
    public static string GetSerializerTypeId<T>(Serializer<T> serializer)
    {
        ArgumentNullException.ThrowIfNull(serializer);
        string json = serializer.TypeDescriptor.AsJson();
        using var doc = JsonDocument.Parse(json);
        if (doc.RootElement.TryGetProperty("type", out var sig) &&
            sig.ValueKind == JsonValueKind.Object &&
            sig.TryGetProperty("kind", out var kindElem) &&
            kindElem.ValueKind == JsonValueKind.String)
        {
            string kind = kindElem.GetString()!;
            if (sig.TryGetProperty("value", out var valElem))
            {
                if (valElem.ValueKind == JsonValueKind.String)
                    return $"{kind}:{valElem.GetString()}";
                string compact = JsonNode.Parse(valElem.GetRawText())?.ToJsonString() ?? valElem.GetRawText();
                return $"{kind}:{compact}";
            }
        }
        return "unknown";
    }

    /// <summary>Packs a typed Skir value into a <see cref="PackedErrorDetail"/>.</summary>
    public static PackedErrorDetail PackErrorDetail<T>(Serializer<T> serializer, T value)
    {
        string typeId = GetSerializerTypeId(serializer);
        byte[] payload = Encoding.UTF8.GetBytes(serializer.ToJson(value, readable: false));
        return new PackedErrorDetail(typeId, payload);
    }

    /// <summary>
    /// Encodes a list of <see cref="PackedErrorDetail"/> entries into the canonical binary wire format:
    /// <c>[count: u16 BE] ( [typeIdLen: u16 BE][typeId UTF-8][payloadLen: u32 BE][payload] )*</c>.
    /// </summary>
    public static byte[] EncodeErrorDetailsWire(IReadOnlyList<PackedErrorDetail> details)
    {
        int count = Math.Min(details.Count, ushort.MaxValue);
        var encodedIds = new byte[count][];
        int totalBytes = 2;
        for (int i = 0; i < count; i++)
        {
            encodedIds[i] = Encoding.UTF8.GetBytes(details[i].TypeId);
            totalBytes += 2 + encodedIds[i].Length + 4 + details[i].Payload.Length;
        }

        byte[] output = new byte[totalBytes];
        BinaryPrimitives.WriteUInt16BigEndian(output.AsSpan(0, 2), (ushort)count);
        int offset = 2;
        for (int i = 0; i < count; i++)
        {
            byte[] idBytes = encodedIds[i];
            byte[] payload = details[i].Payload;
            BinaryPrimitives.WriteUInt16BigEndian(output.AsSpan(offset, 2), (ushort)idBytes.Length);
            offset += 2;
            Buffer.BlockCopy(idBytes, 0, output, offset, idBytes.Length);
            offset += idBytes.Length;
            BinaryPrimitives.WriteUInt32BigEndian(output.AsSpan(offset, 4), (uint)payload.Length);
            offset += 4;
            Buffer.BlockCopy(payload, 0, output, offset, payload.Length);
            offset += payload.Length;
        }
        return output;
    }

    /// <summary>Decodes a binary error-details wire buffer back into <see cref="PackedErrorDetail"/> entries.</summary>
    public static IReadOnlyList<PackedErrorDetail> DecodeErrorDetailsWire(ReadOnlySpan<byte> buffer)
    {
        if (buffer.Length < 2)
            return Array.Empty<PackedErrorDetail>();

        int count = BinaryPrimitives.ReadUInt16BigEndian(buffer[..2]);
        int offset = 2;
        var result = new List<PackedErrorDetail>(count);
        for (int i = 0; i < count; i++)
        {
            if (offset + 2 > buffer.Length)
                break;
            int idLen = BinaryPrimitives.ReadUInt16BigEndian(buffer.Slice(offset, 2));
            offset += 2;
            if (offset + idLen + 4 > buffer.Length)
                break;
            string typeId = Encoding.UTF8.GetString(buffer.Slice(offset, idLen));
            offset += idLen;
            uint payloadLenU32 = BinaryPrimitives.ReadUInt32BigEndian(buffer.Slice(offset, 4));
            offset += 4;
            if (payloadLenU32 > (uint)(buffer.Length - offset))
                break;
            int payloadLen = (int)payloadLenU32;
            byte[] payload = buffer.Slice(offset, payloadLen).ToArray();
            offset += payloadLen;
            result.Add(new PackedErrorDetail(typeId, payload));
        }
        return result;
    }

    /// <summary>Encodes error details as Base64 for <c>0x02</c> End-Of-Stream envelopes and HTTP headers.</summary>
    public static string EncodeErrorDetailsBase64(IReadOnlyList<PackedErrorDetail> details) =>
        Convert.ToBase64String(EncodeErrorDetailsWire(details));

    /// <summary>Decodes Base64-encoded error details.</summary>
    public static IReadOnlyList<PackedErrorDetail> DecodeErrorDetailsBase64(string base64)
    {
        if (string.IsNullOrWhiteSpace(base64))
            return Array.Empty<PackedErrorDetail>();
        return DecodeErrorDetailsWire(Convert.FromBase64String(base64));
    }

    /// <summary>Percent-encodes non-ASCII, control, and <c>%</c> characters for HTTP header safety (<c>skir-message</c>).</summary>
    public static string EncodeStatusMessage(string message)
    {
        if (string.IsNullOrEmpty(message))
            return string.Empty;
        var sb = new StringBuilder(message.Length);
        byte[] utf8 = Encoding.UTF8.GetBytes(message);
        foreach (byte b in utf8)
        {
            if (b >= 0x20 && b <= 0x7E && b != (byte)'%')
                sb.Append((char)b);
            else
                sb.Append('%').Append(b.ToString("X2"));
        }
        return sb.ToString();
    }

    /// <summary>Decodes a percent-encoded <c>skir-message</c> header back into UTF-8.</summary>
    public static string DecodeStatusMessage(string? encoded)
    {
        if (string.IsNullOrEmpty(encoded))
            return string.Empty;
        try
        {
            return Uri.UnescapeDataString(encoded);
        }
        catch
        {
            return encoded;
        }
    }
}
