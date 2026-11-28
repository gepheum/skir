import { expect } from "buckwheat";
import { describe, it } from "node:test";
import { ModuleSet } from "../../module_set.js";
import { GENERATOR } from "./index.js";

describe("skir-rust-gen", () => {
  it("generates KeyedVecSpec and _kind enum for optional and nested keyed arrays", () => {
    const pathToCode = new Map<string, string>([
      [
        "test.skir",
        `
          enum Status {
            pending;
            active;
          }

          struct Item {
            id: int32;
            code: string;
            status: Status;
          }

          struct Container {
            opt_items: [Item|id]?;
            nested_items: [[Item|code]];
            opt_nested_enum_items: [[Item|status.kind]?]?;
          }
        `,
      ],
    ]);

    const moduleSet = ModuleSet.compile(pathToCode, "no-cache", "strict");
    expect(moduleSet.errors).toMatch([]);

    const modules = [...moduleSet.modules.values()].map((m) => m.result);
    const output = GENERATOR.generateCode({
      modules,
      recordMap: moduleSet.recordMap,
      config: {},
    });

    const testFile = output.files.find((f) => f.path.endsWith("test.rs"));
    expect(Boolean(testFile)).toBe(true);
    const code = testFile!.code;

    // Must generate KeyedVecSpec structs for all three keyed arrays
    expect(code.includes("pub struct Item_byId;")).toBe(true);
    expect(
      code.includes("impl crate::skir_client::KeyedVecSpec for Item_byId"),
    ).toBe(true);
    expect(code.includes("pub struct Item_byCode;")).toBe(true);
    expect(
      code.includes("impl crate::skir_client::KeyedVecSpec for Item_byCode"),
    ).toBe(true);
    expect(code.includes("pub struct Item_byStatus_Kind;")).toBe(true);
    expect(
      code.includes(
        "impl crate::skir_client::KeyedVecSpec for Item_byStatus_Kind",
      ),
    ).toBe(true);

    // Must generate Status_kind enum and Status::kind(&self)
    expect(code.includes("pub enum Status_kind")).toBe(true);
    expect(code.includes("pub fn kind(&self) -> Status_kind")).toBe(true);

    // Must not emit any unsafe blocks
    expect(code.includes("unsafe")).toBe(false);
  });

  it("escapes Rust keyword module paths and qualifies Box/Some/None when records collide", () => {
    const pathToCode = new Map<string, string>([
      [
        "match/type.skir",
        `
          struct Box {
            x: int32?;
            t: timestamp;
          }

          struct Some {
            s: Some;
          }

          struct None {}

          enum Wrapper {
            b: Box;
          }
        `,
      ],
      [
        "use_keyword_mod.skir",
        `
          import * as t from "match/type.skir";

          struct Holder {
            b: t.Box;
          }
        `,
      ],
    ]);

    const moduleSet = ModuleSet.compile(pathToCode, "no-cache", "strict");
    expect(moduleSet.errors).toMatch([]);

    const modules = [...moduleSet.modules.values()].map((m) => m.result);
    const output = GENERATOR.generateCode({
      modules,
      recordMap: moduleSet.recordMap,
      config: {},
    });

    const paths = output.files.map((f) => f.path);
    expect(paths.includes("base/match_/type_.rs")).toBe(true);
    expect(paths.includes("base/match_.rs")).toBe(true);

    const gatewayFile = output.files.find((f) => f.path === "base/match_.rs")!;
    expect(gatewayFile.code.includes("pub mod type_;")).toBe(true);

    const typeFile = output.files.find(
      (f) => f.path === "base/match_/type_.rs",
    )!;
    expect(typeFile.code.includes("::std::boxed::Box::new(v)")).toBe(true);
    expect(typeFile.code.includes("::std::option::Option::Some")).toBe(true);
    expect(typeFile.code.includes("::std::option::Option::None")).toBe(true);

    const holderFile = output.files.find(
      (f) => f.path === "base/use_keyword_mod.rs",
    )!;
    expect(
      holderFile.code.includes("crate::skirout::base::match_::type_::Box"),
    ).toBe(true);
  });
});
