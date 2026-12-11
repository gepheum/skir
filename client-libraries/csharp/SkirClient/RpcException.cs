using System.Text;

namespace SkirClient;

/// <summary>
/// Canonical exception thrown by SkirRPC handlers, interceptors, and clients
/// (<see cref="SimpleRpcClient"/> and <c>StreamingRpcClient</c> in <c>SkirRpc</c>).
/// <para>
/// Carries one of the 16 canonical <see cref="RpcErrorCode"/> values, optional trailing
/// <see cref="Headers"/>, and an optional UTF-8 <see cref="Detail"/> string.
/// </para>
/// </summary>
public sealed class RpcException : Exception
{
    /// <summary>The canonical SkirRPC error code.</summary>
    public RpcErrorCode Code { get; }

    /// <summary>Optional response/trailing headers associated with this error (never null).</summary>
    public Headers Headers { get; }

    /// <summary>Optional UTF-8 error detail string (defaults to <c>""</c>, never null).</summary>
    public string Detail { get; }

    /// <summary>Creates a new <see cref="RpcException"/>.</summary>
    public RpcException(
        RpcErrorCode code,
        string message,
        Headers? headers = null,
        string detail = "",
        Exception? innerException = null)
        : base(message, innerException)
    {
        Code = code;
        Headers = headers ?? Headers.Empty;
        Detail = detail ?? string.Empty;
    }

    /// <summary>
    /// Returns a copy of this <see cref="RpcException"/> with <see cref="Detail"/> replaced.
    /// </summary>
    public RpcException WithDetail(string detail)
    {
        return new RpcException(Code, Message, Headers, detail, InnerException);
    }

    /// <summary>Percent-encodes non-ASCII, control, and <c>%</c> characters for HTTP header safety (<c>skir-message</c> and <c>skir-detail</c>).</summary>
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

    /// <summary>Decodes a percent-encoded <c>skir-message</c> or <c>skir-detail</c> header back into UTF-8.</summary>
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
