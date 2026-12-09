using System.IO.Compression;
using SkirClient;

namespace SkirRpc;

/// <summary>
/// Pluggable message compression codec for SkirRPC framed streams.
/// Built-in codecs are <c>identity</c>, <c>gzip</c>, <c>deflate</c> (RFC 1950 zlib), and <c>br</c> (Brotli).
/// </summary>
public interface ICompressionCodec
{
    /// <summary>Wire encoding name advertised in <c>skir-encoding</c> and <c>skir-accept-encoding</c>.</summary>
    string Name { get; }

    /// <summary>Compresses an uncompressed message payload.</summary>
    byte[] Compress(ReadOnlySpan<byte> data);

    /// <summary>
    /// Decompresses a wire payload, aborting immediately with
    /// <see cref="RpcErrorCode.ResourceExhausted"/> if the uncompressed output exceeds
    /// <paramref name="maxOutputBytes"/> (zip-bomb protection).
    /// </summary>
    byte[] Decompress(ReadOnlySpan<byte> data, int maxOutputBytes);
}

/// <summary>Built-in compression codecs and registry for SkirRPC.</summary>
public static class CompressionCodecs
{
    /// <summary>No-op <c>"identity"</c> codec.</summary>
    public static ICompressionCodec Identity { get; } = new IdentityCodec();

    /// <summary>Built-in <c>"gzip"</c> codec.</summary>
    public static ICompressionCodec Gzip { get; } = new StreamCodec(
        "gzip",
        s => new GZipStream(s, CompressionLevel.Fastest, leaveOpen: true),
        s => new GZipStream(s, CompressionMode.Decompress, leaveOpen: true));

    /// <summary>Built-in <c>"deflate"</c> codec (RFC 1950 zlib format, matching Node.js zlib and Web CompressionStream).</summary>
    public static ICompressionCodec Deflate { get; } = new StreamCodec(
        "deflate",
        s => new ZLibStream(s, CompressionLevel.Fastest, leaveOpen: true),
        s => new ZLibStream(s, CompressionMode.Decompress, leaveOpen: true));

    /// <summary>Built-in <c>"br"</c> (Brotli) codec.</summary>
    public static ICompressionCodec Brotli { get; } = new StreamCodec(
        "br",
        s => new BrotliStream(s, CompressionLevel.Fastest, leaveOpen: true),
        s => new BrotliStream(s, CompressionMode.Decompress, leaveOpen: true));

    private sealed class IdentityCodec : ICompressionCodec
    {
        public string Name => "identity";
        public byte[] Compress(ReadOnlySpan<byte> data) => data.ToArray();

        public byte[] Decompress(ReadOnlySpan<byte> data, int maxOutputBytes)
        {
            if (data.Length > maxOutputBytes)
            {
                throw new RpcException(
                    RpcErrorCode.ResourceExhausted,
                    $"Message size ({data.Length} bytes) exceeds maximum ({maxOutputBytes} bytes)");
            }
            return data.ToArray();
        }
    }

    private sealed class StreamCodec(
        string name,
        Func<Stream, Stream> createCompressor,
        Func<Stream, Stream> createDecompressor) : ICompressionCodec
    {
        public string Name => name;

        public byte[] Compress(ReadOnlySpan<byte> data)
        {
            using var ms = new MemoryStream();
            using (var comp = createCompressor(ms))
            {
                comp.Write(data);
            }
            return ms.ToArray();
        }

        public byte[] Decompress(ReadOnlySpan<byte> data, int maxOutputBytes)
        {
            try
            {
                using var input = new MemoryStream(data.ToArray(), writable: false);
                using var decomp = createDecompressor(input);
                using var output = new MemoryStream();
                byte[] buffer = new byte[Math.Min(16384, Math.Max(1024, maxOutputBytes))];
                long total = 0;
                while (true)
                {
                    int read = decomp.Read(buffer, 0, buffer.Length);
                    if (read == 0)
                        break;
                    total += read;
                    if (total > maxOutputBytes)
                    {
                        throw new RpcException(
                            RpcErrorCode.ResourceExhausted,
                            $"Decompressed '{name}' message exceeds maximum size ({maxOutputBytes} bytes)");
                    }
                    output.Write(buffer, 0, read);
                }
                return output.ToArray();
            }
            catch (RpcException)
            {
                throw;
            }
            catch (Exception ex)
            {
                throw new RpcException(
                    RpcErrorCode.Internal,
                    $"Failed to decompress '{name}' message: {ex.Message}",
                    innerException: ex);
            }
        }
    }
}

/// <summary>
/// Registry of named <see cref="ICompressionCodec"/> instances used by <see cref="RpcServer{TAuthMeta}"/>
/// and <see cref="StreamingRpcClient"/>.
/// </summary>
public sealed class CompressionRegistry
{
    private readonly Dictionary<string, ICompressionCodec> _codecs = new(StringComparer.OrdinalIgnoreCase);

    /// <summary>Creates a registry pre-populated with <c>identity</c>, <c>gzip</c>, <c>deflate</c>, and <c>br</c>.</summary>
    public CompressionRegistry(IEnumerable<ICompressionCodec>? customCodecs = null)
    {
        Register(CompressionCodecs.Identity);
        Register(CompressionCodecs.Gzip);
        Register(CompressionCodecs.Deflate);
        Register(CompressionCodecs.Brotli);
        if (customCodecs is not null)
        {
            foreach (var codec in customCodecs)
                Register(codec);
        }
    }

    /// <summary>Registers (or replaces) a codec by its lowercase <see cref="ICompressionCodec.Name"/>.</summary>
    public void Register(ICompressionCodec codec)
    {
        ArgumentNullException.ThrowIfNull(codec);
        string name = codec.Name.Trim().ToLowerInvariant();
        if (string.IsNullOrEmpty(name))
            throw new ArgumentException("Compression codec name must not be empty.", nameof(codec));
        _codecs[name] = codec;
    }

    /// <summary>Returns the codec registered for <paramref name="name"/>, or <see langword="null"/> if unknown.</summary>
    public ICompressionCodec? Get(string? name)
    {
        if (string.IsNullOrWhiteSpace(name))
            return CompressionCodecs.Identity;
        return _codecs.TryGetValue(name.Trim().ToLowerInvariant(), out var codec) ? codec : null;
    }

    /// <summary>Returns the comma-separated <c>skir-accept-encoding</c> header value.</summary>
    public string AcceptEncodingHeader =>
        string.Join(", ", _codecs.Keys.Where(k => k != "identity"));

    /// <summary>Negotiates a response codec given a preferred encoding and the peer's <c>skir-accept-encoding</c>.</summary>
    public ICompressionCodec Negotiate(string? preferred, string? acceptEncoding)
    {
        if (string.IsNullOrWhiteSpace(preferred) ||
            string.Equals(preferred.Trim(), "identity", StringComparison.OrdinalIgnoreCase))
        {
            return CompressionCodecs.Identity;
        }

        string norm = preferred.Trim().ToLowerInvariant();
        if (!_codecs.TryGetValue(norm, out var codec))
            return CompressionCodecs.Identity;

        if (string.IsNullOrWhiteSpace(acceptEncoding))
            return CompressionCodecs.Identity;

        foreach (string token in acceptEncoding.Split(',', StringSplitOptions.RemoveEmptyEntries))
        {
            if (string.Equals(token.Trim(), norm, StringComparison.OrdinalIgnoreCase))
                return codec;
        }
        return CompressionCodecs.Identity;
    }
}
