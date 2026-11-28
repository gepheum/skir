import { expect } from "buckwheat";
import { describe, it } from "mocha";
import { parseSkirConfig } from "../../config_parser.js";
import { ModuleSet } from "../../module_set.js";
import { GENERATOR } from "./index.js";

describe("skir-fsharp-gen", () => {
  it("is registered in config_parser", () => {
    const yamlCode = `
generators:
  - mod: skir-fsharp-gen
    outDir: ./skirout
    config: {}
`;
    const result = parseSkirConfig(yamlCode);
    expect(result).toMatch({
      skirConfig: {
        generators: [
          {
            mod: "skir-fsharp-gen",
            outDir: "./skirout",
            config: {},
          },
        ],
      },
      errors: [],
    });
  });

  it("generates F# code for structs, enums, methods, and constants", () => {
    const moduleSet = ModuleSet.compile(
      new Map([
        [
          "demo.skir",
          `
        struct Point {
          x: int32;
          y: int32;
        }
        enum Status {
          ok;
          error: string;
        }
        method GetStatus(Point): Status = 1001;
        const ORIGIN: Point = { x: 0, y: 0 };
      `,
        ],
      ]),
      "no-cache",
      "strict",
    );
    expect(moduleSet.errors).toMatch([]);

    const modules = Array.from(moduleSet.modules.values()).map((r) => r.result);
    const input = {
      modules,
      recordMap: moduleSet.recordMap,
      config: {},
    };

    const output = GENERATOR.generateCode(input);
    expect(output.files.length).toBe(1);
    const file = output.files[0]!;
    expect(file.path).toBe("Skirout.fs");
    expect(file.code.includes("module rec Skirout_Demo =")).toBe(true);
    expect(file.code.includes("type Point =")).toBe(true);
    expect(file.code.includes("type Status =")).toBe(true);
    expect(file.code.includes("let GetStatus :")).toBe(true);
    expect(file.code.includes("let Origin :")).toBe(true);
  });

  it("disambiguates default_arg field param and enum nested Kind record", () => {
    const moduleSet = ModuleSet.compile(
      new Map([
        [
          "collisions.skir",
          `
        struct HasDefaultArg {
          default_arg: int32;
        }
        enum MyEnum {
          struct Kind {
            x: int32;
          }
          kind_val: Kind;
        }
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
    const code = output.files[0]!.code;
    expect(
      code.includes(
        "DefaultArg = global.Microsoft.FSharp.Core.Operators.defaultArg defaultArg (0)",
      ),
    ).toBe(true);
    expect(code.includes("type MyEnum_Kind =")).toBe(true);
    expect(code.includes("type MyEnum_Kind_ =")).toBe(true);
  });
});
