import { expect } from "buckwheat";
import { describe, it } from "mocha";
import { ModuleSet } from "../module_set.js";
import * as CcGen from "./cc/index.js";
import * as CSharpGen from "./csharp/index.js";
import * as DartGen from "./dart/index.js";
import * as ElixirGen from "./elixir/index.js";
import * as FSharpGen from "./fsharp/index.js";
import * as GleamGen from "./gleam/index.js";
import * as GoGen from "./go/index.js";
import * as JavaGen from "./java/index.js";
import * as KotlinGen from "./kotlin/index.js";
import * as MoonbitGen from "./moonbit/index.js";
import * as OcamlGen from "./ocaml/index.js";
import * as PhpGen from "./php/index.js";
import * as PythonGen from "./python/index.js";
import * as RocGen from "./roc/index.js";
import * as RubyGen from "./ruby/index.js";
import * as RustGen from "./rust/index.js";
import * as ScalaGen from "./scala/index.js";
import * as SwiftGen from "./swift/index.js";
import * as TsGen from "./typescript/index.js";
import * as ZigGen from "./zig/index.js";

const STREAMING_SCHEMA = `
  /// Unary ping
  method Ping(string): string = 100;

  /// Server-streaming watch
  method Watch(string): stream int32 = 101;

  /// Client-streaming upload
  method Upload(stream int32): string = 102;

  /// Bidirectional chat
  method Chat(stream string): stream string = 103;
`;

function compileStreamingSchema(): ModuleSet {
  const moduleSet = ModuleSet.compile(
    new Map([["service.skir", STREAMING_SCHEMA]]),
    "no-cache",
    "strict",
  );
  expect(moduleSet.errors).toMatch([]);
  return moduleSet;
}

describe("streaming method codegen across all 20 languages", () => {
  const moduleSet = compileStreamingSchema();
  const baseInput = {
    modules: [...moduleSet.modules.values()].map((m) => m.result),
    recordMap: moduleSet.recordMap,
  };

  function generateAllText(
    generator: {
      generateCode(input: {
        modules: typeof baseInput.modules;
        recordMap: typeof baseInput.recordMap;
        config: unknown;
      }): { files: readonly { path: string; code: string }[] };
    },
    config: unknown = {},
  ): string {
    const out = generator.generateCode({ ...baseInput, config });
    return out.files.map((f) => f.code).join("\n");
  }

  function expectContains(code: string, needle: string): void {
    if (!code.includes(needle)) {
      throw new Error(
        `Expected generated code to contain:\n  ${needle}\n\nActual code:\n${code}`,
      );
    }
  }

  it("generates all 4 method descriptor types in Kotlin", () => {
    const code = generateAllText(KotlinGen.GENERATOR);
    expectContains(code, "val Ping: build.skir.service.Method<");
    expectContains(
      code,
      "val Watch: build.skir.service.ResponseStreamingMethod<",
    );
    expectContains(
      code,
      "val Upload: build.skir.service.RequestStreamingMethod<",
    );
    expectContains(code, "val Chat: build.skir.service.BidiStreamingMethod<");
  });

  it("generates all 4 method descriptor types in Java", () => {
    const code = generateAllText(JavaGen.GENERATOR);
    expectContains(
      code,
      "build.skir.service.Method<java.lang.String, java.lang.String> PING",
    );
    expectContains(
      code,
      "build.skir.service.ResponseStreamingMethod<java.lang.String, java.lang.Integer> WATCH",
    );
    expectContains(
      code,
      "build.skir.service.RequestStreamingMethod<java.lang.Integer, java.lang.String> UPLOAD",
    );
    expectContains(
      code,
      "build.skir.service.BidiStreamingMethod<java.lang.String, java.lang.String> CHAT",
    );
  });

  it("generates all 4 method descriptor types in Scala", () => {
    const code = generateAllText(ScalaGen.GENERATOR);
    expectContains(code, "lazy val Ping: _root_.build.skir.service.Method[");
    expectContains(
      code,
      "lazy val Watch: _root_.build.skir.service.ResponseStreamingMethod[",
    );
    expectContains(
      code,
      "lazy val Upload: _root_.build.skir.service.RequestStreamingMethod[",
    );
    expectContains(
      code,
      "lazy val Chat: _root_.build.skir.service.BidiStreamingMethod[",
    );
  });

  it("generates all 4 method descriptor types in C#", () => {
    const code = generateAllText(CSharpGen.GENERATOR);
    expectContains(code, "global::SkirClient.Method<string, string> Ping");
    expectContains(
      code,
      "global::SkirClient.ResponseStreamingMethod<string, int> Watch",
    );
    expectContains(
      code,
      "global::SkirClient.RequestStreamingMethod<int, string> Upload",
    );
    expectContains(
      code,
      "global::SkirClient.BidiStreamingMethod<string, string> Chat",
    );
  });

  it("generates all 4 method descriptor types in F#", () => {
    const code = generateAllText(FSharpGen.GENERATOR);
    expectContains(code, "let Ping : global.SkirClient.Method<string, string>");
    expectContains(
      code,
      "let Watch : global.SkirClient.ResponseStreamingMethod<string, int>",
    );
    expectContains(
      code,
      "let Upload : global.SkirClient.RequestStreamingMethod<int, string>",
    );
    expectContains(
      code,
      "let Chat : global.SkirClient.BidiStreamingMethod<string, string>",
    );
  });

  it("generates streaming cardinality traits on method tags in C++", () => {
    const code = generateAllText(CcGen.GENERATOR);
    expectContains(code, "struct Ping {");
    expectContains(code, "struct Watch {");
    expectContains(code, "static constexpr bool kRequestStream = false;");
    expectContains(code, "static constexpr bool kResponseStream = true;");
    expectContains(code, "struct Upload {");
    expectContains(code, "static constexpr bool kRequestStream = true;");
    expectContains(code, "static constexpr bool kResponseStream = false;");
    expectContains(code, "struct Chat {");
  });

  it("generates all 4 method descriptor types in Rust", () => {
    const code = generateAllText(RustGen.GENERATOR);
    expectContains(
      code,
      "pub fn ping_method() -> &'static crate::skir_client::Method<String, String>",
    );
    expectContains(
      code,
      "pub fn watch_method() -> &'static crate::skir_client::ResponseStreamingMethod<String, i32>",
    );
    expectContains(
      code,
      "pub fn upload_method() -> &'static crate::skir_client::RequestStreamingMethod<i32, String>",
    );
    expectContains(
      code,
      "pub fn chat_method() -> &'static crate::skir_client::BidiStreamingMethod<String, String>",
    );
  });

  it("generates all 4 method descriptor types in Go", () => {
    const code = generateAllText(GoGen.GENERATOR, { goModuleName: "example" });
    expectContains(code, "func Ping() skir_client.Method[string, string]");
    expectContains(code, "return skir_client.NewMethod(");
    expectContains(
      code,
      "func Watch() skir_client.ResponseStreamingMethod[string, int32]",
    );
    expectContains(code, "return skir_client.NewResponseStreamingMethod(");
    expectContains(
      code,
      "func Upload() skir_client.RequestStreamingMethod[int32, string]",
    );
    expectContains(code, "return skir_client.NewRequestStreamingMethod(");
    expectContains(
      code,
      "func Chat() skir_client.BidiStreamingMethod[string, string]",
    );
    expectContains(code, "return skir_client.NewBidiStreamingMethod(");
  });

  it("generates all 4 method descriptor types in Swift", () => {
    const code = generateAllText(SwiftGen.GENERATOR, { public: false });
    expectContains(
      code,
      "static let Ping = SkirClient.Method<String, String>(",
    );
    expectContains(
      code,
      "static let Watch = SkirClient.ResponseStreamingMethod<String, Int32>(",
    );
    expectContains(
      code,
      "static let Upload = SkirClient.RequestStreamingMethod<Int32, String>(",
    );
    expectContains(
      code,
      "static let Chat = SkirClient.BidiStreamingMethod<String, String>(",
    );
  });

  it("generates all 4 method descriptor types in Zig", () => {
    const code = generateAllText(ZigGen.GENERATOR);
    expectContains(
      code,
      "pub fn ping_method() _skir_client.Method([]const u8, []const u8)",
    );
    expectContains(
      code,
      "pub fn watch_method() _skir_client.ResponseStreamingMethod([]const u8, i32)",
    );
    expectContains(
      code,
      "pub fn upload_method() _skir_client.RequestStreamingMethod(i32, []const u8)",
    );
    expectContains(
      code,
      "pub fn chat_method() _skir_client.BidiStreamingMethod([]const u8, []const u8)",
    );
  });

  it("generates all 4 method descriptor types in Dart", () => {
    const code = generateAllText(DartGen.GENERATOR);
    expectContains(code, "_skir.Method(");
    expectContains(code, "_skir.ResponseStreamingMethod(");
    expectContains(code, "_skir.RequestStreamingMethod(");
    expectContains(code, "_skir.BidiStreamingMethod(");
  });

  it("generates all 4 method descriptor types in Elixir", () => {
    const code = generateAllText(ElixirGen.GENERATOR);
    expectContains(code, "def ping_method(), do: %Skir.Method{");
    expectContains(
      code,
      "def watch_method(), do: %Skir.ResponseStreamingMethod{",
    );
    expectContains(
      code,
      "def upload_method(), do: %Skir.RequestStreamingMethod{",
    );
    expectContains(code, "def chat_method(), do: %Skir.BidiStreamingMethod{");
    expectContains(code, "@spec methods() :: [Skir.AnyMethod.t()]");
    // Unary helper generated for Ping, but not for streaming methods
    expectContains(code, "def add_ping(");
    expect(code.includes("def add_watch(")).toBe(false);
  });

  it("generates all 4 method descriptor types in Gleam", () => {
    const code = generateAllText(GleamGen.GENERATOR);
    expectContains(
      code,
      "pub fn ping_method() -> method_.Method(String, String)",
    );
    expectContains(
      code,
      "pub fn watch_method() -> method_.ResponseStreamingMethod(String, Int)",
    );
    expectContains(
      code,
      "pub fn upload_method() -> method_.RequestStreamingMethod(Int, String)",
    );
    expectContains(
      code,
      "pub fn chat_method() -> method_.BidiStreamingMethod(String, String)",
    );
  });

  it("generates all 4 method descriptor types in MoonBit", () => {
    const code = generateAllText(MoonbitGen.GENERATOR, {
      moonModuleName: "example/test",
    });
    expectContains(
      code,
      "pub let ping_method : @client.Method[String, String] =",
    );
    expectContains(
      code,
      "pub let watch_method : @client.ResponseStreamingMethod[String, Int] =",
    );
    expectContains(
      code,
      "pub let upload_method : @client.RequestStreamingMethod[Int, String] =",
    );
    expectContains(
      code,
      "pub let chat_method : @client.BidiStreamingMethod[String, String] =",
    );
  });

  it("generates all 4 method descriptor types in OCaml", () => {
    const code = generateAllText(OcamlGen.GENERATOR);
    expectContains(code, "let ping_method : (string, string) Skir_.Method.t =");
    expectContains(
      code,
      "let watch_method : (string, int32) Skir_.Response_streaming_method.t =",
    );
    expectContains(
      code,
      "let upload_method : (int32, string) Skir_.Request_streaming_method.t =",
    );
    expectContains(
      code,
      "let chat_method : (string, string) Skir_.Bidi_streaming_method.t =",
    );
  });

  it("generates all 4 method descriptor types in PHP", () => {
    const code = generateAllText(PhpGen.GENERATOR);
    expectContains(code, "public static function ping(): \\SkirClient\\Method");
    expectContains(
      code,
      "public static function watch(): \\SkirClient\\ResponseStreamingMethod",
    );
    expectContains(
      code,
      "public static function upload(): \\SkirClient\\RequestStreamingMethod",
    );
    expectContains(
      code,
      "public static function chat(): \\SkirClient\\BidiStreamingMethod",
    );
  });

  it("generates all 4 method descriptor types in Roc", () => {
    const code = generateAllText(RocGen.GENERATOR);
    expectContains(code, "ping : Skir.Method(Str, Str)");
    expectContains(code, "watch : Skir.ResponseStreamingMethod(Str, I32)");
    expectContains(code, "upload : Skir.RequestStreamingMethod(I32, Str)");
    expectContains(code, "chat : Skir.BidiStreamingMethod(Str, Str)");
  });

  it("generates all 4 method descriptor types in Ruby", () => {
    const code = generateAllText(RubyGen.GENERATOR);
    expectContains(code, "Skir::Method[String, String]");
    expectContains(code, "Skir::ResponseStreamingMethod[String, Integer]");
    expectContains(code, "Skir::RequestStreamingMethod[Integer, String]");
    expectContains(code, "Skir::BidiStreamingMethod[String, String]");
    expectContains(code, "request_stream: true,");
    expectContains(code, "response_stream: true,");
  });

  it("generates all 4 method descriptor types in TypeScript & Python", () => {
    const tsCode = generateAllText(TsGen.GENERATOR, {
      importPathExtension: ".js",
    });
    expectContains(tsCode, "$.Method<");
    expectContains(tsCode, "$.ResponseStreamingMethod<");
    expectContains(tsCode, "$.RequestStreamingMethod<");
    expectContains(tsCode, "$.BidiStreamingMethod<");

    const pyCode = generateAllText(PythonGen.GENERATOR);
    expectContains(pyCode, "skir.Method[");
    expectContains(pyCode, "skir.ResponseStreamingMethod[");
    expectContains(pyCode, "skir.RequestStreamingMethod[");
    expectContains(pyCode, "skir.BidiStreamingMethod[");
  });
});
