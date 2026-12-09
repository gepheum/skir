package skirrpc

import (
	"bytes"
	"errors"
	"io"
	"strings"
	"testing"
	"time"

	skir "github.com/gepheum/skir-go-client"
)

func TestFraming_RoundTripAndCompression(t *testing.T) {
	payload := []byte(strings.Repeat(`"hello skir-rpc"`, 64))

	for _, codec := range []CompressionCodec{IdentityCodec, GzipCodec, DeflateCodec} {
		t.Run(codec.Name(), func(t *testing.T) {
			msgFrame, err := EncodeMessageFrame(payload, FrameEncodeOptions{
				Codec:               codec,
				MinCompressionBytes: 256,
			})
			if err != nil {
				t.Fatalf("EncodeMessageFrame: %v", err)
			}
			if codec.Name() != "identity" && (msgFrame[0]&FrameFlagCompressed) == 0 {
				t.Errorf("expected FrameFlagCompressed to be set for %s", codec.Name())
			}

			trailers := skir.NewHeaders()
			trailers.Append("x-trace", "a")
			trailers.Append("x-trace", "b")
			detailErr := skir.WithErrorDetail(
				skir.NewRpcError(skir.RpcErrorCodeNotFound, "missing"),
				skir.StringSerializer(),
				"item-99",
			)
			eosFrame, err := EncodeEndStreamFrame(EndStreamEnvelope{
				Code:     skir.RpcErrorCodeNotFound.WireNumber(),
				Message:  "missing",
				Details:  detailErr.RawDetails(),
				Trailers: trailers,
			}, FrameEncodeOptions{Codec: codec, MinCompressionBytes: 256})
			if err != nil {
				t.Fatalf("EncodeEndStreamFrame: %v", err)
			}

			stream := append(msgFrame, eosFrame...)
			fr := NewFrameReader(bytes.NewReader(stream), codec, DefaultMaxMessageBytes)

			f1, err := fr.Next()
			if err != nil {
				t.Fatalf("Next #1: %v", err)
			}
			if f1.IsEndStream || !bytes.Equal(f1.Payload, payload) {
				t.Fatalf("frame #1 payload mismatch")
			}

			f2, err := fr.Next()
			if err != nil {
				t.Fatalf("Next #2: %v", err)
			}
			if !f2.IsEndStream {
				t.Fatalf("expected end-stream frame")
			}
			if f2.EndStream.Code != 5 || f2.EndStream.Message != "missing" {
				t.Fatalf("unexpected EOS: %+v", f2.EndStream)
			}
			if got := f2.EndStream.Trailers.Get("x-trace"); got != "a, b" {
				t.Errorf("trailers x-trace = %q, want %q", got, "a, b")
			}
			rebuilt := skir.NewRpcError(skir.RpcErrorCodeNotFound, f2.EndStream.Message).WithRawDetails(f2.EndStream.Details)
			d, ok := skir.GetErrorDetail(rebuilt, skir.StringSerializer())
			if !ok || d != "item-99" {
				t.Errorf("error detail = (%q, %v), want (item-99, true)", d, ok)
			}

			if _, err := fr.Next(); err != io.EOF {
				t.Errorf("expected io.EOF, got %v", err)
			}
		})
	}
}

func TestFraming_ZipBombProtection(t *testing.T) {
	// 1 MiB of zeros compresses to ~1 KiB with gzip, easily fitting under the wire
	// limit, but exceeding a 10 KiB maxReceiveMessageBytes uncompressed limit!
	bomb := make([]byte, 1024*1024)
	frame, err := EncodeMessageFrame(bomb, FrameEncodeOptions{
		Codec:               GzipCodec,
		MinCompressionBytes: 1,
		MaxSendMessageBytes: 2 * 1024 * 1024,
	})
	if err != nil {
		t.Fatalf("EncodeMessageFrame: %v", err)
	}
	if len(frame) > 4096 {
		t.Fatalf("expected compressed bomb to be tiny, got %d bytes", len(frame))
	}

	fr := NewFrameReader(bytes.NewReader(frame), GzipCodec, 10*1024)
	_, err = fr.Next()
	var rpcErr *skir.RpcError
	if !errors.As(err, &rpcErr) || rpcErr.Code != skir.RpcErrorCodeResourceExhausted {
		t.Fatalf("expected RESOURCE_EXHAUSTED for zip bomb, got %v", err)
	}
}

func TestFraming_TruncatedAndInvalidFlags(t *testing.T) {
	// Truncated header (3 bytes)
	fr := NewFrameReader(bytes.NewReader([]byte{0x00, 0x00, 0x00}), IdentityCodec, DefaultMaxMessageBytes)
	_, err := fr.Next()
	var rpcErr *skir.RpcError
	if !errors.As(err, &rpcErr) || rpcErr.Code != skir.RpcErrorCodeDataLoss {
		t.Fatalf("expected DATA_LOSS for truncated header, got %v", err)
	}

	// Truncated payload
	fr2 := NewFrameReader(bytes.NewReader([]byte{0x00, 0x00, 0x00, 0x00, 0x10, 0x01, 0x02}), IdentityCodec, DefaultMaxMessageBytes)
	_, err = fr2.Next()
	if !errors.As(err, &rpcErr) || rpcErr.Code != skir.RpcErrorCodeDataLoss {
		t.Fatalf("expected DATA_LOSS for truncated payload, got %v", err)
	}

	// Unknown flag bit 0x04
	fr3 := NewFrameReader(bytes.NewReader([]byte{0x04, 0x00, 0x00, 0x00, 0x00}), IdentityCodec, DefaultMaxMessageBytes)
	_, err = fr3.Next()
	if !errors.As(err, &rpcErr) || rpcErr.Code != skir.RpcErrorCodeInternal {
		t.Fatalf("expected INTERNAL for unknown flags, got %v", err)
	}
}

func TestTimeoutHeader_FormatAndParse(t *testing.T) {
	cases := []struct {
		raw  string
		want time.Duration
	}{
		{"500m", 500 * time.Millisecond},
		{"3S", 3 * time.Second},
		{"2M", 2 * time.Minute},
		{"1H", time.Hour},
		{"500u", time.Millisecond},
		{"100n", time.Millisecond},
	}
	for _, tc := range cases {
		got, ok := ParseTimeoutHeader(tc.raw)
		if !ok || got != tc.want {
			t.Errorf("ParseTimeoutHeader(%q) = (%v, %v), want (%v, true)", tc.raw, got, ok, tc.want)
		}
	}
	if _, ok := ParseTimeoutHeader("bad"); ok {
		t.Errorf("expected invalid timeout to fail")
	}
	if got := FormatTimeoutHeader(1500 * time.Millisecond); got != "1500m" {
		t.Errorf("FormatTimeoutHeader(1500ms) = %q, want 1500m", got)
	}
}
