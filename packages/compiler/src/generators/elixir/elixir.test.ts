import { expect } from "buckwheat";
import { describe, it } from "mocha";
import { parseSkirConfig } from "../../config_parser.js";
import { ModuleSet } from "../../module_set.js";
import { GENERATOR } from "./index.js";
import { atom, literal, moduleInfo } from "./naming.js";

describe("skir-elixir-gen", () => {
  it("is registered in config_parser and validates namespace config", () => {
    const okResult = parseSkirConfig(`
generators:
  - mod: skir-elixir-gen
    outDir: ./lib/skirout
    config:
      namespace: MyApp.Protocol
`);
    expect(okResult).toMatch({
      skirConfig: {
        generators: [
          {
            mod: "skir-elixir-gen",
            outDir: "./lib/skirout",
            config: {
              namespace: "MyApp.Protocol",
            },
          },
        ],
      },
      errors: [],
    });

    const badNamespace = parseSkirConfig(`
generators:
  - mod: skir-elixir-gen
    outDir: ./lib/skirout
    config:
      namespace: bad_namespace
`);
    expect(badNamespace.errors.length).toBe(1);

    const unknownKey = parseSkirConfig(`
generators:
  - mod: skir-elixir-gen
    outDir: ./lib/skirout
    config:
      unknownOption: true
`);
    expect(unknownKey.errors.length).toBe(1);
  });

  it("generates structs with mandatory new and partial, enums, recursive helpers, keyed indexes, constants, and keyword-safe RPC methods", () => {
    const moduleSet = ModuleSet.compile(
      new Map([
        [
          "@acme/shared-models/base.skir",
          `
          struct Tag {
            key: string;
          }
          `,
        ],
        [
          "demo.skir",
          `
          import { Tag } from "@acme/shared-models/base.skir";

          struct Empty {}

          struct Point {
            x: int32;
            and: bool?;
            tags: [Tag|key];
          }

          struct RecNode {
            next: RecNode;
            label: string;
          }

          enum Status {
            idle;
            active: Point;
          }

          const ORIGIN: Point = {
            x: 0,
            and: null,
            tags: [],
          };

          method True(Point): Status = 1001;
          method Methods(Empty): Empty = 1002;
          `,
        ],
      ]),
      "no-cache",
      "strict",
    );
    expect(moduleSet.errors).toMatch([]);

    const out = GENERATOR.generateCode({
      modules: [...moduleSet.modules.values()].map((m) => m.result),
      recordMap: moduleSet.recordMap,
      config: { namespace: "MyApp.Proto" },
    });

    const paths = out.files.map((f) => f.path);
    expect(paths).toMatch([
      "external/acme/shared_models/base_skir.ex",
      "demo_skir.ex",
    ]);

    const demoCode = out.files.find((f) => f.path === "demo_skir.ex")!.code;
    expect(
      demoCode.includes(
        "def new(attrs), do: Skir.new_struct!(__MODULE__, attrs)",
      ),
    ).toBe(true);
    expect(
      demoCode.includes(
        "def partial(attrs \\\\ %{}), do: Skir.partial_struct!(__MODULE__, attrs)",
      ),
    ).toBe(true);
    expect(
      demoCode.includes(
        "def new(attrs \\\\ %{}), do: Skir.new_struct!(__MODULE__, attrs)",
      ),
    ).toBe(true);
    expect(demoCode.includes("def index_tags(value)")).toBe(true);
    expect(demoCode.includes("def unwrap_next(value)")).toBe(true);
    expect(demoCode.includes("def origin_const()")).toBe(true);
    expect(demoCode.includes("def true_(client, request")).toBe(true);
    expect(demoCode.includes("def true_!(client, request")).toBe(true);
    expect(demoCode.includes("def methods_(client, request")).toBe(true);
    expect(demoCode.includes("def methods()")).toBe(true);
  });

  it("escapes Elixir literals and normalizes external module names", () => {
    expect(moduleInfo("@123/456/types.skir", "My.App")).toMatch({
      name: "My.App.External.N123.N456.TypesSkir",
      path: "external/123/456/types_skir.ex",
    });
    expect(literal(null)).toBe("nil");
    expect(literal(-0)).toBe("-0.0");
    expect(literal(1e-100)).toBe("1.0e-100");
    expect(literal('#{raise "bad"}')).toBe('"\\#{raise \\"bad\\"}"');
    expect(atom("with space")).toBe(':"with space"');
  });
});
