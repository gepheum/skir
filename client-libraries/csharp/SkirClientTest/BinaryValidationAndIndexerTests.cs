using System.Collections.Immutable;
using SkirClient;
using SkirClient.Internal;

namespace SkirClientTest;

public sealed class BinaryValidationAndIndexerTests
{
    private sealed class DummyStructBuilder
    {
        public int X { get; set; }
        public UnrecognizedFields<(int X, UnrecognizedFields<object>?)>? Unrecognized { get; set; }
    }

    [Fact]
    public void String_InvalidWireTag_ThrowsInvalidOperationException()
    {
        // Wire 255 (None) is invalid for non-optional string
        byte[] bad = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 255];
        Assert.Throws<InvalidOperationException>(() => Serializers.String.FromBytes(bad));

        // Wire 1 is invalid for string
        byte[] bad2 = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 1];
        Assert.Throws<InvalidOperationException>(() => Serializers.String.FromBytes(bad2));
    }

    [Fact]
    public void Bytes_InvalidWireTag_ThrowsInvalidOperationException()
    {
        // Wire 255 (None) is invalid for non-optional bytes
        byte[] bad = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 255];
        Assert.Throws<InvalidOperationException>(() => Serializers.Bytes.FromBytes(bad));

        // Wire 242 (empty string) is invalid for bytes
        byte[] bad2 = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 242];
        Assert.Throws<InvalidOperationException>(() => Serializers.Bytes.FromBytes(bad2));
    }

    [Fact]
    public void Number_InvalidWireTag_ThrowsInvalidOperationException()
    {
        // Wire 242 (empty string) is invalid for int32 / int64 / hash64 / float / bool
        byte[] bad = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 242];
        Assert.Throws<InvalidOperationException>(() => Serializers.Int32.FromBytes(bad));
        Assert.Throws<InvalidOperationException>(() => Serializers.Int64.FromBytes(bad));
        Assert.Throws<InvalidOperationException>(() => Serializers.Hash64.FromBytes(bad));
        Assert.Throws<InvalidOperationException>(() => Serializers.Float32.FromBytes(bad));
        Assert.Throws<InvalidOperationException>(() => Serializers.Float64.FromBytes(bad));
        Assert.Throws<InvalidOperationException>(() => Serializers.Bool.FromBytes(bad));
    }

    [Fact]
    public void Number_FloatWireAndJsonString_ClampAndTruncateProperly()
    {
        // Float32 NaN, +Infinity, -Infinity, 42.9f decoded as Int32, Int64, Hash64
        byte[] nanBytes = Serializers.Float32.ToBytes(float.NaN);
        byte[] posInfBytes = Serializers.Float32.ToBytes(float.PositiveInfinity);
        byte[] negInfBytes = Serializers.Float32.ToBytes(float.NegativeInfinity);
        byte[] fracBytes = Serializers.Float32.ToBytes(42.9f);
        byte[] negFracBytes = Serializers.Float32.ToBytes(-42.9f);

        Assert.Equal(0, Serializers.Int32.FromBytes(nanBytes));
        Assert.Equal(int.MaxValue, Serializers.Int32.FromBytes(posInfBytes));
        Assert.Equal(int.MinValue, Serializers.Int32.FromBytes(negInfBytes));
        Assert.Equal(42, Serializers.Int32.FromBytes(fracBytes));
        Assert.Equal(-42, Serializers.Int32.FromBytes(negFracBytes));

        Assert.Equal(0L, Serializers.Int64.FromBytes(nanBytes));
        Assert.Equal(long.MaxValue, Serializers.Int64.FromBytes(posInfBytes));
        Assert.Equal(long.MinValue, Serializers.Int64.FromBytes(negInfBytes));
        Assert.Equal(42L, Serializers.Int64.FromBytes(fracBytes));
        Assert.Equal(-42L, Serializers.Int64.FromBytes(negFracBytes));

        Assert.Equal(0UL, Serializers.Hash64.FromBytes(nanBytes));
        Assert.Equal(ulong.MaxValue, Serializers.Hash64.FromBytes(posInfBytes));
        Assert.Equal(0UL, Serializers.Hash64.FromBytes(negInfBytes));
        Assert.Equal(42UL, Serializers.Hash64.FromBytes(fracBytes));
        Assert.Equal(0UL, Serializers.Hash64.FromBytes(negFracBytes));

        // Float64 large values decoded as Int32 / Int64 / Hash64
        byte[] f64Large = Serializers.Float64.ToBytes(1e30);
        Assert.Equal(int.MaxValue, Serializers.Int32.FromBytes(f64Large));
        Assert.Equal(long.MaxValue, Serializers.Int64.FromBytes(f64Large));
        Assert.Equal(ulong.MaxValue, Serializers.Hash64.FromBytes(f64Large));

        // JSON float strings and out-of-range strings for Int32, Int64, Hash64
        Assert.Equal(123, Serializers.Int32.FromJson("\"123.9\""));
        Assert.Equal(100000, Serializers.Int32.FromJson("\"1e5\""));
        Assert.Equal(int.MaxValue, Serializers.Int32.FromJson("\"999999999999999\""));

        Assert.Equal(123L, Serializers.Int64.FromJson("\"123.9\""));
        Assert.Equal(100000L, Serializers.Int64.FromJson("\"1e5\""));
        Assert.Equal(123L, Serializers.Int64.FromJson("123.9"));

        Assert.Equal(123UL, Serializers.Hash64.FromJson("\"123.9\""));
        Assert.Equal(100000UL, Serializers.Hash64.FromJson("\"1e5\""));
        Assert.Equal(123UL, Serializers.Hash64.FromJson("123.9"));
        Assert.Equal(0UL, Serializers.Hash64.FromJson("\"-10.5\""));
    }

    [Fact]
    public void Array_InvalidWireTag_ThrowsInvalidOperationException()
    {
        var arrSer = Serializers.Array(Serializers.Int32);

        // Wire 255 (None) is invalid for non-optional array
        byte[] bad255 = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 255];
        Assert.Throws<InvalidOperationException>(() => arrSer.FromBytes(bad255));

        // Wire 242 (empty string) is invalid for array
        byte[] bad242 = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 242];
        Assert.Throws<InvalidOperationException>(() => arrSer.FromBytes(bad242));

        // Wire 250 with negative length (-1 = wire 235, 255)
        byte[] badNegLen = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 250, 235, 255];
        Assert.Throws<InvalidOperationException>(() => arrSer.FromBytes(badNegLen));
    }

    private sealed record DummyPoint(int X, UnrecognizedFields<DummyPoint>? Unrecognized = null);
    private sealed class DummyPointBuilder
    {
        public int X { get; set; }
        public UnrecognizedFields<DummyPoint>? Unrecognized { get; set; }
    }

    private static Serializer<DummyPoint> CreatePointSerializer()
    {
        var adapter = new StructAdapter<DummyPoint, DummyPointBuilder>(
            new DummyPoint(0),
            "test.skir",
            "DummyPoint",
            "",
            () => new DummyPointBuilder(),
            b => new DummyPoint(b.X, b.Unrecognized),
            x => x.Unrecognized,
            (b, u) => b.Unrecognized = u
        );
        adapter.AddField("x", 0, Serializers.Int32, p => p.X, (b, v) => b.X = v);
        adapter.Finalize_();
        return adapter.ToSerializer();
    }

    private sealed record DummyEnum(int Kind, UnrecognizedVariant<DummyEnum>? Unrecognized = null);

    private static Serializer<DummyEnum> CreateEnumSerializer()
    {
        var unknown = new DummyEnum(0);
        var a = new DummyEnum(1);
        var adapter = new EnumAdapter<DummyEnum>(
            x => x.Kind,
            u => new DummyEnum(0, u),
            x => x.Unrecognized,
            unknown,
            "test.skir",
            "DummyEnum",
            ""
        );
        adapter.AddConstantVariant("a", 1, 1, a);
        adapter.Finalize_();
        return adapter.ToSerializer();
    }

    [Fact]
    public void Struct_InvalidWireTag_ThrowsInvalidOperationException()
    {
        var pointSer = CreatePointSerializer();

        // Wire 255 (None) is invalid for non-optional struct
        byte[] bad255 = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 255];
        Assert.Throws<InvalidOperationException>(() => pointSer.FromBytes(bad255));

        // Wire 242 (empty string) is invalid for struct
        byte[] bad242 = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 242];
        Assert.Throws<InvalidOperationException>(() => pointSer.FromBytes(bad242));

        // Truncated input after "skir" prefix
        byte[] emptyBody = [(byte)'s', (byte)'k', (byte)'i', (byte)'r'];
        Assert.Throws<InvalidOperationException>(() => pointSer.FromBytes(emptyBody));
    }

    [Fact]
    public void Struct_SkipUnrecognizedTruncatedField_ThrowsInvalidOperationException()
    {
        var pointSer = CreatePointSerializer();

        // 2 slots: slot 0 = 1, slot 1 (unrecognized) = wire 233 (u32) with only 1 byte instead of 4
        byte[] truncatedSkip = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 248, 1, 233, 0];
        Assert.Throws<InvalidOperationException>(() => pointSer.FromBytes(truncatedSkip));
    }

    [Fact]
    public void Enum_InvalidWireTag_ThrowsInvalidOperationException()
    {
        var enumSer = CreateEnumSerializer();

        // Wire 242 (empty string), 246 (empty array), 255 (None) are invalid for enum
        byte[] bad242 = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 242];
        Assert.Throws<InvalidOperationException>(() => enumSer.FromBytes(bad242));

        byte[] bad246 = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 246];
        Assert.Throws<InvalidOperationException>(() => enumSer.FromBytes(bad246));

        byte[] bad255 = [(byte)'s', (byte)'k', (byte)'i', (byte)'r', 255];
        Assert.Throws<InvalidOperationException>(() => enumSer.FromBytes(bad255));
    }

    [Fact]
    public void Indexer_CachesSameArrayAndCollectsDroppedArrays()
    {
        int selectorCalls = 0;
        var indexer = new Indexer<DummyPoint, int>(p =>
        {
            selectorCalls++;
            return p.X;
        });

        var arr = ImmutableArray.Create(new DummyPoint(10), new DummyPoint(20));
        var idx1 = indexer.Index(arr);
        var idx2 = indexer.Index(arr);

        Assert.Same(idx1, idx2);
        Assert.Equal(2, selectorCalls);
        Assert.Equal(0, idx1[10]);
        Assert.Equal(1, idx1[20]);

        // Empty/default arrays return empty dictionary without invoking selector
        Assert.Empty(indexer.Index(ImmutableArray<DummyPoint>.Empty));
        Assert.Empty(indexer.Index(default));
        Assert.Equal(2, selectorCalls);

        // Allocate an array in a non-inlined method, index it, and verify GC can collect it
        WeakReference WeakIndexTransientArray()
        {
            var transient = ImmutableArray.Create(new DummyPoint(99));
            var dict = indexer.Index(transient);
            Assert.Equal(0, dict[99]);
            object backing = System.Runtime.InteropServices.ImmutableCollectionsMarshal.AsArray(transient)!;
            return new WeakReference(backing);
        }

        var weakRef = WeakIndexTransientArray();
        for (int i = 0; i < 5 && weakRef.IsAlive; i++)
        {
            GC.Collect();
            GC.WaitForPendingFinalizers();
        }
        Assert.False(weakRef.IsAlive);
    }

    [Fact]
    public void OptionalSerializers_PreservesPresentDefaultValues()
    {
        // 1. OptionalValueAdapter_ (value types: bool?, int?)
        var optBoolSer = Serializers.OptionalValue(Serializers.Bool);
        Assert.Null(optBoolSer.FromJson(optBoolSer.ToJson(null)));
        Assert.Null(optBoolSer.FromBytes(optBoolSer.ToBytes(null)));
        Assert.Equal((bool?)false, optBoolSer.FromJson(optBoolSer.ToJson(false)));
        Assert.Equal((bool?)false, optBoolSer.FromBytes(optBoolSer.ToBytes(false)));
        Assert.Equal((bool?)true, optBoolSer.FromJson(optBoolSer.ToJson(true)));
        Assert.Equal((bool?)true, optBoolSer.FromBytes(optBoolSer.ToBytes(true)));

        var optIntSer = Serializers.OptionalValue(Serializers.Int32);
        Assert.Null(optIntSer.FromJson(optIntSer.ToJson(null)));
        Assert.Null(optIntSer.FromBytes(optIntSer.ToBytes(null)));
        Assert.Equal((int?)0, optIntSer.FromJson(optIntSer.ToJson(0)));
        Assert.Equal((int?)0, optIntSer.FromBytes(optIntSer.ToBytes(0)));

        var optArraySer = Serializers.OptionalValue(Serializers.Array(Serializers.Int32));
        Assert.Null(optArraySer.FromJson(optArraySer.ToJson(null)));
        Assert.Null(optArraySer.FromBytes(optArraySer.ToBytes(null)));
        Assert.Equal(ImmutableArray<int>.Empty, optArraySer.FromJson(optArraySer.ToJson(ImmutableArray<int>.Empty)));
        Assert.Equal(ImmutableArray<int>.Empty, optArraySer.FromBytes(optArraySer.ToBytes(ImmutableArray<int>.Empty)));

        // 2. OptionalRefAdapter_ (reference types: string?, DummyPoint?)
        var optPointSer = Serializers.Optional(CreatePointSerializer());
        var defaultPt = new DummyPoint(0);
        Assert.Null(optPointSer.FromJson(optPointSer.ToJson(null)));
        Assert.Null(optPointSer.FromBytes(optPointSer.ToBytes(null)));
        Assert.Equal(defaultPt, optPointSer.FromJson(optPointSer.ToJson(defaultPt)));
        Assert.Equal(defaultPt, optPointSer.FromBytes(optPointSer.ToBytes(defaultPt)));

        var optStringSer = Serializers.Optional(Serializers.String);
        Assert.Null(optStringSer.FromJson(optStringSer.ToJson(null)));
        Assert.Null(optStringSer.FromBytes(optStringSer.ToBytes(null)));
        Assert.Equal("", optStringSer.FromJson(optStringSer.ToJson("")));
        Assert.Equal("", optStringSer.FromBytes(optStringSer.ToBytes("")));

        // 3. OptionalCustomAdapter_ (custom option wrappers like F# option)
        var optCustomSer = Serializers.OptionalCustom<string, (bool HasValue, string Value)>(
            Serializers.String,
            noneValue: (false, ""),
            wrapSome: v => (true, v),
            isNone: opt => !opt.HasValue,
            unwrapSome: opt => opt.Value);
        Assert.Equal((false, ""), optCustomSer.FromJson(optCustomSer.ToJson((false, ""))));
        Assert.Equal((false, ""), optCustomSer.FromBytes(optCustomSer.ToBytes((false, ""))));
        Assert.Equal((true, ""), optCustomSer.FromJson(optCustomSer.ToJson((true, ""))));
        Assert.Equal((true, ""), optCustomSer.FromBytes(optCustomSer.ToBytes((true, ""))));
    }

    private sealed record DummyWrapperEnum(int Kind, int Payload = 0, UnrecognizedVariant<DummyWrapperEnum>? Unrecognized = null);

    [Fact]
    public void Enum_WrapperVariantInConstantJsonContext_WrapsDefaultPayload()
    {
        var unknown = new DummyWrapperEnum(0);
        var adapter = new EnumAdapter<DummyWrapperEnum>(
            x => x.Kind,
            u => new DummyWrapperEnum(0, 0, u),
            x => x.Unrecognized,
            unknown,
            "test.skir",
            "DummyWrapperEnum",
            ""
        );
        adapter.AddWrapperVariant("paid", 2, 1, Serializers.Int32, v => new DummyWrapperEnum(1, v), x => x.Payload);
        adapter.Finalize_();
        var ser = adapter.ToSerializer();

        Assert.Equal(new DummyWrapperEnum(1, 0), ser.FromJson("2"));
        Assert.Equal(new DummyWrapperEnum(1, 0), ser.FromJson("\"paid\""));
        Assert.Equal(new DummyWrapperEnum(1, 0), ser.FromJson("\"PAID\""));
        Assert.Equal(new DummyWrapperEnum(1, 0), ser.FromJson("{\"kind\":\"paid\"}"));
    }

    [Fact]
    public async Task Service_HandleJsonRequest_AcceptsNullRequest()
    {
        var method = new Method<int?, string>(
            "EchoNullable",
            100,
            "",
            Serializers.OptionalValue(Serializers.Int32),
            Serializers.String);
        var service = Service<string>.Builder()
            .AddMethod(method, (req, _) => Task.FromResult(req.HasValue ? req.Value.ToString() : "was_null"))
            .Build();

        var resp = await service.HandleRequest("{\"method\":\"EchoNullable\",\"request\":null}", "meta");
        Assert.Equal(200, resp.StatusCode);
        Assert.Equal("\"was_null\"", resp.Data);
    }
}
