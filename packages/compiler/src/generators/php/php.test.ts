import { expect } from "buckwheat";
import { describe, it } from "mocha";
import { parseSkirConfig } from "../../config_parser.js";
import { ModuleSet } from "../../module_set.js";
import { GENERATOR } from "./index.js";

describe("skir-php-gen", () => {
  it("is registered in config_parser", () => {
    const yamlCode = `
generators:
  - mod: skir-php-gen
    outDir: ./skirout
    config:
      namespacePrefix: "MyApp\\\\"
`;
    const result = parseSkirConfig(yamlCode);
    expect(result).toMatch({
      skirConfig: {
        generators: [
          {
            mod: "skir-php-gen",
            outDir: "./skirout",
            config: {
              namespacePrefix: "MyApp\\",
            },
          },
        ],
      },
      errors: [],
    });
  });

  it("rejects invalid namespacePrefix in config", () => {
    const yamlCode = `
generators:
  - mod: skir-php-gen
    outDir: ./skirout
    config:
      namespacePrefix: InvalidWithoutTrailingBackslash
`;
    const result = parseSkirConfig(yamlCode);
    expect(result.errors.length).toBe(1);
  });

  it("generates PHP code with strict_types, mandatory struct constructors, and exhaustive enum Kind", () => {
    const moduleSet = ModuleSet.compile(
      new Map([
        [
          "demo.skir",
          `
        struct Point {
          x: int32;
          y: int32;
        }
        struct Cloud {
          points: [Point|x];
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
      config: { namespacePrefix: "MyApp\\" },
    };

    const output = GENERATOR.generateCode(input);
    expect(output.files.length).toBe(2);
    const file = output.files.find((f) => f.path === "demo.php")!;
    const autoloadFile = output.files.find((f) => f.path === "autoload.php")!;
    expect(
      autoloadFile.code.includes(
        '"MyApp\\\\Skirout\\\\Demo\\\\Point" => "/demo.php"',
      ),
    ).toBe(true);
    expect(
      autoloadFile.code.includes(
        '"MyApp\\\\Skirout\\\\Demo\\\\Status_Kind" => "/demo.php"',
      ),
    ).toBe(true);
    expect(file.path).toBe("demo.php");
    expect(file.code.includes("declare(strict_types=1);")).toBe(true);
    expect(file.code.includes("namespace MyApp\\Skirout\\Demo;")).toBe(true);
    expect(file.code.includes("final class Point")).toBe(true);
    expect(
      file.code.includes("public function searchPoints(int $x): ?Point"),
    ).toBe(true);
    expect(file.code.includes("KeyedItems")).toBe(false);
    expect(
      file.code.includes("new \\SkirClient\\Internal\\StructSerializer("),
    ).toBe(true);
    expect(file.code.includes("$impl->addField(")).toBe(true);
    expect(file.code.includes("public static function partial(")).toBe(true);
    expect(file.code.includes("enum Status_Kind: string")).toBe(true);
    expect(file.code.includes("final class Status")).toBe(true);
    expect(
      file.code.includes("new \\SkirClient\\Internal\\EnumSerializer("),
    ).toBe(true);
    expect(file.code.includes("$impl->addConstantVariant(")).toBe(true);
    expect(file.code.includes("$impl->addWrapperVariant(")).toBe(true);
    expect(
      file.code.includes(
        "public static function getStatus(): \\SkirClient\\Method",
      ),
    ).toBe(true);
    expect(file.code.includes("public static function origin(): Point")).toBe(
      true,
    );
  });
});
