package skirrpc

import (
	"bytes"
	"compress/flate"
	"compress/gzip"
	"compress/zlib"
	"fmt"
	"io"
	"strings"

	skir "github.com/gepheum/skir-go-client"
)

// CompressionCodec defines a message compression codec for SkirRPC framed
// streams (such as gzip, deflate, or custom codecs like zstd).
type CompressionCodec interface {
	// Name returns the wire encoding name (e.g. "gzip", "deflate", "identity").
	Name() string
	// Compress compresses raw message bytes.
	Compress(data []byte) ([]byte, error)
	// Decompress decompresses wire bytes while enforcing a strict upper bound
	// of maxBytes uncompressed bytes to protect against decompression bombs.
	// If the decompressed output exceeds maxBytes, it must return an *skir.RpcError
	// with code RpcErrorCodeResourceExhausted.
	Decompress(data []byte, maxBytes int) ([]byte, error)
}

// IdentityCodec is the built-in no-op codec ("identity").
var IdentityCodec CompressionCodec = identityCodec{}

// GzipCodec is the built-in gzip codec ("gzip").
var GzipCodec CompressionCodec = gzipCodec{}

// DeflateCodec is the built-in deflate codec ("deflate", zlib-wrapped RFC 1950
// with raw RFC 1951 fallback on decode for maximum cross-language interop).
var DeflateCodec CompressionCodec = deflateCodec{}

type identityCodec struct{}

func (identityCodec) Name() string { return "identity" }
func (identityCodec) Compress(data []byte) ([]byte, error) {
	return data, nil
}
func (identityCodec) Decompress(data []byte, maxBytes int) ([]byte, error) {
	if len(data) > maxBytes {
		return nil, skir.NewRpcError(
			skir.RpcErrorCodeResourceExhausted,
			fmt.Sprintf("message size (%d bytes) exceeds maximum (%d bytes)", len(data), maxBytes),
		)
	}
	return data, nil
}

type gzipCodec struct{}

func (gzipCodec) Name() string { return "gzip" }

func (gzipCodec) Compress(data []byte) ([]byte, error) {
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	if _, err := zw.Write(data); err != nil {
		_ = zw.Close()
		return nil, err
	}
	if err := zw.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func (gzipCodec) Decompress(data []byte, maxBytes int) ([]byte, error) {
	zr, err := gzip.NewReader(bytes.NewReader(data))
	if err != nil {
		return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "gzip decompress error: "+err.Error()).WithCause(err)
	}
	defer zr.Close()
	return readBounded(zr, maxBytes, "gzip")
}

type deflateCodec struct{}

func (deflateCodec) Name() string { return "deflate" }

func (deflateCodec) Compress(data []byte) ([]byte, error) {
	var buf bytes.Buffer
	zw := zlib.NewWriter(&buf)
	if _, err := zw.Write(data); err != nil {
		_ = zw.Close()
		return nil, err
	}
	if err := zw.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func (deflateCodec) Decompress(data []byte, maxBytes int) ([]byte, error) {
	// Standard HTTP/Node/Python deflate uses zlib wrapper (RFC 1950).
	zr, err := zlib.NewReader(bytes.NewReader(data))
	if err == nil {
		defer zr.Close()
		return readBounded(zr, maxBytes, "deflate")
	}
	// Fallback to raw deflate (RFC 1951) if the peer omitted the zlib header.
	fr := flate.NewReader(bytes.NewReader(data))
	defer fr.Close()
	return readBounded(fr, maxBytes, "deflate")
}

// readBounded reads up to maxBytes+1 bytes from r and returns RESOURCE_EXHAUSTED
// immediately if the decompressed stream exceeds maxBytes (zip-bomb protection).
func readBounded(r io.Reader, maxBytes int, codecName string) ([]byte, error) {
	limit := int64(maxBytes) + 1
	data, err := io.ReadAll(io.LimitReader(r, limit))
	if err != nil {
		return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, codecName+" decompress error: "+err.Error()).WithCause(err)
	}
	if len(data) > maxBytes {
		return nil, skir.NewRpcError(
			skir.RpcErrorCodeResourceExhausted,
			fmt.Sprintf("decompressed message exceeds maximum size (%d bytes)", maxBytes),
		)
	}
	return data, nil
}

// codecRegistry manages built-in and custom compression codecs.
type codecRegistry struct {
	byName map[string]CompressionCodec
	order  []string
}

func newCodecRegistry(custom []CompressionCodec) *codecRegistry {
	reg := &codecRegistry{
		byName: make(map[string]CompressionCodec),
	}
	reg.register(IdentityCodec)
	reg.register(GzipCodec)
	reg.register(DeflateCodec)
	for _, c := range custom {
		if c != nil && c.Name() != "" {
			reg.register(c)
		}
	}
	return reg
}

func (r *codecRegistry) register(c CompressionCodec) {
	name := strings.ToLower(strings.TrimSpace(c.Name()))
	if _, exists := r.byName[name]; !exists {
		r.order = append(r.order, name)
	}
	r.byName[name] = c
}

func (r *codecRegistry) get(name string) (CompressionCodec, bool) {
	if name == "" {
		return IdentityCodec, true
	}
	c, ok := r.byName[strings.ToLower(strings.TrimSpace(name))]
	return c, ok
}

// acceptEncodingHeader returns the comma-separated list of supported encodings
// (excluding "identity") for skir-accept-encoding.
func (r *codecRegistry) acceptEncodingHeader() string {
	var parts []string
	for _, name := range r.order {
		if name != "identity" {
			parts = append(parts, name)
		}
	}
	return strings.Join(parts, ", ")
}

// negotiateResponseCodec selects the outbound response codec given the server's
// configured preference and the client's skir-accept-encoding header.
func (r *codecRegistry) negotiateResponseCodec(preferred string, acceptHeader string) CompressionCodec {
	pref := strings.ToLower(strings.TrimSpace(preferred))
	if pref == "" || pref == "identity" {
		return IdentityCodec
	}
	codec, ok := r.get(pref)
	if !ok {
		return IdentityCodec
	}
	// Only use preferred compression if the client advertised support for it.
	for _, part := range strings.Split(acceptHeader, ",") {
		if strings.ToLower(strings.TrimSpace(part)) == pref {
			return codec
		}
	}
	return IdentityCodec
}
