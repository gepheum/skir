package skir_client

import (
	"bytes"
	"math"
	"strings"
	"testing"
)

func TestJsonDepthCountsContainersNotScalars(t *testing.T) {
	for _, json := range []string{"0", "true", "null", `"text"`} {
		if err := expectJsonDepthWithinLimit(json, 0); err != nil {
			t.Errorf("expectJsonDepthWithinLimit(%q, 0) unexpected error: %v", json, err)
		}
	}
	for _, json := range []string{"[]", "{}", "[0]", `{"key":0}`, "[0,1,2]"} {
		if err := expectJsonDepthWithinLimit(json, 1); err != nil {
			t.Errorf("expectJsonDepthWithinLimit(%q, 1) unexpected error: %v", json, err)
		}
		if err := expectJsonDepthWithinLimit(json, 0); err == nil {
			t.Errorf("expectJsonDepthWithinLimit(%q, 0) expected error, got nil", json)
		}
	}
	for _, json := range []string{"[[0]]", `{"key":[]}`, "[{},[]]"} {
		if err := expectJsonDepthWithinLimit(json, 2); err != nil {
			t.Errorf("expectJsonDepthWithinLimit(%q, 2) unexpected error: %v", json, err)
		}
		if err := expectJsonDepthWithinLimit(json, 1); err == nil {
			t.Errorf("expectJsonDepthWithinLimit(%q, 1) expected error, got nil", json)
		}
	}
}

func TestJsonDepthMalformedInputs(t *testing.T) {
	for _, json := range []string{"]", "}", "[0]]", `"unterminated`, "[0", `{"k":0`} {
		if err := expectJsonDepthWithinLimit(json, 10); err == nil {
			t.Errorf("expectJsonDepthWithinLimit(%q, 10) expected error, got nil", json)
		}
	}
}

func TestJsonStringsIgnoreDelimitersAndEscapes(t *testing.T) {
	value := `[{]}"\"\\`
	strSer := StringSerializer()
	arrSer := ArraySerializer(strSer)
	if err := expectJsonDepthWithinLimit(strSer.ToJson(value), 0); err != nil {
		t.Fatalf("string scalar failed depth 0: %v", err)
	}
	if err := expectJsonDepthWithinLimit(arrSer.ToJson(ArrayFromSlice([]string{value})), 1); err != nil {
		t.Fatalf("array of string failed depth 1: %v", err)
	}
	if err := expectJsonDepthWithinLimit(`{"[\"{" :0}`, 1); err != nil {
		t.Fatalf("object with escaped quote in key failed depth 1: %v", err)
	}
	if err := expectJsonDepthWithinLimit("["+strSer.ToJson(value)+",[]]", 1); err == nil {
		t.Fatalf("expected error for nested empty array at depth 1")
	}
}

func TestBinaryBufferRemainsUnchanged(t *testing.T) {
	buf := []byte{247, 0}
	original := append([]byte(nil), buf...)
	if err := expectBinaryDepthWithinLimit(buf, 1); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if err := expectBinaryDepthWithinLimit(buf, 0); err == nil {
		t.Fatalf("expected error for depth 0")
	}
	if !bytes.Equal(buf, original) {
		t.Fatalf("buffer was mutated: got %v, want %v", buf, original)
	}
}

func TestBinaryDepthCountsArraysIncludingEmpty(t *testing.T) {
	scalar := Int32Serializer().ToBytes(42)[4:]
	if err := expectBinaryDepthWithinLimit(scalar, 0); err != nil {
		t.Fatalf("scalar failed depth 0: %v", err)
	}
	listSer := ArraySerializer(Int32Serializer())
	for _, values := range [][]int32{{}, {0}, {0, 1}, {0, 1, 2}, {0, 1, 2, 3}} {
		payload := listSer.ToBytes(ArrayFromSlice(values))[4:]
		if err := expectBinaryDepthWithinLimit(payload, 1); err != nil {
			t.Errorf("list %v failed depth 1: %v", values, err)
		}
		if err := expectBinaryDepthWithinLimit(payload, 0); err == nil {
			t.Errorf("list %v expected error at depth 0", values)
		}
	}
	nestedSer := ArraySerializer(listSer)
	for _, values := range [][]Array[int32]{
		{ArrayFromSlice([]int32{})},
		{ArrayFromSlice([]int32{0})},
	} {
		payload := nestedSer.ToBytes(ArrayFromSlice(values))[4:]
		if err := expectBinaryDepthWithinLimit(payload, 2); err != nil {
			t.Errorf("nested list failed depth 2: %v", err)
		}
		if err := expectBinaryDepthWithinLimit(payload, 1); err == nil {
			t.Errorf("nested list expected error at depth 1")
		}
	}
}

func TestBinarySkipsScalarPayloads(t *testing.T) {
	payloads := [][]byte{
		Int32Serializer().ToBytes(-1),
		Int32Serializer().ToBytes(-1000),
		Int32Serializer().ToBytes(math.MinInt32),
		Int32Serializer().ToBytes(1000),
		Int32Serializer().ToBytes(math.MaxInt32),
		Int64Serializer().ToBytes(math.MinInt64),
		Hash64Serializer().ToBytes(math.MaxUint64),
		Float32Serializer().ToBytes(1.5),
		Float64Serializer().ToBytes(1.5),
		StringSerializer().ToBytes("[[[{"),
		BytesSerializer().ToBytes(BytesFromSlice([]byte{247, 250})),
	}
	for i, payload := range payloads {
		if err := expectBinaryDepthWithinLimit(payload[4:], 0); err != nil {
			t.Errorf("payload %d failed depth 0: %v", i, err)
		}
	}
}

func TestBinaryEnumWrappersAddNestingLevels(t *testing.T) {
	for wire := uint8(251); wire <= 254; wire++ {
		buf := []byte{wire, 247, 0}
		if err := expectBinaryDepthWithinLimit(buf, 2); err != nil {
			t.Errorf("wire %d failed depth 2: %v", wire, err)
		}
		if err := expectBinaryDepthWithinLimit(buf, 1); err == nil {
			t.Errorf("wire %d expected error at depth 1", wire)
		}
	}
}

func TestDepthChecksAreIterativeForDeepNesting(t *testing.T) {
	const depth = 10000
	json := strings.Repeat("[", depth) + "0" + strings.Repeat("]", depth)
	if err := expectJsonDepthWithinLimit(json, depth); err != nil {
		t.Fatalf("deep JSON failed at exact depth %d: %v", depth, err)
	}
	if err := expectJsonDepthWithinLimit(json, depth-1); err == nil {
		t.Fatalf("deep JSON expected error at depth %d", depth-1)
	}
	binary := make([]byte, depth+1)
	for i := 0; i < depth; i++ {
		binary[i] = 247
	}
	binary[depth] = 0
	if err := expectBinaryDepthWithinLimit(binary, depth); err != nil {
		t.Fatalf("deep binary failed at exact depth %d: %v", depth, err)
	}
	if err := expectBinaryDepthWithinLimit(binary, depth-1); err == nil {
		t.Fatalf("deep binary expected error at depth %d", depth-1)
	}
}

func TestNegativeDepthLimitsRejectedInternally(t *testing.T) {
	if err := expectJsonDepthWithinLimit("0", -1); err == nil {
		t.Errorf("expected error for negative JSON depth limit")
	}
	if err := expectBinaryDepthWithinLimit([]byte{0}, -1); err == nil {
		t.Errorf("expected error for negative binary depth limit")
	}
}

func TestBinaryTrailingBytesAndTruncatedRejected(t *testing.T) {
	if err := expectBinaryDepthWithinLimit([]byte{0, 0}, 0); err == nil {
		t.Errorf("expected error for trailing binary bytes")
	}
	if err := expectBinaryDepthWithinLimit([]byte{}, 0); err == nil {
		t.Errorf("expected error for empty binary input")
	}
	if err := expectBinaryDepthWithinLimit([]byte{247}, 1); err == nil {
		t.Errorf("expected error for truncated binary array")
	}
}

func TestSerializerEnforcesDepthLimits(t *testing.T) {
	ser := ArraySerializer(ArraySerializer(Int32Serializer()))
	val := ArrayFromSlice([]Array[int32]{ArrayFromSlice([]int32{42})})
	json := ser.ToJson(val)
	binary := ser.ToBytes(val)

	for _, keep := range []bool{false, true} {
		var okOpts, failOpts []DeserializeOption
		if keep {
			okOpts = []DeserializeOption{KeepUnrecognizedValues{}, WithMaxNestingDepth(2)}
			failOpts = []DeserializeOption{KeepUnrecognizedValues{}, WithMaxNestingDepth(1)}
		} else {
			okOpts = []DeserializeOption{WithMaxNestingDepth(2)}
			failOpts = []DeserializeOption{WithMaxNestingDepth(1)}
		}
		got, err := ser.FromJson(json, okOpts...)
		if err != nil {
			t.Fatalf("FromJson(depth=2, keep=%v) unexpected error: %v", keep, err)
		}
		if got.Len() != 1 || got.At(0).Len() != 1 || got.At(0).At(0) != 42 {
			t.Fatalf("unexpected decoded value: %v", got)
		}
		if _, err := ser.FromJson(json, failOpts...); err == nil {
			t.Fatalf("FromJson(depth=1, keep=%v) expected error", keep)
		}
		for _, payload := range [][]byte{binary, []byte(json)} {
			got, err := ser.FromBytes(payload, okOpts...)
			if err != nil {
				t.Fatalf("FromBytes(depth=2, keep=%v) unexpected error: %v", keep, err)
			}
			if got.Len() != 1 || got.At(0).Len() != 1 || got.At(0).At(0) != 42 {
				t.Fatalf("unexpected decoded value from bytes: %v", got)
			}
			if _, err := ser.FromBytes(payload, failOpts...); err == nil {
				t.Fatalf("FromBytes(depth=1, keep=%v) expected error", keep)
			}
		}
	}
}

func TestSerializerNegativeDepthDisablesCheck(t *testing.T) {
	ser := ArraySerializer(Int32Serializer())
	val := ArrayFromSlice([]int32{42})
	json := ser.ToJson(val)
	binary := ser.ToBytes(val)
	for _, limit := range []int{-1, -2} {
		if _, err := ser.FromJson(json, WithMaxNestingDepth(limit)); err != nil {
			t.Fatalf("FromJson(depth=%d) unexpected error: %v", limit, err)
		}
		for _, payload := range [][]byte{binary, []byte(json)} {
			if _, err := ser.FromBytes(payload, WithMaxNestingDepth(limit)); err != nil {
				t.Fatalf("FromBytes(depth=%d) unexpected error: %v", limit, err)
			}
		}
	}
}

func TestSerializerZeroDepthAllowsScalarsRejectsContainers(t *testing.T) {
	intSer := Int32Serializer()
	got, err := intSer.FromJson("42", WithMaxNestingDepth(0))
	if err != nil || got != 42 {
		t.Fatalf("FromJson scalar at depth 0: got (%v, %v), want (42, nil)", got, err)
	}
	for _, payload := range [][]byte{intSer.ToBytes(42), []byte("42")} {
		got, err := intSer.FromBytes(payload, WithMaxNestingDepth(0))
		if err != nil || got != 42 {
			t.Fatalf("FromBytes scalar at depth 0: got (%v, %v), want (42, nil)", got, err)
		}
	}

	arrSer := ArraySerializer(intSer)
	if _, err := arrSer.FromJson("[]", WithMaxNestingDepth(0)); err == nil {
		t.Fatalf("FromJson empty array at depth 0 expected error")
	}
	for _, payload := range [][]byte{arrSer.ToBytes(ArrayFromSlice([]int32{})), []byte("[]")} {
		if _, err := arrSer.FromBytes(payload, WithMaxNestingDepth(0)); err == nil {
			t.Fatalf("FromBytes empty array at depth 0 expected error")
		}
	}
}
