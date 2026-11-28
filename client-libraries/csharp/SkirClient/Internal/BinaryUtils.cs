namespace SkirClient.Internal;

internal static class BinaryUtils
{
    internal static byte ReadU8(byte[] data, ref int offset)
    {
        if (offset >= data.Length)
            throw new InvalidOperationException("Unexpected end of input");
        return data[offset++];
    }

    internal static ushort ReadU16(byte[] data, ref int offset)
    {
        if (offset + 2 > data.Length)
            throw new InvalidOperationException("Unexpected end of input");
        ushort value = BitConverter.ToUInt16(data, offset);
        offset += 2;
        return value;
    }

    internal static uint ReadU32(byte[] data, ref int offset)
    {
        if (offset + 4 > data.Length)
            throw new InvalidOperationException("Unexpected end of input");
        uint value = BitConverter.ToUInt32(data, offset);
        offset += 4;
        return value;
    }

    internal static ulong ReadU64(byte[] data, ref int offset)
    {
        if (offset + 8 > data.Length)
            throw new InvalidOperationException("Unexpected end of input");
        ulong value = BitConverter.ToUInt64(data, offset);
        offset += 8;
        return value;
    }

    internal static int FloatToInt32Clamped(double d)
    {
        if (double.IsNaN(d)) return 0;
        if (d >= 2147483647.0) return int.MaxValue;
        if (d <= -2147483648.0) return int.MinValue;
        return (int)d;
    }

    internal static long FloatToInt64Clamped(double d)
    {
        if (double.IsNaN(d)) return 0L;
        if (d >= 9223372036854775807.0) return long.MaxValue;
        if (d <= -9223372036854775808.0) return long.MinValue;
        return (long)d;
    }

    internal static ulong FloatToUInt64Clamped(double d)
    {
        if (double.IsNaN(d) || d <= 0.0) return 0UL;
        if (d >= 18446744073709551615.0) return ulong.MaxValue;
        return (ulong)d;
    }

    internal static long DecodeNumberBody(byte wire, byte[] data, ref int offset)
    {
        return wire switch
        {
            <= 231 => wire,
            232 => ReadU16(data, ref offset),
            233 => ReadU32(data, ref offset),
            234 => (long)ReadU64(data, ref offset),
            235 => ReadU8(data, ref offset) - 256L,
            236 => ReadU16(data, ref offset) - 65536L,
            237 => (int)ReadU32(data, ref offset),
            238 or 239 => (long)ReadU64(data, ref offset),
            240 => FloatToInt64Clamped(BitConverter.UInt32BitsToSingle(ReadU32(data, ref offset))),
            241 => FloatToInt64Clamped(BitConverter.Int64BitsToDouble((long)ReadU64(data, ref offset))),
            _ => throw new InvalidOperationException($"Unexpected wire tag for number: {wire}"),
        };
    }

    internal static long DecodeNumber(byte[] data, ref int offset)
    {
        byte wire = ReadU8(data, ref offset);
        return DecodeNumberBody(wire, data, ref offset);
    }

    internal static int DecodeInt32(byte[] data, ref int offset)
    {
        byte wire = ReadU8(data, ref offset);
        return wire switch
        {
            240 => FloatToInt32Clamped(BitConverter.UInt32BitsToSingle(ReadU32(data, ref offset))),
            241 => FloatToInt32Clamped(BitConverter.Int64BitsToDouble((long)ReadU64(data, ref offset))),
            _ => (int)DecodeNumberBody(wire, data, ref offset),
        };
    }

    internal static ulong DecodeUInt64(byte[] data, ref int offset)
    {
        byte wire = ReadU8(data, ref offset);
        return wire switch
        {
            240 => FloatToUInt64Clamped(BitConverter.UInt32BitsToSingle(ReadU32(data, ref offset))),
            241 => FloatToUInt64Clamped(BitConverter.Int64BitsToDouble((long)ReadU64(data, ref offset))),
            _ => (ulong)DecodeNumberBody(wire, data, ref offset),
        };
    }

    // Returns bytes in little-endian order regardless of host endianness.
    internal static byte[] LE(byte[] bytes)
    {
        if (!BitConverter.IsLittleEndian) System.Array.Reverse(bytes);
        return bytes;
    }

    // Encodes a non-negative length using the skir variable-length uint32 scheme.
    //   0..=231     → single byte
    //   232..=65535 → wire 232 + u16 LE
    //   else        → wire 233 + u32 LE
    internal static void EncodeUint32(uint n, List<byte> output)
    {
        if (n <= 231) { output.Add((byte)n); }
        else if (n <= 65535) { output.Add(232); output.AddRange(LE(BitConverter.GetBytes((ushort)n))); }
        else { output.Add(233); output.AddRange(LE(BitConverter.GetBytes(n))); }
    }

    private static void Advance(byte[] data, ref int offset, int count)
    {
        if (count < 0 || offset > data.Length - count)
            throw new InvalidOperationException("Unexpected end of input");
        offset += count;
    }

    internal static void SkipValue(byte[] data, ref int offset)
    {
        byte wire = ReadU8(data, ref offset);
        if (wire <= 231)
            return;

        switch (wire)
        {
            case 232:
            case 236:
                Advance(data, ref offset, 2);
                return;
            case 233:
            case 237:
            case 240:
                Advance(data, ref offset, 4);
                return;
            case 234:
            case 238:
            case 239:
            case 241:
                Advance(data, ref offset, 8);
                return;
            case 235:
                Advance(data, ref offset, 1);
                return;
            case 242:
            case 244:
            case 246:
            case 255:
                return;
            case 243:
            case 245:
                {
                    long n = DecodeNumber(data, ref offset);
                    if (n < 0 || n > int.MaxValue)
                        throw new InvalidOperationException($"Invalid byte/string length: {n}");
                    Advance(data, ref offset, (int)n);
                    return;
                }
            case 247:
            case 251:
            case 252:
            case 253:
            case 254:
                SkipValue(data, ref offset);
                return;
            case 248:
                SkipValue(data, ref offset);
                SkipValue(data, ref offset);
                return;
            case 249:
                SkipValue(data, ref offset);
                SkipValue(data, ref offset);
                SkipValue(data, ref offset);
                return;
            case 250:
                {
                    long count = DecodeNumber(data, ref offset);
                    if (count < 0 || count > int.MaxValue)
                        throw new InvalidOperationException($"Invalid array/struct count: {count}");
                    for (long i = 0; i < count; i++)
                        SkipValue(data, ref offset);
                    return;
                }
            default:
                throw new InvalidOperationException($"Unexpected wire tag: {wire}");
        }
    }
}
