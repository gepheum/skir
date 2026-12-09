package skirrpc

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"strings"

	skir "github.com/gepheum/skir-go-client"
)

const (
	// DefaultMaxMessageBytes is the default maximum uncompressed message size (4 MiB).
	DefaultMaxMessageBytes = 4 * 1024 * 1024

	// DefaultMinCompressionBytes is the default minimum payload size (bytes)
	// before applying message compression.
	DefaultMinCompressionBytes = 256

	// FrameFlagCompressed (bit 0) indicates the frame payload is compressed with
	// the stream's negotiated skir-encoding codec.
	FrameFlagCompressed byte = 0x01

	// FrameFlagEndStream (bit 1) indicates a terminal End-Of-Stream JSON envelope
	// frame carrying status code, optional message, optional Base64 error details,
	// and trailing headers.
	FrameFlagEndStream byte = 0x02

	// ContentTypeSkir is the canonical MIME type for framed SkirRPC streams.
	ContentTypeSkir = "application/skir"
)

// IsFramedContentType reports whether contentType identifies a framed SkirRPC
// stream ("application/skir").
func IsFramedContentType(contentType string) bool {
	if contentType == "" {
		return false
	}
	mediaType := strings.TrimSpace(strings.Split(contentType, ";")[0])
	return strings.EqualFold(mediaType, ContentTypeSkir)
}

// EndStreamEnvelope is the decoded contents of a terminal 0x02 End-Of-Stream frame.
type EndStreamEnvelope struct {
	// Code is 0 for OK, or 1..16 for a canonical SkirRPC error code.
	Code int
	// Message is the optional human-readable error message.
	Message string
	// Details holds any packed typed Skir error details.
	Details []skir.PackedErrorDetail
	// Trailers holds trailing headers sent by the server.
	Trailers skir.Headers
}

type endStreamWireJSON struct {
	Code     int                 `json:"code"`
	Message  string              `json:"message,omitempty"`
	Details  string              `json:"details,omitempty"`
	Trailers map[string][]string `json:"trailers,omitempty"`
}

// FrameEncodeOptions controls outbound frame encoding.
type FrameEncodeOptions struct {
	Codec               CompressionCodec
	MinCompressionBytes int
	MaxSendMessageBytes int
}

// EncodeMessageFrame encodes uncompressedPayload into a 5-byte length-prefixed
// SkirRPC frame: [flags: u8][length: u32 BE][payload].
func EncodeMessageFrame(uncompressedPayload []byte, opts FrameEncodeOptions) ([]byte, error) {
	maxBytes := opts.MaxSendMessageBytes
	if maxBytes <= 0 {
		maxBytes = DefaultMaxMessageBytes
	}
	if len(uncompressedPayload) > maxBytes {
		return nil, skir.NewRpcError(
			skir.RpcErrorCodeResourceExhausted,
			fmt.Sprintf("outbound message size (%d bytes) exceeds maximum (%d bytes)", len(uncompressedPayload), maxBytes),
		)
	}

	codec := opts.Codec
	if codec == nil {
		codec = IdentityCodec
	}
	minCompress := opts.MinCompressionBytes
	if minCompress <= 0 {
		minCompress = DefaultMinCompressionBytes
	}

	var flags byte
	wirePayload := uncompressedPayload
	if codec.Name() != "identity" && len(uncompressedPayload) >= minCompress {
		compressed, err := codec.Compress(uncompressedPayload)
		if err != nil {
			return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "compression failed: "+err.Error()).WithCause(err)
		}
		wirePayload = compressed
		flags |= FrameFlagCompressed
	}

	return buildRawFrame(flags, wirePayload), nil
}

// EncodeEndStreamFrame encodes a terminal 0x02 End-Of-Stream JSON envelope frame.
func EncodeEndStreamFrame(env EndStreamEnvelope, opts FrameEncodeOptions) ([]byte, error) {
	wire := endStreamWireJSON{
		Code:    env.Code,
		Message: env.Message,
	}
	if len(env.Details) > 0 {
		wire.Details = skir.EncodeErrorDetailsBase64(env.Details)
	}
	filteredTrailers := filterUserHeaders(env.Trailers)
	if !filteredTrailers.Empty() {
		wire.Trailers = filteredTrailers.ToMultiMap()
	}

	uncompressed, err := json.Marshal(wire)
	if err != nil {
		return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "failed to encode end-of-stream envelope: "+err.Error()).WithCause(err)
	}

	maxBytes := opts.MaxSendMessageBytes
	if maxBytes <= 0 {
		maxBytes = DefaultMaxMessageBytes
	}
	if len(uncompressed) > maxBytes {
		return nil, skir.NewRpcError(
			skir.RpcErrorCodeResourceExhausted,
			fmt.Sprintf("end-of-stream frame (%d bytes) exceeds maximum (%d bytes)", len(uncompressed), maxBytes),
		)
	}

	codec := opts.Codec
	if codec == nil {
		codec = IdentityCodec
	}
	minCompress := opts.MinCompressionBytes
	if minCompress <= 0 {
		minCompress = DefaultMinCompressionBytes
	}

	flags := FrameFlagEndStream
	wirePayload := uncompressed
	if codec.Name() != "identity" && len(uncompressed) >= minCompress {
		compressed, err := codec.Compress(uncompressed)
		if err != nil {
			return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "compression failed: "+err.Error()).WithCause(err)
		}
		wirePayload = compressed
		flags |= FrameFlagCompressed
	}

	return buildRawFrame(flags, wirePayload), nil
}

// DecodeEndStreamPayload decodes an uncompressed 0x02 End-Of-Stream JSON payload.
func DecodeEndStreamPayload(payload []byte) (EndStreamEnvelope, error) {
	var wire endStreamWireJSON
	if err := json.Unmarshal(payload, &wire); err != nil {
		return EndStreamEnvelope{}, skir.NewRpcError(
			skir.RpcErrorCodeInternal,
			"invalid JSON in SkirRPC end-of-stream frame: "+err.Error(),
		).WithCause(err)
	}
	var details []skir.PackedErrorDetail
	if wire.Details != "" {
		d, err := skir.DecodeErrorDetailsBase64(wire.Details)
		if err != nil {
			return EndStreamEnvelope{}, skir.NewRpcError(
				skir.RpcErrorCodeInternal,
				"malformed error details in end-of-stream frame: "+err.Error(),
			).WithCause(err)
		}
		details = d
	}
	trailers := filterUserHeaders(skir.HeadersFromMultiMap(wire.Trailers))
	return EndStreamEnvelope{
		Code:     wire.Code,
		Message:  wire.Message,
		Details:  details,
		Trailers: trailers,
	}, nil
}

func buildRawFrame(flags byte, payload []byte) []byte {
	frame := make([]byte, 5+len(payload))
	frame[0] = flags
	binary.BigEndian.PutUint32(frame[1:5], uint32(len(payload)))
	copy(frame[5:], payload)
	return frame
}

// DecodedFrame represents a single decoded frame from [FrameReader].
type DecodedFrame struct {
	IsEndStream bool
	Payload     []byte
	EndStream   EndStreamEnvelope
}

// FrameReader reads 5-byte length-prefixed SkirRPC frames from an [io.Reader],
// enforcing wire length limits, decompression bomb protection, flag validation,
// and truncated-frame detection (DATA_LOSS).
type FrameReader struct {
	r                      io.Reader
	codec                  CompressionCodec
	maxReceiveMessageBytes int
	endStreamReceived      bool
}

// NewFrameReader creates a [FrameReader] over r.
func NewFrameReader(r io.Reader, codec CompressionCodec, maxReceiveMessageBytes int) *FrameReader {
	if codec == nil {
		codec = IdentityCodec
	}
	if maxReceiveMessageBytes <= 0 {
		maxReceiveMessageBytes = DefaultMaxMessageBytes
	}
	return &FrameReader{
		r:                      r,
		codec:                  codec,
		maxReceiveMessageBytes: maxReceiveMessageBytes,
	}
}

// Next reads the next complete frame from the stream.
// Returns io.EOF cleanly only when the stream ends at a frame boundary.
// Partial trailing bytes at EOF return an *skir.RpcError with RpcErrorCodeDataLoss.
func (fr *FrameReader) Next() (DecodedFrame, error) {
	var header [5]byte
	n, err := io.ReadFull(fr.r, header[:])
	if err == io.EOF && n == 0 {
		return DecodedFrame{}, io.EOF
	}
	if err == io.ErrUnexpectedEOF || (err == io.EOF && n > 0) {
		return DecodedFrame{}, skir.NewRpcError(
			skir.RpcErrorCodeDataLoss,
			fmt.Sprintf("truncated SkirRPC frame header (%d bytes)", n),
		)
	}
	if err != nil {
		return DecodedFrame{}, err
	}

	flags := header[0]
	if (flags & ^byte(FrameFlagCompressed|FrameFlagEndStream)) != 0 {
		return DecodedFrame{}, skir.NewRpcError(
			skir.RpcErrorCodeInternal,
			fmt.Sprintf("unknown SkirRPC frame flags: 0x%02x", flags),
		)
	}

	length := binary.BigEndian.Uint32(header[1:5])
	if int64(length) > int64(fr.maxReceiveMessageBytes) {
		return DecodedFrame{}, skir.NewRpcError(
			skir.RpcErrorCodeResourceExhausted,
			fmt.Sprintf("inbound frame size (%d bytes) exceeds maximum (%d bytes)", length, fr.maxReceiveMessageBytes),
		)
	}

	wirePayload := make([]byte, length)
	if length > 0 {
		if _, err := io.ReadFull(fr.r, wirePayload); err != nil {
			if err == io.EOF || err == io.ErrUnexpectedEOF {
				return DecodedFrame{}, skir.NewRpcError(
					skir.RpcErrorCodeDataLoss,
					"truncated SkirRPC frame payload",
				)
			}
			return DecodedFrame{}, err
		}
	}

	payload := wirePayload
	if (flags & FrameFlagCompressed) != 0 {
		if fr.codec.Name() == "identity" {
			return DecodedFrame{}, skir.NewRpcError(
				skir.RpcErrorCodeInternal,
				"received compressed SkirRPC frame without negotiated skir-encoding",
			)
		}
		decompressed, err := fr.codec.Decompress(wirePayload, fr.maxReceiveMessageBytes)
		if err != nil {
			return DecodedFrame{}, err
		}
		payload = decompressed
	}

	if (flags & FrameFlagEndStream) != 0 {
		if fr.endStreamReceived {
			return DecodedFrame{}, skir.NewRpcError(
				skir.RpcErrorCodeInternal,
				"duplicate SkirRPC end-of-stream frame",
			)
		}
		fr.endStreamReceived = true
		env, err := DecodeEndStreamPayload(payload)
		if err != nil {
			return DecodedFrame{}, err
		}
		return DecodedFrame{
			IsEndStream: true,
			EndStream:   env,
		}, nil
	}

	if fr.endStreamReceived {
		return DecodedFrame{}, skir.NewRpcError(
			skir.RpcErrorCodeInternal,
			"received message frame after end-of-stream frame",
		)
	}

	return DecodedFrame{
		Payload: payload,
	}, nil
}

// reservedProtocolHeaders are transport/protocol headers that are excluded from
// user-facing header/trailer maps.
var reservedProtocolHeaders = map[string]struct{}{
	"content-type":            {},
	"content-length":          {},
	"content-encoding":        {},
	"transfer-encoding":       {},
	"connection":              {},
	"keep-alive":              {},
	"upgrade":                 {},
	"host":                    {},
	"te":                      {},
	"skir-status":             {},
	"skir-message":            {},
	"skir-error-details-bin":  {},
	"skir-status-details-bin": {},
	"skir-encoding":           {},
	"skir-accept-encoding":    {},
	"skir-timeout":            {},
}

func isReservedProtocolHeader(key string) bool {
	_, reserved := reservedProtocolHeaders[strings.ToLower(strings.TrimSpace(key))]
	return reserved
}

func filterUserHeaders(h skir.Headers) skir.Headers {
	if h.Empty() {
		return skir.NewHeaders()
	}
	out := skir.NewHeaders()
	for _, entry := range h.Entries() {
		if !isReservedProtocolHeader(entry.Key) && !strings.HasPrefix(entry.Key, ":") {
			out.Append(entry.Key, entry.Value)
		}
	}
	return out
}
