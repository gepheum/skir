package skir_client

import "fmt"

// expectJsonDepthWithinLimit rejects JSON whose container nesting exceeds
// maxNestingDepth, without recursive parsing.
// Scalars have depth 0; arrays and objects add one level, even when empty.
// This is a depth check, not a full JSON validator.
func expectJsonDepthWithinLimit(jsonCode string, maxNestingDepth int) error {
	if maxNestingDepth < 0 {
		return fmt.Errorf("skir: maxNestingDepth must be non-negative")
	}
	depth := 0
	inString := false
	escaped := false
	for i := 0; i < len(jsonCode); i++ {
		ch := jsonCode[i]
		if inString {
			if escaped {
				escaped = false
			} else if ch == '\\' {
				escaped = true
			} else if ch == '"' {
				inString = false
			}
		} else {
			switch ch {
			case '"':
				inString = true
			case '[', '{':
				depth++
				if depth > maxNestingDepth {
					return fmt.Errorf("skir: maximum JSON nesting depth %d exceeded", maxNestingDepth)
				}
			case ']', '}':
				depth--
				if depth < 0 {
					return fmt.Errorf("skir: unmatched JSON closing delimiter")
				}
			}
		}
	}
	if inString || depth != 0 {
		return fmt.Errorf("skir: unterminated JSON string or container")
	}
	return nil
}

// expectBinaryDepthWithinLimit checks Skir binary data positioned after the
// "skir" prefix. Leaves data unchanged. Binary arrays and value-bearing enum
// wrappers add one nesting level; scalar values have depth 0.
func expectBinaryDepthWithinLimit(data []byte, maxNestingDepth int) error {
	if maxNestingDepth < 0 {
		return fmt.Errorf("skir: maxNestingDepth must be non-negative")
	}
	in := newBinaryInput(data, false)
	remaining := []int64{1}
	for len(remaining) > 0 {
		lastIdx := len(remaining) - 1
		if remaining[lastIdx] == 0 {
			remaining = remaining[:lastIdx]
			continue
		}
		remaining[lastIdx]--
		wire := in.readUint8()
		if in.overflowed {
			return fmt.Errorf("skir: unexpected end of binary input")
		}
		var children int64
		switch wire {
		case 232, 236:
			in.readBytes(2)
		case 233, 237, 240:
			in.readBytes(4)
		case 234, 238, 239, 241:
			in.readBytes(8)
		case 235:
			in.readBytes(1)
		case 243, 245:
			length := decodeNumber(&in)
			if in.overflowed {
				return fmt.Errorf("skir: unexpected end of binary input")
			}
			if length < 0 {
				return fmt.Errorf("skir: negative binary byte length")
			}
			if length > int64(len(in.data)-in.offset) {
				return fmt.Errorf("skir: unexpected end of binary input")
			}
			in.offset += int(length)
		case 247, 251, 252, 253, 254:
			children = 1
		case 248:
			children = 2
		case 249:
			children = 3
		case 250:
			count := decodeNumber(&in)
			if in.overflowed {
				return fmt.Errorf("skir: unexpected end of binary input")
			}
			if count < 0 {
				return fmt.Errorf("skir: negative binary element count")
			}
			children = count
		}
		if in.overflowed {
			return fmt.Errorf("skir: unexpected end of binary input")
		}
		if wire >= 246 && wire <= 254 {
			if len(remaining) > maxNestingDepth {
				return fmt.Errorf("skir: maximum binary nesting depth %d exceeded", maxNestingDepth)
			}
		}
		if children > 0 {
			remaining = append(remaining, children)
		}
	}
	if in.offset != len(in.data) {
		return fmt.Errorf("skir: extra bytes after binary value")
	}
	return nil
}
