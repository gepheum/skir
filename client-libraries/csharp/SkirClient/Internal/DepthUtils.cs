namespace SkirClient.Internal;

internal static class DepthUtils
{
    /// <summary>
    /// Rejects JSON whose container nesting exceeds <paramref name="maxNestingDepth"/>,
    /// without recursive parsing. Scalars have depth 0; arrays and objects add one level,
    /// even when empty. This is a depth check, not a full JSON validator.
    /// </summary>
    internal static void ExpectDepthWithinLimit(string jsonCode, int maxNestingDepth)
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

    private static void Skip(byte[] data, ref int offset, long count)
    {
        if (count < 0 || count > data.Length - offset)
            throw new InvalidOperationException("Unexpected end of input");
        offset += (int)count;
    }

    /// <summary>
    /// Checks Skir binary data starting at <paramref name="offset"/> (positioned right
    /// after the "skir" prefix when called from <c>FromBytes</c>). Leaves the caller's
    /// buffer unchanged. Binary arrays and value-bearing enum wrappers add one nesting
    /// level; scalar values have depth 0.
    /// </summary>
    internal static void ExpectDepthWithinLimit(byte[] data, int offset, int maxNestingDepth)
    {
        if (maxNestingDepth < 0)
            throw new ArgumentException("maxNestingDepth must be non-negative", nameof(maxNestingDepth));

        int pos = offset;
        var remaining = new List<long> { 1L };
        while (remaining.Count > 0)
        {
            int lastIdx = remaining.Count - 1;
            if (remaining[lastIdx] == 0L)
            {
                remaining.RemoveAt(lastIdx);
                continue;
            }

            remaining[lastIdx] -= 1L;
            byte wire = BinaryUtils.ReadU8(data, ref pos);
            long children;
            switch (wire)
            {
                case 232:
                case 236:
                    Skip(data, ref pos, 2);
                    children = 0L;
                    break;
                case 233:
                case 237:
                case 240:
                    Skip(data, ref pos, 4);
                    children = 0L;
                    break;
                case 234:
                case 238:
                case 239:
                case 241:
                    Skip(data, ref pos, 8);
                    children = 0L;
                    break;
                case 235:
                    Skip(data, ref pos, 1);
                    children = 0L;
                    break;
                case 243:
                case 245:
                    {
                        long length = BinaryUtils.DecodeNumber(data, ref pos);
                        if (length < 0)
                            throw new ArgumentException("Negative binary byte length");
                        Skip(data, ref pos, length);
                        children = 0L;
                        break;
                    }
                case 247:
                case 251:
                case 252:
                case 253:
                case 254:
                    children = 1L;
                    break;
                case 248:
                    children = 2L;
                    break;
                case 249:
                    children = 3L;
                    break;
                case 250:
                    {
                        long count = BinaryUtils.DecodeNumber(data, ref pos);
                        if (count < 0)
                            throw new ArgumentException("Negative binary element count");
                        children = count;
                        break;
                    }
                default:
                    children = 0L;
                    break;
            }

            if (wire is >= 246 and <= 254)
            {
                if (remaining.Count > maxNestingDepth)
                    throw new ArgumentException($"Maximum binary nesting depth {maxNestingDepth} exceeded");
            }

            if (children > 0)
                remaining.Add(children);
        }

        if (pos != data.Length)
            throw new ArgumentException("Extra bytes after binary value");
    }
}
