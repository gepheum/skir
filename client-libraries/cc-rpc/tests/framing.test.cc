#include "skir_rpc.h"

#include <gtest/gtest.h>

#include <cstdint>
#include <string>
#include <vector>

namespace {

using ::skir::rpc::DecodedFrame;
using ::skir::rpc::DeflateCompressionCodec;
using ::skir::rpc::EncodeEndStreamFrame;
using ::skir::rpc::EncodeEnvelopeFrame;
using ::skir::rpc::EndStreamEnvelope;
using ::skir::rpc::FrameDecoder;
using ::skir::rpc::GzipCompressionCodec;
using ::skir::rpc::Headers;
using ::skir::rpc::IdentityCompressionCodec;
using ::skir::rpc::kFrameFlagCompressed;
using ::skir::rpc::kFrameFlagEndStream;
using ::skir::rpc::MakeCompressionCodec;
using ::skir::rpc::PackedErrorDetail;
using ::skir::rpc::RpcError;
using ::skir::rpc::RpcErrorCode;
using ::skir::rpc::RpcResult;

TEST(FramingTest, FiveByteEnvelopeAndSingleByteChunkSplits) {
  RpcResult<std::string> f1 = EncodeEnvelopeFrame("hello");
  RpcResult<std::string> f2 = EncodeEnvelopeFrame(std::string(512, 'A'));
  EndStreamEnvelope eos;
  eos.trailers.Insert("x-trl", "one");
  eos.trailers.Insert("x-trl", "two");
  RpcResult<std::string> f3 = EncodeEndStreamFrame(eos);

  ASSERT_TRUE(f1.ok());
  ASSERT_TRUE(f2.ok());
  ASSERT_TRUE(f3.ok());

  // Verify exact 5-byte big-endian prefix on f1 ("hello" -> 5 bytes).
  ASSERT_EQ(f1->size(), 10u);
  EXPECT_EQ(static_cast<uint8_t>((*f1)[0]), 0x00);
  EXPECT_EQ(static_cast<uint8_t>((*f1)[1]), 0x00);
  EXPECT_EQ(static_cast<uint8_t>((*f1)[2]), 0x00);
  EXPECT_EQ(static_cast<uint8_t>((*f1)[3]), 0x00);
  EXPECT_EQ(static_cast<uint8_t>((*f1)[4]), 0x05);

  const std::string combined = *f1 + *f2 + *f3;
  FrameDecoder decoder;
  std::vector<DecodedFrame> all;

  // Feed 1 byte at a time to stress arbitrary TCP/HTTP/2 chunk boundaries.
  for (char byte : combined) {
    RpcResult<std::vector<DecodedFrame>> pushed =
        decoder.Push(absl::string_view(&byte, 1));
    ASSERT_TRUE(pushed.ok()) << pushed.error();
    for (auto &df : pushed.value()) {
      all.push_back(std::move(df));
    }
  }
  ASSERT_TRUE(decoder.Finish().ok());
  EXPECT_TRUE(decoder.has_received_end_stream());

  ASSERT_EQ(all.size(), 3u);
  EXPECT_FALSE(all[0].is_end_stream);
  EXPECT_EQ(all[0].payload, "hello");
  EXPECT_FALSE(all[1].is_end_stream);
  EXPECT_EQ(all[1].payload, std::string(512, 'A'));
  EXPECT_TRUE(all[2].is_end_stream);
  EXPECT_TRUE(all[2].end_stream.ok());
  EXPECT_EQ(all[2].end_stream.trailers.Get("x-trl"),
            (std::vector<std::string>{"one", "two"}));
}

TEST(FramingTest, GzipDeflateAndCustomCodecRoundTrip) {
  const std::string large =
      absl::StrCat("skir-rpc-payload-", std::string(4096, 'Z'), "-tail-🚀");

  for (const auto &codec :
       {GzipCompressionCodec(), DeflateCompressionCodec()}) {
    RpcResult<std::string> encoded =
        EncodeEnvelopeFrame(large, codec.get(), /*compression_min_bytes=*/64);
    ASSERT_TRUE(encoded.ok()) << encoded.error();
    EXPECT_EQ(static_cast<uint8_t>((*encoded)[0]), kFrameFlagCompressed);
    EXPECT_LT(encoded->size(), large.size() / 4);

    FrameDecoder dec(/*max_receive_message_bytes=*/16384, codec);
    auto frames = dec.Push(*encoded);
    ASSERT_TRUE(frames.ok()) << frames.error();
    ASSERT_EQ(frames->size(), 1u);
    EXPECT_EQ((*frames)[0].payload, large);
  }

  // Custom XOR codec
  auto xor_codec = MakeCompressionCodec(
      "xor-test",
      [](absl::string_view in) -> RpcResult<std::string> {
        std::string out(in);
        for (char &c : out) {
          c = static_cast<char>(c ^ 0x5A);
        }
        return out;
      },
      [](absl::string_view in, size_t max_bytes) -> RpcResult<std::string> {
        if (in.size() > max_bytes) {
          return RpcError(RpcErrorCode::kResourceExhausted, "too big");
        }
        std::string out(in);
        for (char &c : out) {
          c = static_cast<char>(c ^ 0x5A);
        }
        return out;
      });

  RpcResult<std::string> custom_frame =
      EncodeEnvelopeFrame("custom-payload-data", xor_codec.get(), 4);
  ASSERT_TRUE(custom_frame.ok());
  EXPECT_EQ(static_cast<uint8_t>((*custom_frame)[0]), kFrameFlagCompressed);

  FrameDecoder custom_dec(1024, xor_codec);
  auto custom_out = custom_dec.Push(*custom_frame);
  ASSERT_TRUE(custom_out.ok());
  ASSERT_EQ(custom_out->size(), 1u);
  EXPECT_EQ((*custom_out)[0].payload, "custom-payload-data");
}

TEST(FramingTest, ZipBombAndSizeLimitsRejectedWithResourceExhausted) {
  // 256 KiB of zeros compresses to ~300 bytes in gzip/deflate!
  const std::string bomb_uncompressed(256 * 1024, '\0');

  for (const auto &codec :
       {GzipCompressionCodec(), DeflateCompressionCodec()}) {
    RpcResult<std::string> bomb_frame = EncodeEnvelopeFrame(
        bomb_uncompressed, codec.get(), /*compression_min_bytes=*/16,
        /*max_send_message_bytes=*/1024 * 1024);
    ASSERT_TRUE(bomb_frame.ok());
    ASSERT_LT(bomb_frame->size(), 2048u);

    // Receiver enforces max_receive_message_bytes = 4096 incrementally during
    // streaming inflate.
    FrameDecoder small_dec(/*max_receive_message_bytes=*/4096, codec);
    auto res = small_dec.Push(*bomb_frame);
    ASSERT_FALSE(res.ok());
    EXPECT_EQ(res.error().code(), RpcErrorCode::kResourceExhausted);
  }

  // Outbound max_send_message_bytes enforced prior to send.
  auto too_big_out = EncodeEnvelopeFrame(std::string(2048, 'X'),
                                         IdentityCompressionCodec().get(), 1024,
                                         /*max_send_message_bytes=*/1024);
  ASSERT_FALSE(too_big_out.ok());
  EXPECT_EQ(too_big_out.error().code(), RpcErrorCode::kResourceExhausted);
}

TEST(FramingTest, MalformedFlagsTruncatedEofAndPostEosRejected) {
  // Unknown flag bit 0x80 -> kInternal
  std::string bad_flags = "\x80\x00\x00\x00\x01X";
  bad_flags.resize(6);
  FrameDecoder dec1;
  auto r1 = dec1.Push(absl::string_view(bad_flags.data(), 6));
  ASSERT_FALSE(r1.ok());
  EXPECT_EQ(r1.error().code(), RpcErrorCode::kInternal);

  // Compressed flag without negotiated codec -> kInternal
  auto gz_frame = EncodeEnvelopeFrame(std::string(512, 'a'),
                                      GzipCompressionCodec().get(), 8);
  ASSERT_TRUE(gz_frame.ok());
  FrameDecoder identity_dec(4096, IdentityCompressionCodec());
  auto r2 = identity_dec.Push(*gz_frame);
  ASSERT_FALSE(r2.ok());
  EXPECT_EQ(r2.error().code(), RpcErrorCode::kInternal);

  // Truncated frame at EOF -> kDataLoss
  auto valid = EncodeEnvelopeFrame("abcdef");
  ASSERT_TRUE(valid.ok());
  FrameDecoder trunc_dec;
  ASSERT_TRUE(trunc_dec.Push(absl::string_view(valid->data(), 7)).ok());
  auto fin_res = trunc_dec.Finish();
  ASSERT_FALSE(fin_res.ok());
  EXPECT_EQ(fin_res.error().code(), RpcErrorCode::kDataLoss);

  // Trailing frame after 0x02 EOS -> kInternal
  EndStreamEnvelope eos;
  auto eos_frame = EncodeEndStreamFrame(eos);
  ASSERT_TRUE(eos_frame.ok());
  FrameDecoder post_eos_dec;
  ASSERT_TRUE(post_eos_dec.Push(*eos_frame + *valid).ok() == false);
}

TEST(FramingTest, EndStreamErrorCodesDetailsAndTrailersRoundTrip) {
  RpcError orig =
      RpcError(RpcErrorCode::kPermissionDenied, "denied: quotes \"\\")
          .WithDetail<std::string>("policy:admin_only")
          .WithDetail<int32_t>(403);

  EndStreamEnvelope env;
  env.error_code = orig.code();
  env.message = orig.message();
  env.details = orig.details();
  env.trailers = Headers{{"x-request-id", "req-99"}};

  auto encoded =
      EncodeEndStreamFrame(env, GzipCompressionCodec().get(), /*min=*/16);
  ASSERT_TRUE(encoded.ok());
  EXPECT_EQ(static_cast<uint8_t>((*encoded)[0]),
            kFrameFlagEndStream | kFrameFlagCompressed);

  FrameDecoder dec(65536, GzipCompressionCodec());
  auto frames = dec.Push(*encoded);
  ASSERT_TRUE(frames.ok()) << frames.error();
  ASSERT_EQ(frames->size(), 1u);
  ASSERT_TRUE((*frames)[0].is_end_stream);
  const EndStreamEnvelope &out = (*frames)[0].end_stream;
  ASSERT_FALSE(out.ok());
  EXPECT_EQ(*out.error_code, RpcErrorCode::kPermissionDenied);
  EXPECT_EQ(out.message, "denied: quotes \"\\");
  EXPECT_EQ(out.trailers.GetFirst("x-request-id"), "req-99");

  RpcError decoded_err = RpcError(*out.error_code, out.message, out.trailers)
                             .WithPackedDetails(out.details);
  EXPECT_EQ(decoded_err.GetDetail<std::string>(), "policy:admin_only");
  EXPECT_EQ(decoded_err.GetDetail<int32_t>(), 403);
}

} // namespace
