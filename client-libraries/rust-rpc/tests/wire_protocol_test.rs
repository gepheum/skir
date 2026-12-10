use std::sync::Arc;
use std::time::Duration;

use skir_client::{Headers, PackedErrorDetail, RpcError, RpcErrorCode, Serializer};
use skir_rpc::compression::{
    BrotliCodec, CompressionCodec, CompressionRegistry, DeflateCodec, GzipCodec, IdentityCodec,
};
use skir_rpc::framing::{
    deserialize_message, encode_end_stream_frame, encode_envelope_frame, is_framed_content_type,
    serialize_message, DecodedFrame, EndStreamEnvelope, FrameDecoder,
};
use skir_rpc::status::{
    decode_error_details_base64, decode_error_details_wire, encode_error_details_base64,
    encode_error_details_wire, RpcStatus,
};
use skir_rpc::timeout::{format_timeout_header, parse_timeout_header};

#[test]
fn framing_round_trip_and_byte_by_byte_chunk_splitting() {
    let gzip: Arc<dyn CompressionCodec> = Arc::new(GzipCodec);
    let msg1 = b"short";
    let msg2 = "repeated-payload-for-compression-".repeat(20).into_bytes();

    let f1 = encode_envelope_frame(msg1, gzip.as_ref(), 64, 4 * 1024 * 1024).unwrap();
    assert_eq!(
        f1[0], 0x00,
        "below min_compression_bytes should not compress"
    );

    let f2 = encode_envelope_frame(&msg2, gzip.as_ref(), 64, 4 * 1024 * 1024).unwrap();
    assert_eq!(f2[0], 0x01, "above min_compression_bytes should set 0x01");

    let mut trl = Headers::new();
    trl.append("x-trl", "one");
    trl.append("x-trl", "two");
    let end_env = EndStreamEnvelope {
        status: RpcStatus::Error(RpcErrorCode::PermissionDenied),
        message: Some("no access".to_owned()),
        details: vec![PackedErrorDetail {
            type_id: "primitive:string".to_owned(),
            payload: b"\"why\"".to_vec(),
        }],
        trailers: trl,
    };
    let f_end = encode_end_stream_frame(&end_env, gzip.as_ref(), 32, 4 * 1024 * 1024).unwrap();
    assert_eq!(
        f_end[0], 0x03,
        "compressed end-of-stream should be 0x01 | 0x02"
    );

    let mut combined = Vec::new();
    combined.extend_from_slice(&f1);
    combined.extend_from_slice(&f2);
    combined.extend_from_slice(&f_end);

    let mut decoder = FrameDecoder::new(4 * 1024 * 1024, gzip);
    let mut out = Vec::new();
    for b in &combined {
        out.extend(decoder.push(std::slice::from_ref(b)).unwrap());
    }
    decoder.finish().unwrap();
    assert!(decoder.has_received_end_stream());
    assert_eq!(out.len(), 3);
    assert_eq!(
        out[0],
        DecodedFrame::Message(bytes::Bytes::from_static(msg1))
    );
    assert_eq!(out[1], DecodedFrame::Message(bytes::Bytes::from(msg2)));
    assert_eq!(out[2], DecodedFrame::EndStream(end_env));
}

#[test]
fn framing_detects_truncated_eof_unknown_flags_and_size_limits() {
    let id: Arc<dyn CompressionCodec> = Arc::new(IdentityCodec);

    // 1. Truncated 3-byte header at EOF -> DataLoss
    let mut d1 = FrameDecoder::new(1024, Arc::clone(&id));
    assert!(d1.push(&[0x00, 0x00, 0x00]).unwrap().is_empty());
    assert_eq!(d1.finish().unwrap_err().code, RpcErrorCode::DataLoss);

    // 2. Truncated payload at EOF -> DataLoss
    let mut d2 = FrameDecoder::new(1024, Arc::clone(&id));
    assert!(d2.push(&[0x00, 0, 0, 0, 10, 1, 2, 3]).unwrap().is_empty());
    assert_eq!(d2.finish().unwrap_err().code, RpcErrorCode::DataLoss);

    // 3. Unknown flag bit -> Internal
    let mut d3 = FrameDecoder::new(1024, Arc::clone(&id));
    assert_eq!(
        d3.push(&[0x04, 0, 0, 0, 0]).unwrap_err().code,
        RpcErrorCode::Internal
    );

    // 4. Outbound size limit -> ResourceExhausted
    let err = encode_envelope_frame(&[0u8; 100], id.as_ref(), 256, 50).unwrap_err();
    assert_eq!(err.code, RpcErrorCode::ResourceExhausted);

    // 5. Inbound wire size limit -> ResourceExhausted before full payload arrives
    let mut d4 = FrameDecoder::new(64, Arc::clone(&id));
    assert_eq!(
        d4.push(&[0x00, 0, 0, 1, 0]).unwrap_err().code,
        RpcErrorCode::ResourceExhausted
    );

    // 6. Trailing frame after End-Of-Stream -> Internal
    let env = EndStreamEnvelope {
        status: RpcStatus::Ok,
        message: None,
        details: Vec::new(),
        trailers: Headers::new(),
    };
    let end_bytes = encode_end_stream_frame(&env, id.as_ref(), 256, 1024).unwrap();
    let mut with_trailing = end_bytes.to_vec();
    with_trailing.extend_from_slice(&[0x00, 0, 0, 0, 1, b'x']);
    let mut d5 = FrameDecoder::new(1024, id);
    assert_eq!(
        d5.push(&with_trailing).unwrap_err().code,
        RpcErrorCode::Internal
    );
}

#[test]
fn compression_codecs_and_zip_bomb_protection() {
    let codecs: Vec<Arc<dyn CompressionCodec>> = vec![
        Arc::new(GzipCodec),
        Arc::new(DeflateCodec),
        Arc::new(BrotliCodec),
    ];
    let big = vec![b'A'; 32 * 1024]; // 32 KiB highly compressible

    for codec in &codecs {
        let compressed = codec.compress(&big).unwrap();
        assert!(
            compressed.len() < 512,
            "{} should compress 32 KiB of 'A' below 512B",
            codec.name()
        );
        let decompressed = codec.decompress(&compressed, 64 * 1024).unwrap();
        assert_eq!(decompressed, big);

        // Decompression-bomb check: compressed < 512B, but uncompressed 32 KiB > 4 KiB cap!
        let bomb_err = codec.decompress(&compressed, 4 * 1024).unwrap_err();
        assert_eq!(bomb_err.code, RpcErrorCode::ResourceExhausted);
    }

    // Custom codec registry negotiation
    struct XorCodec;
    impl CompressionCodec for XorCodec {
        fn name(&self) -> &str {
            "xor-test"
        }
        fn compress(&self, data: &[u8]) -> Result<Vec<u8>, RpcError> {
            Ok(data.iter().map(|b| b ^ 0x5A).collect())
        }
        fn decompress(&self, data: &[u8], max: usize) -> Result<Vec<u8>, RpcError> {
            if data.len() > max {
                return Err(RpcError::new(RpcErrorCode::ResourceExhausted, "too big"));
            }
            Ok(data.iter().map(|b| b ^ 0x5A).collect())
        }
    }

    let reg = CompressionRegistry::new(&[Arc::new(XorCodec)]);
    assert!(reg.accept_encoding_header_value().contains("xor-test"));
    let negotiated = reg
        .negotiate("unknown-codec, xor-test;q=0.9, gzip")
        .unwrap();
    assert_eq!(negotiated.name(), "xor-test");
}

#[test]
fn format_agnostic_message_decoding_accepts_json_and_skir_binary() {
    let ser = Serializer::array(Serializer::string());
    let val = vec!["alpha".to_owned(), "beta".to_owned()];

    let skir_bin_bytes = serialize_message(&ser, &val);
    assert!(skir_bin_bytes.starts_with(b"skir"));
    assert_eq!(
        deserialize_message(&ser, &skir_bin_bytes, true).unwrap(),
        val
    );

    let json_bytes = ser
        .to_json(&val, skir_client::JsonFlavor::Dense)
        .into_bytes();
    assert!(!json_bytes.starts_with(b"skir"));
    assert_eq!(deserialize_message(&ser, &json_bytes, true).unwrap(), val);

    assert!(is_framed_content_type(Some("application/skir")));
    assert!(is_framed_content_type(Some(
        "Application/Skir; charset=utf-8"
    )));
    assert!(!is_framed_content_type(Some("application/json")));
    assert!(!is_framed_content_type(None));
}

#[test]
fn error_details_wire_and_base64_packing() {
    let details = vec![
        PackedErrorDetail {
            type_id: "record:errors.skir:QuotaFailure".to_owned(),
            payload: b"[100,\"user:42\"]".to_vec(),
        },
        PackedErrorDetail {
            type_id: "primitive:int32".to_owned(),
            payload: b"7".to_vec(),
        },
    ];
    let wire = encode_error_details_wire(&details);
    assert_eq!(decode_error_details_wire(&wire), details);

    let b64 = encode_error_details_base64(&details);
    assert_eq!(decode_error_details_base64(&b64).unwrap(), details);
    assert!(decode_error_details_base64("%%%not-base64%%%").is_err());
}

#[test]
fn timeout_header_formatting_and_parsing() {
    assert_eq!(
        parse_timeout_header("500n"),
        Some(Duration::from_nanos(500))
    );
    assert_eq!(
        parse_timeout_header("250u"),
        Some(Duration::from_micros(250))
    );
    assert_eq!(
        parse_timeout_header("1500m"),
        Some(Duration::from_millis(1500))
    );
    assert_eq!(parse_timeout_header("30S"), Some(Duration::from_secs(30)));
    assert_eq!(parse_timeout_header("2M"), Some(Duration::from_secs(120)));
    assert_eq!(parse_timeout_header("1H"), Some(Duration::from_secs(3600)));

    assert_eq!(parse_timeout_header(""), None);
    assert_eq!(parse_timeout_header("123456789m"), None); // > 8 digits
    assert_eq!(parse_timeout_header("10x"), None);

    let formatted = format_timeout_header(Duration::from_millis(2500));
    assert_eq!(formatted, "2500m");
    assert_eq!(
        parse_timeout_header(&formatted),
        Some(Duration::from_millis(2500))
    );
}
