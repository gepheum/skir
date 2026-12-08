#include "internal_common.h"

#include <zlib.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <limits>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "absl/strings/ascii.h"
#include "absl/strings/escaping.h"
#include "absl/strings/match.h"
#include "absl/strings/numbers.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_join.h"
#include "absl/strings/str_split.h"

namespace skir {
namespace rpc {

namespace {

inline void AppendU32Be(uint32_t v, std::string &out) {
  out.push_back(static_cast<char>((v >> 24) & 0xFF));
  out.push_back(static_cast<char>((v >> 16) & 0xFF));
  out.push_back(static_cast<char>((v >> 8) & 0xFF));
  out.push_back(static_cast<char>(v & 0xFF));
}

inline uint32_t ReadU32Be(const uint8_t *p) {
  return (static_cast<uint32_t>(p[0]) << 24) |
         (static_cast<uint32_t>(p[1]) << 16) |
         (static_cast<uint32_t>(p[2]) << 8) | static_cast<uint32_t>(p[3]);
}

void EscapeJsonStr(absl::string_view input, std::string &out) {
  static constexpr char kHex[] = "0123456789abcdef";
  out.push_back('"');
  for (unsigned char c : input) {
    switch (c) {
    case '"':
      out += "\\\"";
      break;
    case '\\':
      out += "\\\\";
      break;
    case '\b':
      out += "\\b";
      break;
    case '\f':
      out += "\\f";
      break;
    case '\n':
      out += "\\n";
      break;
    case '\r':
      out += "\\r";
      break;
    case '\t':
      out += "\\t";
      break;
    default:
      if (c < 0x20) {
        out += {'\\', 'u', '0', '0', kHex[(c >> 4) & 0x0F], kHex[c & 0x0F]};
      } else {
        out.push_back(static_cast<char>(c));
      }
      break;
    }
  }
  out.push_back('"');
}

RpcResult<std::string> ZlibCompress(absl::string_view input, int window_bits,
                                    absl::string_view codec_name) {
  z_stream zs{};
  if (::deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, window_bits, 8,
                     Z_DEFAULT_STRATEGY) != Z_OK) {
    return RpcError(RpcErrorCode::kInternal,
                    absl::StrCat("deflateInit2 failed for ", codec_name));
  }
  struct ZGuard {
    z_stream *s;
    ~ZGuard() { ::deflateEnd(s); }
  } guard{&zs};

  std::string out;
  out.reserve(std::min<size_t>(input.size() + 32, 65536));

  const auto *in_ptr = reinterpret_cast<const Bytef *>(input.data());
  size_t in_remaining = input.size();
  uint8_t chunk[16384];

  int rc = Z_OK;
  do {
    if (zs.avail_in == 0 && in_remaining > 0) {
      const size_t step =
          std::min<size_t>(in_remaining, std::numeric_limits<uInt>::max());
      zs.next_in = const_cast<Bytef *>(in_ptr);
      zs.avail_in = static_cast<uInt>(step);
      in_ptr += step;
      in_remaining -= step;
    }
    const int flush = (in_remaining == 0 && zs.avail_in == 0)
                          ? Z_FINISH
                          : (in_remaining == 0 ? Z_FINISH : Z_NO_FLUSH);
    zs.next_out = chunk;
    zs.avail_out = sizeof(chunk);
    rc = ::deflate(&zs, flush);
    if (rc != Z_OK && rc != Z_STREAM_END && rc != Z_BUF_ERROR) {
      return RpcError(RpcErrorCode::kInternal,
                      absl::StrCat("zlib deflate failed for ", codec_name));
    }
    const size_t have = sizeof(chunk) - zs.avail_out;
    if (have > 0) {
      out.append(reinterpret_cast<const char *>(chunk), have);
    }
  } while (rc != Z_STREAM_END);

  return out;
}

// Incremental streaming inflate enforcing `max_output_bytes` after EVERY chunk
// to defeat decompression zip bombs without ever allocating excess memory.
RpcResult<std::string> ZlibDecompressBounded(absl::string_view compressed,
                                             int window_bits,
                                             size_t max_output_bytes,
                                             absl::string_view codec_name) {
  if (compressed.empty()) {
    return RpcError(RpcErrorCode::kInternal,
                    absl::StrCat("Empty compressed payload for ", codec_name));
  }

  z_stream zs{};
  if (::inflateInit2(&zs, window_bits) != Z_OK) {
    return RpcError(RpcErrorCode::kInternal,
                    absl::StrCat("inflateInit2 failed for ", codec_name));
  }
  struct ZGuard {
    z_stream *s;
    ~ZGuard() { ::inflateEnd(s); }
  } guard{&zs};

  std::string out;
  const auto *in_ptr = reinterpret_cast<const Bytef *>(compressed.data());
  size_t in_remaining = compressed.size();
  uint8_t chunk[16384];

  int rc = Z_OK;
  while (rc != Z_STREAM_END) {
    if (zs.avail_in == 0 && in_remaining > 0) {
      const size_t step =
          std::min<size_t>(in_remaining, std::numeric_limits<uInt>::max());
      zs.next_in = const_cast<Bytef *>(in_ptr);
      zs.avail_in = static_cast<uInt>(step);
      in_ptr += step;
      in_remaining -= step;
    }

    zs.next_out = chunk;
    zs.avail_out = sizeof(chunk);
    rc = ::inflate(&zs, Z_NO_FLUSH);

    const size_t have = sizeof(chunk) - zs.avail_out;
    if (have > 0) {
      if (have > max_output_bytes || out.size() > max_output_bytes - have) {
        return RpcError(RpcErrorCode::kResourceExhausted,
                        absl::StrCat("Decompressed '", codec_name,
                                     "' message exceeds maximum size (",
                                     max_output_bytes, " bytes)"));
      }
      out.append(reinterpret_cast<const char *>(chunk), have);
    }

    if (rc == Z_STREAM_END) {
      break;
    }
    if (rc == Z_OK) {
      if (zs.avail_in == 0 && in_remaining == 0 &&
          zs.avail_out == sizeof(chunk)) {
        return RpcError(
            RpcErrorCode::kInternal,
            absl::StrCat("Truncated compressed '", codec_name, "' stream"));
      }
      continue;
    }
    return RpcError(
        RpcErrorCode::kInternal,
        absl::StrCat("Failed to decompress '", codec_name, "' message"));
  }

  return out;
}

class IdentityCodecImpl final : public CompressionCodec {
public:
  absl::string_view name() const override { return "identity"; }
  RpcResult<std::string>
  Compress(absl::string_view uncompressed) const override {
    return std::string(uncompressed);
  }
  RpcResult<std::string> Decompress(absl::string_view compressed,
                                    size_t max_output_bytes) const override {
    if (compressed.size() > max_output_bytes) {
      return RpcError(RpcErrorCode::kResourceExhausted,
                      "Message exceeds maximum size");
    }
    return std::string(compressed);
  }
};

class GzipCodecImpl final : public CompressionCodec {
public:
  absl::string_view name() const override { return "gzip"; }
  RpcResult<std::string>
  Compress(absl::string_view uncompressed) const override {
    return ZlibCompress(uncompressed, 15 + 16, "gzip");
  }
  RpcResult<std::string> Decompress(absl::string_view compressed,
                                    size_t max_output_bytes) const override {
    return ZlibDecompressBounded(compressed, 15 + 16, max_output_bytes, "gzip");
  }
};

class DeflateCodecImpl final : public CompressionCodec {
public:
  absl::string_view name() const override { return "deflate"; }
  RpcResult<std::string>
  Compress(absl::string_view uncompressed) const override {
    return ZlibCompress(uncompressed, 15, "deflate");
  }
  RpcResult<std::string> Decompress(absl::string_view compressed,
                                    size_t max_output_bytes) const override {
    // Support both zlib-wrapped deflate (`windowBits = 15`) and raw RFC 1951
    // deflate (`windowBits = -15`).
    RpcResult<std::string> res =
        ZlibDecompressBounded(compressed, 15, max_output_bytes, "deflate");
    if (!res.ok() && res.error().code() != RpcErrorCode::kResourceExhausted) {
      RpcResult<std::string> raw_res =
          ZlibDecompressBounded(compressed, -15, max_output_bytes, "deflate");
      if (raw_res.ok() ||
          raw_res.error().code() == RpcErrorCode::kResourceExhausted) {
        return raw_res;
      }
    }
    return res;
  }
};

class LambdaCodecImpl final : public CompressionCodec {
public:
  LambdaCodecImpl(
      std::string name,
      std::function<RpcResult<std::string>(absl::string_view)> compress_fn,
      std::function<RpcResult<std::string>(absl::string_view, size_t)>
          decompress_fn)
      : name_(absl::AsciiStrToLower(absl::StripAsciiWhitespace(name))),
        compress_fn_(std::move(compress_fn)),
        decompress_fn_(std::move(decompress_fn)) {}

  absl::string_view name() const override { return name_; }

  RpcResult<std::string>
  Compress(absl::string_view uncompressed) const override {
    return compress_fn_(uncompressed);
  }

  RpcResult<std::string> Decompress(absl::string_view compressed,
                                    size_t max_output_bytes) const override {
    RpcResult<std::string> res = decompress_fn_(compressed, max_output_bytes);
    if (res.ok() && res.value().size() > max_output_bytes) {
      return RpcError(RpcErrorCode::kResourceExhausted,
                      absl::StrCat("Decompressed '", name_,
                                   "' message exceeds maximum size (",
                                   max_output_bytes, " bytes)"));
    }
    return res;
  }

private:
  std::string name_;
  std::function<RpcResult<std::string>(absl::string_view)> compress_fn_;
  std::function<RpcResult<std::string>(absl::string_view, size_t)>
      decompress_fn_;
};

std::string BuildRawFrame(uint8_t flags, absl::string_view payload) {
  std::string frame;
  frame.reserve(5 + payload.size());
  frame.push_back(static_cast<char>(flags));
  AppendU32Be(static_cast<uint32_t>(payload.size()), frame);
  frame.append(payload.data(), payload.size());
  return frame;
}

} // namespace

std::shared_ptr<CompressionCodec> MakeCompressionCodec(
    std::string name,
    std::function<RpcResult<std::string>(absl::string_view)> compress_fn,
    std::function<RpcResult<std::string>(absl::string_view, size_t)>
        decompress_fn) {
  return std::make_shared<LambdaCodecImpl>(
      std::move(name), std::move(compress_fn), std::move(decompress_fn));
}

std::shared_ptr<CompressionCodec> IdentityCompressionCodec() {
  static const auto *const kCodec = new std::shared_ptr<CompressionCodec>(
      std::make_shared<IdentityCodecImpl>());
  return *kCodec;
}

std::shared_ptr<CompressionCodec> GzipCompressionCodec() {
  static const auto *const kCodec =
      new std::shared_ptr<CompressionCodec>(std::make_shared<GzipCodecImpl>());
  return *kCodec;
}

std::shared_ptr<CompressionCodec> DeflateCompressionCodec() {
  static const auto *const kCodec = new std::shared_ptr<CompressionCodec>(
      std::make_shared<DeflateCodecImpl>());
  return *kCodec;
}

RpcResult<std::string>
EncodeEnvelopeFrame(absl::string_view uncompressed_payload,
                    const CompressionCodec *codec, size_t compression_min_bytes,
                    size_t max_send_message_bytes) {
  if (uncompressed_payload.size() > max_send_message_bytes) {
    return RpcError(RpcErrorCode::kResourceExhausted,
                    absl::StrCat("Outbound message size (",
                                 uncompressed_payload.size(),
                                 " bytes) exceeds maximum (",
                                 max_send_message_bytes, " bytes)"));
  }
  uint8_t flags = 0;
  if (codec != nullptr && codec->name() != "identity" &&
      uncompressed_payload.size() >= compression_min_bytes) {
    RpcResult<std::string> compressed = codec->Compress(uncompressed_payload);
    if (!compressed.ok()) {
      return std::move(compressed).error();
    }
    flags |= kFrameFlagCompressed;
    return BuildRawFrame(flags, compressed.value());
  }
  return BuildRawFrame(flags, uncompressed_payload);
}

RpcResult<std::string> EncodeEndStreamFrame(const EndStreamEnvelope &envelope,
                                            const CompressionCodec *codec,
                                            size_t compression_min_bytes,
                                            size_t max_send_message_bytes) {
  std::string json = "{\"code\":";
  const int wire_code =
      envelope.error_code.has_value()
          ? skir::service::RpcErrorCodeToWireNumber(*envelope.error_code)
          : 0;
  absl::StrAppend(&json, wire_code);

  if (!envelope.message.empty()) {
    json += ",\"message\":";
    EscapeJsonStr(envelope.message, json);
  }
  if (!envelope.details.empty()) {
    json += ",\"details\":";
    EscapeJsonStr(skir::service::EncodeErrorDetailsBase64(envelope.details),
                  json);
  }
  if (!envelope.trailers.Empty()) {
    json += ",\"trailers\":{";
    bool first_key = true;
    for (const auto &[k, vals] : envelope.trailers.map()) {
      if (vals.empty()) {
        continue;
      }
      if (!first_key) {
        json.push_back(',');
      }
      first_key = false;
      EscapeJsonStr(k, json);
      json += ":[";
      for (size_t i = 0; i < vals.size(); ++i) {
        if (i > 0) {
          json.push_back(',');
        }
        EscapeJsonStr(vals[i], json);
      }
      json.push_back(']');
    }
    json.push_back('}');
  }
  json.push_back('}');

  if (json.size() > max_send_message_bytes) {
    return RpcError(RpcErrorCode::kResourceExhausted,
                    absl::StrCat("End-of-stream frame (", json.size(),
                                 " bytes) exceeds maximum (",
                                 max_send_message_bytes, " bytes)"));
  }

  uint8_t flags = kFrameFlagEndStream;
  if (codec != nullptr && codec->name() != "identity" &&
      json.size() >= compression_min_bytes) {
    RpcResult<std::string> compressed = codec->Compress(json);
    if (!compressed.ok()) {
      return std::move(compressed).error();
    }
    flags |= kFrameFlagCompressed;
    return BuildRawFrame(flags, compressed.value());
  }
  return BuildRawFrame(flags, json);
}

FrameDecoder::FrameDecoder(size_t max_receive_message_bytes,
                           std::shared_ptr<const CompressionCodec> codec)
    : max_receive_message_bytes_(max_receive_message_bytes),
      codec_(codec ? std::move(codec) : IdentityCompressionCodec()) {}

RpcResult<std::vector<DecodedFrame>>
FrameDecoder::Push(absl::string_view chunk) {
  std::vector<DecodedFrame> frames;
  if (chunk.empty()) {
    return frames;
  }
  buffer_.append(chunk.data(), chunk.size());

  while (buffer_.size() - read_offset_ >= 5) {
    if (end_stream_received_) {
      return RpcError(
          RpcErrorCode::kInternal,
          "Received trailing frame after SkirRPC end-of-stream frame");
    }

    const auto *hdr =
        reinterpret_cast<const uint8_t *>(buffer_.data() + read_offset_);
    const uint8_t flags = hdr[0];
    const uint32_t payload_len = ReadU32Be(hdr + 1);

    if ((flags & ~(kFrameFlagCompressed | kFrameFlagEndStream)) != 0) {
      return RpcError(RpcErrorCode::kInternal,
                      absl::StrCat("Unsupported SkirRPC frame flags: 0x",
                                   absl::Hex(flags, absl::kZeroPad2)));
    }

    const bool is_compressed = (flags & kFrameFlagCompressed) != 0;
    const size_t wire_cap =
        is_compressed ? std::max<size_t>(max_receive_message_bytes_ + 4096,
                                         max_receive_message_bytes_ * 2)
                      : max_receive_message_bytes_;
    if (payload_len > wire_cap) {
      return RpcError(RpcErrorCode::kResourceExhausted,
                      absl::StrCat("Inbound frame size (", payload_len,
                                   " bytes) exceeds maximum (",
                                   max_receive_message_bytes_, " bytes)"));
    }

    if (buffer_.size() - read_offset_ < 5 + static_cast<size_t>(payload_len)) {
      break;
    }

    const absl::string_view wire_payload(buffer_.data() + read_offset_ + 5,
                                         payload_len);
    read_offset_ += 5 + static_cast<size_t>(payload_len);

    std::string uncompressed;
    if (is_compressed) {
      if (!codec_ || codec_->name() == "identity") {
        return RpcError(RpcErrorCode::kInternal,
                        "Received compressed frame without a negotiated "
                        "skir-encoding header");
      }
      RpcResult<std::string> decomp =
          codec_->Decompress(wire_payload, max_receive_message_bytes_);
      if (!decomp.ok()) {
        return std::move(decomp).error();
      }
      uncompressed = std::move(decomp).value();
    } else {
      uncompressed.assign(wire_payload.data(), wire_payload.size());
    }

    DecodedFrame decoded;
    if ((flags & kFrameFlagEndStream) != 0) {
      end_stream_received_ = true;
      RpcResult<EndStreamEnvelope> env =
          internal::DecodeEndStreamPayload(uncompressed);
      if (!env.ok()) {
        return std::move(env).error();
      }
      decoded.is_end_stream = true;
      decoded.end_stream = std::move(env).value();
    } else {
      decoded.is_end_stream = false;
      decoded.payload = std::move(uncompressed);
    }
    frames.push_back(std::move(decoded));
  }

  if (read_offset_ > 0 &&
      (read_offset_ == buffer_.size() || read_offset_ >= 65536)) {
    buffer_.erase(0, read_offset_);
    read_offset_ = 0;
  }

  return frames;
}

RpcResult<void> FrameDecoder::Finish() const {
  const size_t rem = buffer_.size() - read_offset_;
  if (rem > 0) {
    return RpcError(RpcErrorCode::kDataLoss,
                    absl::StrCat("Truncated SkirRPC frame at end of stream (",
                                 rem, " trailing bytes)"));
  }
  return RpcResult<void>::Ok();
}

absl::string_view ServingStatusToString(ServingStatus status) {
  switch (status) {
  case ServingStatus::kServing:
    return "SERVING";
  case ServingStatus::kNotServing:
    return "NOT_SERVING";
  case ServingStatus::kUnknown:
    return "UNKNOWN";
  case ServingStatus::kServiceUnknown:
    return "SERVICE_UNKNOWN";
  }
  return "UNKNOWN";
}

absl::optional<ServingStatus> ParseServingStatus(absl::string_view raw) {
  const std::string upper =
      absl::AsciiStrToUpper(absl::StripAsciiWhitespace(raw));
  if (upper == "SERVING") {
    return ServingStatus::kServing;
  }
  if (upper == "NOT_SERVING") {
    return ServingStatus::kNotServing;
  }
  if (upper == "UNKNOWN") {
    return ServingStatus::kUnknown;
  }
  if (upper == "SERVICE_UNKNOWN") {
    return ServingStatus::kServiceUnknown;
  }
  return absl::nullopt;
}

namespace internal {

CompressionRegistry::CompressionRegistry(
    const std::vector<std::shared_ptr<CompressionCodec>> &custom_codecs) {
  Register(IdentityCompressionCodec());
  Register(GzipCompressionCodec());
  Register(DeflateCompressionCodec());
  for (const auto &c : custom_codecs) {
    if (c) {
      Register(c);
    }
  }
}

void CompressionRegistry::Register(std::shared_ptr<CompressionCodec> codec) {
  if (!codec) {
    return;
  }
  const std::string key =
      absl::AsciiStrToLower(absl::StripAsciiWhitespace(codec->name()));
  if (key.empty()) {
    return;
  }
  if (by_name_.find(key) == by_name_.end()) {
    order_.push_back(key);
  }
  by_name_[key] = std::move(codec);
}

std::shared_ptr<const CompressionCodec>
CompressionRegistry::Get(absl::string_view name) const {
  const std::string key =
      absl::AsciiStrToLower(absl::StripAsciiWhitespace(name));
  if (key.empty() || key == "identity") {
    return IdentityCompressionCodec();
  }
  const auto it = by_name_.find(key);
  return it != by_name_.end() ? it->second : nullptr;
}

std::string CompressionRegistry::AcceptEncodingHeaderValue() const {
  std::vector<std::string> names;
  for (const std::string &k : order_) {
    if (k != "identity") {
      names.push_back(k);
    }
  }
  names.push_back("identity");
  return absl::StrJoin(names, ", ");
}

std::shared_ptr<const CompressionCodec>
CompressionRegistry::Negotiate(absl::string_view accept_encoding_header,
                               absl::string_view preferred_name) const {
  const std::string pref =
      absl::AsciiStrToLower(absl::StripAsciiWhitespace(preferred_name));
  if (pref == "identity") {
    return IdentityCompressionCodec();
  }

  std::vector<std::string> accepted;
  for (absl::string_view part : absl::StrSplit(accept_encoding_header, ',')) {
    const size_t semi = part.find(';');
    if (semi != absl::string_view::npos) {
      part = part.substr(0, semi);
    }
    const std::string token =
        absl::AsciiStrToLower(absl::StripAsciiWhitespace(part));
    if (!token.empty()) {
      accepted.push_back(token);
    }
  }

  if (!pref.empty()) {
    const auto preferred_codec = Get(pref);
    if (preferred_codec &&
        (accepted.empty() ||
         std::find(accepted.begin(), accepted.end(), pref) != accepted.end())) {
      return preferred_codec;
    }
    return IdentityCompressionCodec();
  }

  for (const std::string &acc : accepted) {
    if (acc != "identity") {
      const auto c = Get(acc);
      if (c) {
        return c;
      }
    }
  }
  return IdentityCompressionCodec();
}

bool IsFramedContentType(absl::string_view content_type,
                         PayloadFormat *out_format) {
  if (out_format != nullptr) {
    *out_format = PayloadFormat::kBinary;
  }
  if (content_type.empty()) {
    return false;
  }
  const std::vector<absl::string_view> parts =
      absl::StrSplit(content_type, ';');
  const std::string media =
      absl::AsciiStrToLower(absl::StripAsciiWhitespace(parts[0]));
  if (media != kContentTypeSkir) {
    return false;
  }
  if (out_format != nullptr) {
    for (size_t i = 1; i < parts.size(); ++i) {
      const std::string param =
          absl::AsciiStrToLower(absl::StripAsciiWhitespace(parts[i]));
      if (param == "format=json") {
        *out_format = PayloadFormat::kJson;
      }
    }
  }
  return true;
}

std::string NormalizeBasePath(absl::string_view raw) {
  absl::string_view trimmed = absl::StripAsciiWhitespace(raw);
  if (trimmed.empty() || trimmed == "/") {
    return "/";
  }
  std::string out = absl::StartsWith(trimmed, "/") ? std::string(trimmed)
                                                   : absl::StrCat("/", trimmed);
  while (out.size() > 1 && out.back() == '/') {
    out.pop_back();
  }
  return out;
}

std::string EncodeStatusMessage(absl::string_view message) {
  static constexpr char kHex[] = "0123456789ABCDEF";
  std::string out;
  out.reserve(message.size() + 8);
  for (unsigned char ch : message) {
    if ((ch >= 0x20 && ch <= 0x24) || (ch >= 0x26 && ch <= 0x7E)) {
      out.push_back(static_cast<char>(ch));
    } else {
      out.push_back('%');
      out.push_back(kHex[(ch >> 4) & 0x0F]);
      out.push_back(kHex[ch & 0x0F]);
    }
  }
  return out;
}

std::string DecodeStatusMessage(absl::string_view encoded) {
  if (encoded.empty()) {
    return "";
  }
  return skir::service::DecodeUrlQueryString(encoded).value_or(
      std::string(encoded));
}

RpcResult<EndStreamEnvelope> DecodeEndStreamPayload(absl::string_view payload) {
  skir_internal::JsonTokenizer tokenizer(payload.begin(), payload.end(),
                                         UnrecognizedValuesPolicy::kDrop);
  if (tokenizer.Next() != skir_internal::JsonTokenType::kLeftCurlyBracket) {
    return RpcError(RpcErrorCode::kInternal,
                    "Malformed SkirRPC end-of-stream frame payload");
  }

  EndStreamEnvelope env;
  bool has_code = false;
  bool is_ok = false;
  std::string status_field;
  std::string raw_code_str;

  skir_internal::JsonObjectReader obj(&tokenizer);
  while (obj.NextEntry()) {
    const std::string &field = obj.name();
    const auto tok = tokenizer.state().token_type;
    if (field == "code") {
      has_code = true;
      if (tok == skir_internal::JsonTokenType::kZero) {
        is_ok = true;
        tokenizer.Next();
      } else if (tok == skir_internal::JsonTokenType::kUnsignedInteger ||
                 tok == skir_internal::JsonTokenType::kSignedInteger) {
        const int num = tok == skir_internal::JsonTokenType::kUnsignedInteger
                            ? static_cast<int>(tokenizer.state().uint_value)
                            : static_cast<int>(tokenizer.state().int_value);
        tokenizer.Next();
        if (num == 0) {
          is_ok = true;
        } else {
          env.error_code =
              skir::service::RpcErrorCodeFromWireNumber(num).value_or(
                  RpcErrorCode::kUnknown);
        }
      } else if (tok == skir_internal::JsonTokenType::kString) {
        raw_code_str = absl::AsciiStrToLower(
            absl::StripAsciiWhitespace(tokenizer.state().string_value));
        tokenizer.Next();
        if (raw_code_str == "0" || raw_code_str == "ok") {
          is_ok = true;
        } else {
          env.error_code =
              ParseRpcErrorCode(raw_code_str).value_or(RpcErrorCode::kUnknown);
        }
      } else {
        skir_internal::SkipValue(tokenizer);
        env.error_code = RpcErrorCode::kUnknown;
      }
    } else if (field == "status") {
      if (tok == skir_internal::JsonTokenType::kString) {
        status_field = absl::AsciiStrToLower(tokenizer.state().string_value);
        tokenizer.Next();
      } else {
        skir_internal::SkipValue(tokenizer);
      }
    } else if (field == "message") {
      if (tok == skir_internal::JsonTokenType::kString) {
        env.message = tokenizer.state().string_value;
        tokenizer.Next();
      } else {
        skir_internal::SkipValue(tokenizer);
      }
    } else if (field == "details") {
      if (tok == skir_internal::JsonTokenType::kString) {
        const std::string b64 = tokenizer.state().string_value;
        tokenizer.Next();
        if (!b64.empty()) {
          auto unpacked = skir::service::DecodeErrorDetailsBase64(b64);
          if (!unpacked.has_value()) {
            return RpcError(RpcErrorCode::kInternal,
                            "Malformed base64 error details in EOS frame");
          }
          env.details = std::move(*unpacked);
        }
      } else if (tok == skir_internal::JsonTokenType::kLeftSquareBracket) {
        // Liberal fallback for `[{"type_id":"...","bytes":"<b64>"}]` format.
        skir_internal::JsonArrayReader arr(&tokenizer);
        while (arr.NextElement()) {
          if (tokenizer.state().token_type !=
              skir_internal::JsonTokenType::kLeftCurlyBracket) {
            skir_internal::SkipValue(tokenizer);
            continue;
          }
          std::string tid;
          std::string bytes_b64;
          skir_internal::JsonObjectReader item_obj(&tokenizer);
          while (item_obj.NextEntry()) {
            if (item_obj.name() == "type_id" &&
                tokenizer.state().token_type ==
                    skir_internal::JsonTokenType::kString) {
              tid = tokenizer.state().string_value;
              tokenizer.Next();
            } else if (item_obj.name() == "bytes" &&
                       tokenizer.state().token_type ==
                           skir_internal::JsonTokenType::kString) {
              bytes_b64 = tokenizer.state().string_value;
              tokenizer.Next();
            } else {
              skir_internal::SkipValue(tokenizer);
            }
          }
          std::string raw_bytes;
          if (!tid.empty() && absl::Base64Unescape(bytes_b64, &raw_bytes)) {
            env.details.push_back(
                PackedErrorDetail{std::move(tid), std::move(raw_bytes)});
          }
        }
      } else {
        skir_internal::SkipValue(tokenizer);
      }
    } else if (field == "trailers") {
      if (tok == skir_internal::JsonTokenType::kLeftCurlyBracket) {
        skir_internal::JsonObjectReader trl_obj(&tokenizer);
        while (trl_obj.NextEntry()) {
          const std::string key = trl_obj.name();
          if (tokenizer.state().token_type ==
              skir_internal::JsonTokenType::kLeftSquareBracket) {
            skir_internal::JsonArrayReader val_arr(&tokenizer);
            while (val_arr.NextElement()) {
              if (tokenizer.state().token_type ==
                  skir_internal::JsonTokenType::kString) {
                env.trailers.Insert(key, tokenizer.state().string_value);
                tokenizer.Next();
              } else {
                skir_internal::SkipValue(tokenizer);
              }
            }
          } else if (tokenizer.state().token_type ==
                     skir_internal::JsonTokenType::kString) {
            env.trailers.Insert(key, tokenizer.state().string_value);
            tokenizer.Next();
          } else {
            skir_internal::SkipValue(tokenizer);
          }
        }
      } else {
        skir_internal::SkipValue(tokenizer);
      }
    } else {
      skir_internal::SkipValue(tokenizer);
    }
  }

  if (!tokenizer.state().status.ok()) {
    return RpcError(
        RpcErrorCode::kInternal,
        absl::StrCat("Invalid JSON in SkirRPC end-of-stream frame: ",
                     tokenizer.state().status.message()));
  }

  if (!has_code) {
    if (status_field == "ok") {
      is_ok = true;
    } else {
      env.error_code = RpcErrorCode::kUnknown;
    }
  }
  if (is_ok) {
    env.error_code = absl::nullopt;
  } else if (!env.error_code.has_value()) {
    env.error_code = RpcErrorCode::kUnknown;
  }
  return env;
}

RpcResult<ParsedEndpoint> ParseEndpointUrl(absl::string_view url) {
  ParsedEndpoint ep;
  absl::string_view rest;
  if (absl::StartsWithIgnoreCase(url, "dns+https://")) {
    ep.is_dns_scheme = true;
    ep.is_secure = true;
    ep.port = 443;
    rest = url.substr(12);
    if (absl::StartsWith(rest, "/")) {
      rest = rest.substr(1);
    }
  } else if (absl::StartsWithIgnoreCase(url, "dnss://")) {
    ep.is_dns_scheme = true;
    ep.is_secure = true;
    ep.port = 443;
    rest = url.substr(7);
    if (absl::StartsWith(rest, "/")) {
      rest = rest.substr(1);
    }
  } else if (absl::StartsWithIgnoreCase(url, "dns://")) {
    ep.is_dns_scheme = true;
    ep.is_secure = false;
    ep.port = 80;
    rest = url.substr(6);
    if (absl::StartsWith(rest, "/")) {
      rest = rest.substr(1);
    }
  } else if (absl::StartsWithIgnoreCase(url, "https://")) {
    ep.is_secure = true;
    ep.port = 443;
    rest = url.substr(8);
  } else if (absl::StartsWithIgnoreCase(url, "http://")) {
    ep.is_secure = false;
    ep.port = 80;
    rest = url.substr(7);
  } else {
    return RpcError(
        RpcErrorCode::kInvalidArgument,
        absl::StrCat("Unsupported endpoint URL scheme: '", url, "'"));
  }

  if (rest.find('?') != absl::string_view::npos ||
      rest.find('#') != absl::string_view::npos) {
    return RpcError(RpcErrorCode::kInvalidArgument,
                    "Endpoint URL must not contain a query string or fragment");
  }

  const size_t slash = rest.find('/');
  const absl::string_view authority =
      (slash == absl::string_view::npos) ? rest : rest.substr(0, slash);
  if (authority.empty()) {
    return RpcError(RpcErrorCode::kInvalidArgument,
                    "Endpoint URL is missing host");
  }
  ep.base_path = (slash == absl::string_view::npos)
                     ? "/"
                     : NormalizeBasePath(rest.substr(slash));

  if (authority.front() == '[') {
    const size_t close_b = authority.find(']');
    if (close_b == absl::string_view::npos) {
      return RpcError(RpcErrorCode::kInvalidArgument,
                      "Malformed IPv6 host in endpoint URL");
    }
    ep.host = std::string(authority.substr(1, close_b - 1));
    if (close_b + 1 < authority.size()) {
      if (authority[close_b + 1] != ':' ||
          !absl::SimpleAtoi(authority.substr(close_b + 2), &ep.port) ||
          ep.port <= 0 || ep.port > 65535) {
        return RpcError(RpcErrorCode::kInvalidArgument,
                        "Invalid port in endpoint URL");
      }
    }
    ep.host_header = absl::StrCat("[", ep.host, "]:", ep.port);
    ep.origin_key = absl::StrCat(ep.is_secure ? "https://" : "http://", "[",
                                 ep.host, "]:", ep.port);
  } else {
    const size_t colon = authority.rfind(':');
    if (colon != absl::string_view::npos) {
      ep.host = std::string(authority.substr(0, colon));
      if (!absl::SimpleAtoi(authority.substr(colon + 1), &ep.port) ||
          ep.port <= 0 || ep.port > 65535) {
        return RpcError(RpcErrorCode::kInvalidArgument,
                        "Invalid port in endpoint URL");
      }
    } else {
      ep.host = std::string(authority);
    }
    if (ep.host.empty()) {
      return RpcError(RpcErrorCode::kInvalidArgument,
                      "Endpoint URL is missing host");
    }
    ep.host_header = absl::StrCat(ep.host, ":", ep.port);
    ep.origin_key = absl::StrCat(ep.is_secure ? "https://" : "http://", ep.host,
                                 ":", ep.port);
  }
  return ep;
}

Headers BuildCorsResponseHeaders(const CorsConfig &cors,
                                 absl::string_view request_origin,
                                 bool is_preflight) {
  Headers out;
  if (!cors.enabled || cors.allowed_origins.empty()) {
    return out;
  }
  const bool wildcard =
      std::find(cors.allowed_origins.begin(), cors.allowed_origins.end(),
                "*") != cors.allowed_origins.end();
  if (wildcard) {
    if (cors.allow_credentials && !request_origin.empty()) {
      out.Set("access-control-allow-origin", request_origin);
      out.Set("vary", "Origin");
    } else {
      out.Set("access-control-allow-origin", "*");
    }
  } else if (!request_origin.empty() &&
             std::find(cors.allowed_origins.begin(), cors.allowed_origins.end(),
                       request_origin) != cors.allowed_origins.end()) {
    out.Set("access-control-allow-origin", request_origin);
    out.Set("vary", "Origin");
  } else {
    return out;
  }

  if (cors.allow_credentials) {
    out.Set("access-control-allow-credentials", "true");
  }
  if (!cors.exposed_headers.empty()) {
    out.Set("access-control-expose-headers",
            absl::StrJoin(cors.exposed_headers, ", "));
  }
  if (is_preflight) {
    out.Set("access-control-allow-methods", "GET, POST, OPTIONS");
    if (!cors.allowed_headers.empty()) {
      out.Set("access-control-allow-headers",
              absl::StrJoin(cors.allowed_headers, ", "));
    }
    if (cors.max_age_seconds > 0) {
      out.Set("access-control-max-age", absl::StrCat(cors.max_age_seconds));
    }
  }
  return out;
}

} // namespace internal
} // namespace rpc
} // namespace skir
