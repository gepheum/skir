///|
pub let skir_content_type : String = "application/skir"

///|
pub let frame_flag_none : Byte = b'\x00'

///|
pub let frame_flag_compressed : Byte = b'\x01'

///|
pub let frame_flag_end_stream : Byte = b'\x02'

///|
pub let default_max_message_bytes : Int32 = 4 * 1024 * 1024

///|
pub let default_min_compression_bytes : Int32 = 256

///|
pub let default_keepalive_timeout_ms : Int32 = 5000

///|
pub let default_max_concurrent_streams : Int32 = 256

///|
pub let default_header_read_timeout_ms : Int32 = 30_000

///|
pub let default_idle_timeout_ms : Int32 = 60_000

///|
pub let default_max_header_bytes : Int32 = 65_536

///|
pub let default_studio_app_js_url : String = "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js"

///|
pub let header_skir_encoding : String = "skir-encoding"

///|
pub let header_skir_accept_encoding : String = "skir-accept-encoding"

///|
pub let header_skir_timeout : String = "skir-timeout"

///|
pub let header_skir_status : String = "skir-status"

///|
pub let header_skir_message : String = "skir-message"

///|
pub let header_skir_error_details_bin : String = "skir-error-details-bin"
