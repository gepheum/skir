pub mod goldens_test;
pub use ::skir_client;
#[rustfmt::skip]
pub mod skirout;
pub mod symbols_check;
mod symbols_test;

#[cfg(test)]
mod streaming_method_tests {
    use crate::skirout::base::enums::JsonValue;
    use crate::skirout::base::methods;
    use crate::skirout::base::structs::Point;
    use skir_client::{
        BidiStreamingMethod, Method, RequestStreamingMethod, ResponseStreamingMethod,
    };

    #[test]
    fn test_generated_method_variations() {
        let unary: &'static Method<Point, JsonValue> = methods::my_procedure_method();
        let watch: &'static ResponseStreamingMethod<String, Point> = methods::watch_points_method();
        let upload: &'static RequestStreamingMethod<Point, JsonValue> =
            methods::upload_points_method();
        let transform: &'static BidiStreamingMethod<Point, Option<JsonValue>> =
            methods::transform_points_method();

        assert!(!unary.request_stream() && !unary.response_stream());
        assert!(!watch.request_stream() && watch.response_stream() && watch.number == 78902);
        assert!(upload.request_stream() && !upload.response_stream() && upload.number == 78903);
        assert!(
            transform.request_stream() && transform.response_stream() && transform.number == 78904
        );
    }
}
