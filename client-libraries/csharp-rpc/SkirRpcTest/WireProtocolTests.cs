using System.Collections.Immutable;
using System.Text;
using SkirClient;
using SkirRpc;

namespace SkirRpcTest;

public class WireProtocolTests
{
    [Fact]
    public void FramingRoundTripAcrossArbitraryChunkSplits()
    {
        byte[] msg1 = Encoding.UTF8.GetBytes("\"hello\"");
        byte[] msg2 = Encoding.UTF8.GetBytes(new string('A', 600));
        var eos = new EndStreamEnvelope(
            Code: RpcErrorCode.InvalidArgument,
            Message: "bad input: 100%",
            Detail: "{\"field\":\"req\",\"reason\":\"bad 🚀\"}",
            Trailers: Headers.Of(("x-trailer", "t1"), ("x-trailer", "t2")));

        byte[] f1 = WireProtocol.EncodeEnvelopeFrame(msg1, CompressionCodecs.Gzip, minCompressionBytes: 256);
        byte[] f2 = WireProtocol.EncodeEnvelopeFrame(msg2, CompressionCodecs.Gzip, minCompressionBytes: 256);
        byte[] f3 = WireProtocol.EncodeEndStreamFrame(eos, CompressionCodecs.Gzip, minCompressionBytes: 256);

        // f1 < 256 bytes -> uncompressed; f2 >= 256 bytes -> compressed
        Assert.Equal(0x00, f1[0]);
        Assert.Equal(WireProtocol.FrameFlagCompressed, f2[0]);

        byte[] combined = [.. f1, .. f2, .. f3];
        var decoder = new FrameDecoder(codec: CompressionCodecs.Gzip);
        var decoded = new List<DecodedFrame>();

        // Feed 1 byte at a time to stress chunk splitting
        for (int i = 0; i < combined.Length; i++)
        {
            decoded.AddRange(decoder.Push(combined.AsSpan(i, 1)));
        }
        decoder.Finish();

        Assert.Equal(3, decoded.Count);
        Assert.Equal(msg1, decoded[0].MessagePayload);
        Assert.Equal(msg2, decoded[1].MessagePayload);
        Assert.True(decoded[2].IsEndStream);
        Assert.False(decoded[2].EndStream!.IsOk);
        Assert.Equal(RpcErrorCode.InvalidArgument, decoded[2].EndStream!.Code);
        Assert.Equal("bad input: 100%", decoded[2].EndStream!.Message);
        Assert.Equal("{\"field\":\"req\",\"reason\":\"bad 🚀\"}", decoded[2].EndStream!.Detail);
        Assert.Equal(["t1", "t2"], decoded[2].EndStream!.Trailers.GetAll("x-trailer"));
    }

    [Theory]
    [InlineData("gzip")]
    [InlineData("deflate")]
    [InlineData("br")]
    public void BuiltInCodecsCompressDecompressAndStopZipBombs(string codecName)
    {
        var registry = new CompressionRegistry();
        ICompressionCodec codec = registry.Get(codecName)!;
        Assert.NotNull(codec);

        byte[] big = Encoding.UTF8.GetBytes(new string('Z', 100_000));
        byte[] compressed = codec.Compress(big);
        Assert.True(compressed.Length < big.Length / 10);

        byte[] roundTripped = codec.Decompress(compressed, maxOutputBytes: 200_000);
        Assert.Equal(big, roundTripped);

        // Zip bomb: compressed size is tiny, but uncompressed > maxOutputBytes
        var ex = Assert.Throws<RpcException>(() => codec.Decompress(compressed, maxOutputBytes: 1024));
        Assert.Equal(RpcErrorCode.ResourceExhausted, ex.Code);
    }

    [Fact]
    public void FrameDecoderDetectsTruncatedFramesAndInvalidFlags()
    {
        var decoder = new FrameDecoder();
        decoder.Push(new byte[] { 0x00, 0x00, 0x00 });
        var ex = Assert.Throws<RpcException>(() => decoder.Finish());
        Assert.Equal(RpcErrorCode.DataLoss, ex.Code);

        var badFlags = new FrameDecoder();
        var flagEx = Assert.Throws<RpcException>(() => badFlags.Push(new byte[] { 0x04, 0x00, 0x00, 0x00, 0x00 }));
        Assert.Equal(RpcErrorCode.Internal, flagEx.Code);
    }

    [Fact]
    public void TimeoutHeaderFormatAndParse()
    {
        Assert.Equal("500m", WireProtocol.FormatTimeoutHeader(500));
        Assert.Equal(TimeSpan.FromMilliseconds(500), WireProtocol.ParseTimeoutHeader("500m"));
        Assert.Equal(TimeSpan.FromSeconds(12), WireProtocol.ParseTimeoutHeader("12S"));
        Assert.Equal(TimeSpan.FromMinutes(3), WireProtocol.ParseTimeoutHeader("3M"));
        Assert.Equal(TimeSpan.FromHours(2), WireProtocol.ParseTimeoutHeader("2H"));
        Assert.Equal(TimeSpan.FromMilliseconds(1), WireProtocol.ParseTimeoutHeader("500u"));
        Assert.Null(WireProtocol.ParseTimeoutHeader("invalid"));
    }

    [Fact]
    public void SerializeMessageUsesSkirBinaryAndDeserializesBothWithDepthLimit()
    {
        var ser = Serializers.Array(Serializers.Array(Serializers.Int32));
        var value = ImmutableArray.Create(ImmutableArray.Create(1, 2), ImmutableArray.Create(3));
        byte[] encoded = WireProtocol.SerializeMessage(ser, value);
        Assert.Equal("skir", Encoding.ASCII.GetString(encoded, 0, 4));
        Assert.Equal(2, WireProtocol.DeserializeMessage(ser, encoded, keepUnrecognizedValues: false).Length);

        byte[] jsonBytes = Encoding.UTF8.GetBytes("[[1,2],[3]]");
        Assert.Equal(2, WireProtocol.DeserializeMessage(ser, jsonBytes, keepUnrecognizedValues: false).Length);

        // Depth limit enforced on both binary and JSON
        Assert.Equal(2, WireProtocol.DeserializeMessage(ser, encoded, keepUnrecognizedValues: false, maxNestingDepth: 2).Length);
        var binEx = Assert.Throws<RpcException>(() =>
            WireProtocol.DeserializeMessage(ser, encoded, keepUnrecognizedValues: false, maxNestingDepth: 1));
        Assert.Equal(RpcErrorCode.InvalidArgument, binEx.Code);

        var jsonEx = Assert.Throws<RpcException>(() =>
            WireProtocol.DeserializeMessage(ser, jsonBytes, keepUnrecognizedValues: false, maxNestingDepth: 1));
        Assert.Equal(RpcErrorCode.InvalidArgument, jsonEx.Code);
    }
}
