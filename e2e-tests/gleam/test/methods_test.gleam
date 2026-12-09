import gleam/option.{type Option}
import gleeunit/should
import skir_client/method
import skirout/enums
import skirout/methods
import skirout/structs

// =============================================================================
// my_procedure_method
// =============================================================================

pub fn my_procedure_method_name_test() {
  methods.my_procedure_method().name
  |> should.equal("MyProcedure")
}

pub fn my_procedure_method_number_test() {
  methods.my_procedure_method().number
  |> should.equal(674_706_602)
}

pub fn my_procedure_method_doc_test() {
  methods.my_procedure_method().doc
  |> should.equal("My procedure")
}

// =============================================================================
// with_explicit_number_method
// =============================================================================

pub fn with_explicit_number_method_name_test() {
  methods.with_explicit_number_method().name
  |> should.equal("WithExplicitNumber")
}

pub fn with_explicit_number_method_number_test() {
  methods.with_explicit_number_method().number
  |> should.equal(3)
}

// =============================================================================
// true_method
// =============================================================================

pub fn true_method_name_test() {
  methods.true_method().name
  |> should.equal("True")
}

pub fn true_method_number_test() {
  methods.true_method().number
  |> should.equal(78_901)
}

pub fn streaming_method_variations_test() {
  let unary: method.Method(structs.Point, enums.JsonValue) =
    methods.my_procedure_method()
  let watch: method.ResponseStreamingMethod(String, structs.Point) =
    methods.watch_points_method()
  let upload: method.RequestStreamingMethod(structs.Point, enums.JsonValue) =
    methods.upload_points_method()
  let transform: method.BidiStreamingMethod(
    structs.Point,
    Option(enums.JsonValue),
  ) = methods.transform_points_method()

  unary.number |> should.equal(674_706_602)
  watch.number |> should.equal(78_902)
  upload.number |> should.equal(78_903)
  transform.number |> should.equal(78_904)
}
