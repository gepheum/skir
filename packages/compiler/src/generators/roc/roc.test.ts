import { expect } from "buckwheat";
import { describe, it } from "mocha";
import { parseSkirConfig } from "../../config_parser.js";
import { ModuleSet } from "../../module_set.js";
import { GENERATOR } from "./index.js";

describe("skir-roc-gen", () => {
  it("is registered in config_parser", () => {
    const yamlCode = `
generators:
  - mod: skir-roc-gen
    outDir: ./skirout
    config: {}
`;
    const result = parseSkirConfig(yamlCode);
    expect(result).toMatch({
      skirConfig: {
        generators: [
          {
            mod: "skir-roc-gen",
            outDir: "./skirout",
            config: {},
          },
        ],
      },
      errors: [],
    });
  });

  it("rejects unknown config properties", () => {
    const yamlCode = `
generators:
  - mod: skir-roc-gen
    outDir: ./skirout
    config:
      unknownOption: true
`;
    const result = parseSkirConfig(yamlCode);
    expect(result.errors.length).toBe(1);
  });

  it("generates Roc 0.1.0 nominal structs, exhaustive enums, keyed searches, recursive wrappers, methods, and constants", () => {
    const moduleSet = ModuleSet.compile(
      new Map([
        [
          "demo.skir",
          `
        struct Point {
          x: int32;
          match: int32;
        }
        struct Cloud {
          points: [Point|x];
        }
        struct RecNode {
          next: RecNode;
          label: string;
        }
        enum Status {
          foo_wrapper;
          foo: Point;
        }
        method GetStatus(Point): Status = 1001;
        const ORIGIN: Point = { x: 0, match: 0 };
      `,
        ],
      ]),
      "no-cache",
      "strict",
    );
    expect(moduleSet.errors).toMatch([]);

    const modules = Array.from(moduleSet.modules.values()).map((r) => r.result);
    const output = GENERATOR.generateCode({
      modules,
      recordMap: moduleSet.recordMap,
      config: {},
    });

    expect(output.files.length).toBe(1);
    const file = output.files[0]!;
    expect(file.path).toBe("DemoSkir.roc");
    expect(file.code.includes("import skir.Skir")).toBe(true);
    expect(file.code.includes("import skir.SkirInternal")).toBe(true);
    expect(file.code.includes("DemoSkir :: [].{")).toBe(true);
    expect(file.code.includes("SkirInternal.struct_serializer({")).toBe(true);
    expect(file.code.includes("match_ : I32,")).toBe(true);
    expect(file.code.includes("search_points")).toBe(false);
    expect(file.code.includes("SkirInternal.keyed_array_serializer(")).toBe(
      true,
    );
    expect(file.code.includes("next : Skir.Recursive(RecNode),")).toBe(true);
    expect(file.code.includes("unwrap_next : RecNode -> RecNode")).toBe(true);
    expect(file.code.includes("\t\tFoo,")).toBe(true);
    expect(file.code.includes("\t\tFooWrapper,")).toBe(true);
    expect(file.code.includes("wrap_foo")).toBe(false);
    expect(file.code.includes("create_foo")).toBe(false);
    expect(file.code.includes("get_status : Skir.Method(Point, Status)")).toBe(
      true,
    );
    expect(file.code.includes("origin : Point")).toBe(true);
  });
});
