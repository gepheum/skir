using System.Collections.Immutable;
using System.Text;
using SkirClient;
using SkirClient.Internal;

namespace SkirClientTest;

public sealed class DepthUtilsTests
{
    [Fact]
    public void JsonDepth_CountsContainersRatherThanScalars()
    {
        foreach (string json in new[] { "0", "true", "null", "\"text\"" })
        {
            DepthUtils.ExpectDepthWithinLimit(json, 0);
        }

        foreach (string json in new[] { "[]", "{}", "[0]", "{\"key\":0}", "[0,1,2]" })
        {
            DepthUtils.ExpectDepthWithinLimit(json, 1);
            Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit(json, 0));
        }

        foreach (string json in new[] { "[[0]]", "{\"key\":[]}", "[{},[]]" })
        {
            DepthUtils.ExpectDepthWithinLimit(json, 2);
            Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit(json, 1));
        }
    }

    [Fact]
    public void JsonStrings_IgnoreDelimitersAndHandleEscapes()
    {
        string value = "[{]}\"\\\"\\\\";
        DepthUtils.ExpectDepthWithinLimit(Serializers.String.ToJson(value), 0);
        DepthUtils.ExpectDepthWithinLimit(
            Serializers.Array(Serializers.String).ToJson(ImmutableArray.Create(value)), 1);
        DepthUtils.ExpectDepthWithinLimit("{\"[\\\"{\":0}", 1);
        Assert.Throws<ArgumentException>(() =>
            DepthUtils.ExpectDepthWithinLimit($"[{Serializers.String.ToJson(value)},[]]", 1));
    }

    [Fact]
    public void Json_RejectsUnmatchedAndUnterminated()
    {
        foreach (string bad in new[] { "]", "}", "[", "\"" })
        {
            Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit(bad, 1));
        }
    }

    [Fact]
    public void BinaryBuffer_StartsAtValueAndRemainsUnchanged()
    {
        byte[] buffer = [247, 0];
        byte[] original = (byte[])buffer.Clone();
        DepthUtils.ExpectDepthWithinLimit(buffer, 0, 1);
        Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit(buffer, 0, 0));
        Assert.Equal(original, buffer);
    }

    [Fact]
    public void BinaryDepth_CountsArraysIncludingEmpty()
    {
        byte[] scalar = Serializers.Int32.ToBytes(42);
        DepthUtils.ExpectDepthWithinLimit(scalar, 4, 0);

        var listInt32 = Serializers.Array(Serializers.Int32);
        ImmutableArray<int>[] cases =
        [
            ImmutableArray<int>.Empty,
            ImmutableArray.Create(0),
            ImmutableArray.Create(0, 1),
            ImmutableArray.Create(0, 1, 2),
            ImmutableArray.Create(0, 1, 2, 3),
        ];
        foreach (var values in cases)
        {
            byte[] buffer = listInt32.ToBytes(values);
            byte[] original = (byte[])buffer.Clone();
            DepthUtils.ExpectDepthWithinLimit(buffer, 4, 1);
            Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit(buffer, 4, 0));
            Assert.Equal(original, buffer);
        }

        var nested = Serializers.Array(listInt32);
        ImmutableArray<ImmutableArray<int>>[] nestedCases =
        [
            ImmutableArray.Create(ImmutableArray<int>.Empty),
            ImmutableArray.Create(ImmutableArray.Create(0)),
        ];
        foreach (var values in nestedCases)
        {
            byte[] buffer = nested.ToBytes(values);
            DepthUtils.ExpectDepthWithinLimit(buffer, 4, 2);
            Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit(buffer, 4, 1));
        }
    }

    [Fact]
    public void Binary_SkipsScalarPayloads()
    {
        byte[][] payloads =
        [
            Serializers.Int32.ToBytes(-1),
            Serializers.Int32.ToBytes(-1000),
            Serializers.Int32.ToBytes(int.MinValue),
            Serializers.Int32.ToBytes(1000),
            Serializers.Int32.ToBytes(int.MaxValue),
            Serializers.Int64.ToBytes(long.MinValue),
            Serializers.Hash64.ToBytes(ulong.MaxValue),
            Serializers.Float32.ToBytes(1.5f),
            Serializers.Float64.ToBytes(1.5),
            Serializers.String.ToBytes("[[[{"),
            Serializers.Bytes.ToBytes(ImmutableBytes.CopyFrom([247, 250])),
        ];
        foreach (byte[] payload in payloads)
        {
            DepthUtils.ExpectDepthWithinLimit(payload, 4, 0);
        }
    }

    [Fact]
    public void BinaryEnumWrappers_AddNestingLevels()
    {
        for (byte wire = 251; wire <= 254; wire++)
        {
            byte[] buffer = [wire, 247, 0];
            DepthUtils.ExpectDepthWithinLimit(buffer, 0, 2);
            Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit(buffer, 0, 1));
        }
    }

    [Fact]
    public void DepthChecks_AreIterativeForDeeplyNestedInputs()
    {
        const int depth = 10000;
        string json = new string('[', depth) + "0" + new string(']', depth);
        DepthUtils.ExpectDepthWithinLimit(json, depth);
        Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit(json, depth - 1));

        byte[] binary = new byte[depth + 1];
        Array.Fill(binary, (byte)247, 0, depth);
        binary[depth] = 0;
        DepthUtils.ExpectDepthWithinLimit(binary, 0, depth);
        Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit(binary, 0, depth - 1));
    }

    [Fact]
    public void NegativeDepthLimits_AreRejected()
    {
        Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit("0", -1));
        Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit([0], 0, -1));
    }

    [Fact]
    public void TrailingBinaryBytes_AreRejected()
    {
        Assert.Throws<ArgumentException>(() => DepthUtils.ExpectDepthWithinLimit([0, 0], 0, 0));
    }

    [Fact]
    public void Serializer_EnforcesDepthLimitsInJsonAndBinary()
    {
        var serializer = Serializers.Array(Serializers.Array(Serializers.Int32));
        var value = ImmutableArray.Create(ImmutableArray.Create(42));
        string json = serializer.ToJson(value);
        byte[] binary = serializer.ToBytes(value);
        byte[] jsonBytes = Encoding.UTF8.GetBytes(json);

        foreach (bool keep in new[] { false, true })
        {
            var fromJson = serializer.FromJson(json, keepUnrecognizedValues: keep, maxNestingDepth: 2);
            Assert.Single(fromJson);
            Assert.Equal<int>([42], fromJson[0]);
            Assert.Throws<ArgumentException>(() =>
                serializer.FromJson(json, keepUnrecognizedValues: keep, maxNestingDepth: 1));

            foreach (byte[] bytes in new[] { binary, jsonBytes })
            {
                var fromBytes = serializer.FromBytes(bytes, keepUnrecognizedValues: keep, maxNestingDepth: 2);
                Assert.Single(fromBytes);
                Assert.Equal<int>([42], fromBytes[0]);
                Assert.Throws<ArgumentException>(() =>
                    serializer.FromBytes(bytes, keepUnrecognizedValues: keep, maxNestingDepth: 1));
            }
        }
    }

    [Fact]
    public void Serializer_NegativeDepthLimitsDisableChecks()
    {
        var serializer = Serializers.Array(Serializers.Int32);
        var value = ImmutableArray.Create(42);
        string json = serializer.ToJson(value);
        byte[] binary = serializer.ToBytes(value);
        byte[] jsonBytes = Encoding.UTF8.GetBytes(json);

        foreach (int limit in new[] { -1, -2 })
        {
            Assert.Equal<int>([42], serializer.FromJson(json, maxNestingDepth: limit));
            foreach (byte[] bytes in new[] { binary, jsonBytes })
            {
                Assert.Equal<int>([42], serializer.FromBytes(bytes, maxNestingDepth: limit));
            }
        }
    }

    [Fact]
    public void Serializer_ZeroDepthAllowsScalarsAndRejectsContainers()
    {
        Assert.Equal(42, Serializers.Int32.FromJson("42", maxNestingDepth: 0));
        foreach (byte[] bytes in new[] { Serializers.Int32.ToBytes(42), Encoding.UTF8.GetBytes("42") })
        {
            Assert.Equal(42, Serializers.Int32.FromBytes(bytes, maxNestingDepth: 0));
        }

        var listInt32 = Serializers.Array(Serializers.Int32);
        Assert.Throws<ArgumentException>(() => listInt32.FromJson("[]", maxNestingDepth: 0));
        foreach (byte[] bytes in new[] { listInt32.ToBytes(ImmutableArray<int>.Empty), Encoding.UTF8.GetBytes("[]") })
        {
            Assert.Throws<ArgumentException>(() => listInt32.FromBytes(bytes, maxNestingDepth: 0));
        }
    }
}
