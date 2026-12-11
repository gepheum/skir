import { expect } from "buckwheat";
import { describe, it } from "mocha";
import {
  BeforeAfter,
  BreakingChange,
  checkCompatibility,
} from "./compatibility_checker.js";
import { ModuleSet } from "./module_set.js";

describe("compatibility checker", () => {
  it("compatible changes", () => {
    expect(
      doCheckBackwardCompatibility({
        before: `
          struct Point {
            x: int32;
            y: int32;
          }

          struct Triangle(789) {
            a: Point;
            b: Point;
            removed;
            c: Point;
            other_points: [Point];
          }

          enum Status {
            ok;
            error: string;
          }

          struct Rec(790) {
            self: Rec?;
            struct Foo {
              value: int32;
              rec: Rec?;
            }
            foo: Foo;
            foos: [Foo];
          }

          method Capitalize(string): string = 101;
        `,
        after: `
          struct PointPoint {
            xx: int64;
            yy: int64;
          }

          struct Triangle(789) {
            a: PointPoint;
            b: PointPoint;
            removed;
            c: PointPoint;
            other_points: [PointPoint];
            removed;
            new_field: string;
          }

          struct Foo(791) {}

          enum Status {
            ok;
            error: string;
            new_variant: int32;
            new_constant;
            removed;
          }

          struct RecRec(790) {
            self: RecRec?;
            struct Foo {
              value: int32;
              rec: RecRec?;
              removed;
            }
            foo: Foo;
            foos: [Foo];
            new_field: bool;
          }

          method Capitalize(string): string = 101;
          method Lowercase(string): string = 102;`,
      }),
    ).toMatch([]);
  });
  it("missing slots", () => {
    expect(
      doCheckBackwardCompatibility({
        before: `
          struct A(101) {
            foo: string;
            removed;
            bar: string;
            removed;
          }
        `,
        after: `
          struct B(101) {
            foo: string;
            removed;
          }
        `,
      }),
    ).toMatch([
      {
        kind: "missing-slots",
        record: {
          before: {
            record: {
              name: {
                text: "A",
              },
            },
          },
          after: {
            record: {
              name: {
                text: "B",
              },
            },
          },
        },
        recordExpression: {
          before: {
            kind: "record",
            recordName: {
              text: "A",
            },
          },
          after: {
            kind: "record",
            recordName: {
              text: "B",
            },
          },
        },
        missingRangeStart: 2,
        missingRangeEnd: 4,
      },
    ]);
  });

  it("missing record", () => {
    expect(
      doCheckBackwardCompatibility({
        before: `
          struct A(101) {
            foo: string;
          }
        `,
        after: `
          struct A {
          }
        `,
      }),
    ).toMatch([
      {
        kind: "missing-record",
        record: {
          record: {
            name: {
              text: "A",
            },
          },
        },
        recordNumber: 101,
      },
    ]);
  });

  it("missing method", () => {
    expect(
      doCheckBackwardCompatibility({
        before: `
          method Capitalize(string): string = 101;
        `,
        after: `
          method Capitalize(string): string = 102;
        `,
      }),
    ).toMatch([
      {
        kind: "missing-method",
        method: {
          name: {
            text: "Capitalize",
          },
          number: 101,
        },
      },
    ]);
  });

  it("removed number reintroduced", () => {
    expect(
      doCheckBackwardCompatibility({
        before: `
          struct A(101) {
            foo: string;
            removed;
            bar: string;
            removed;
          }
        `,
        after: `
          struct B(101) {
            foo: string;
            removed;
            bar: string;
            zoo: int32;
          }
        `,
      }),
    ).toMatch([
      {
        kind: "removed-number-reintroduced",
        record: {
          before: {
            record: {
              name: {
                text: "A",
              },
            },
          },
          after: {
            record: {
              name: {
                text: "B",
              },
            },
          },
        },
        recordExpression: {
          before: {
            kind: "record",
            recordName: {
              text: "A",
            },
          },
          after: {
            kind: "record",
            recordName: {
              text: "B",
            },
          },
        },
        removedNumber: 3,
      },
    ]);
  });

  it("record kind change", () => {
    expect(
      doCheckBackwardCompatibility({
        before: `
          struct Bar {}

          struct Foo {
            bar: [Bar];
          }

          struct A(101) {
            foo: Foo?;
          }
        `,
        after: `
          enum BarBar {}

          struct Foo {
            barbar: [BarBar];
            bar: BarBar;
          }

          struct A(101) {
            foo: Foo?;
          }
        `,
      }),
    ).toMatch([
      {
        kind: "record-kind-change",
        record: {
          before: {
            record: {
              name: {
                text: "Bar",
              },
            },
          },
          after: {
            record: {
              name: {
                text: "BarBar",
              },
            },
          },
        },
        recordExpression: {
          before: {
            kind: "item",
            arrayExpression: {
              kind: "property",
              structExpression: {
                kind: "optional-value",
                optionalExpression: {
                  kind: "property",
                  structExpression: {
                    kind: "record",
                    recordName: {
                      text: "A",
                    },
                  },
                  fieldName: {
                    text: "foo",
                  },
                },
              },
              fieldName: {
                text: "bar",
              },
            },
          },
          after: {
            kind: "item",
            arrayExpression: {
              kind: "property",
              structExpression: {
                kind: "optional-value",
                optionalExpression: {
                  kind: "property",
                  structExpression: {
                    kind: "record",
                    recordName: {
                      text: "A",
                    },
                  },
                  fieldName: {
                    text: "foo",
                  },
                },
              },
              fieldName: {
                text: "barbar",
              },
            },
          },
        },
        recordType: {
          before: "struct",
          after: "enum",
        },
      },
    ]);
  });

  it("missing-variant", () => {
    expect(
      doCheckBackwardCompatibility({
        before: `
          enum Status(100) {
            ok;
            error: string;
          }
        `,
        after: `
          enum Status(100) {
            ok = 1;
            error: string = 3;
          }
        `,
      }),
    ).toMatch([
      {
        kind: "missing-variant",
        record: {
          before: {
            record: {
              name: {
                text: "Status",
              },
            },
          },
          after: {
            record: {
              name: {
                text: "Status",
              },
            },
          },
        },
        enumEpression: {
          before: {
            kind: "record",
            recordName: {
              text: "Status",
            },
          },
          after: {
            kind: "record",
            recordName: {
              text: "Status",
            },
          },
        },
        variantName: {
          text: "error",
        },
        number: 2,
      },
    ]);
  });

  it("enum variant kind change", () => {
    expect(
      doCheckBackwardCompatibility({
        before: `
          enum E(100) {
            a: string;
          }
        `,
        after: `
          enum E2(100) {
            a_const;
          }
        `,
      }),
    ).toMatch([
      {
        kind: "wrapper-to-constant-variant",
        enumEpression: {
          before: {
            kind: "record",
            recordName: {
              text: "E",
            },
          },
          after: {
            kind: "record",
            recordName: {
              text: "E2",
            },
          },
        },
        variantName: {
          before: {
            text: "a",
          },
          after: {
            text: "a_const",
          },
        },
      },
    ]);
  });

  it("primitive type compatibility", () => {
    // Compatible primitive type changes
    expect(
      doCheckBackwardCompatibility({
        before: `
          struct A(101) {
            bool_field: bool;
            int32_field: int32;
            int64_field: int64;
            float32_field: float32;
            float64_field: float64;
          }
        `,
        after: `
          struct A(101) {
            bool_field: int64;
            int32_field: int64;
            int64_field: int64;
            float32_field: float64;
            float64_field: float64;
          }
        `,
      }),
    ).toMatch([]);

    // Incompatible primitive type changes
    expect(
      doCheckBackwardCompatibility({
        before: `
          struct B(102) {
            str: string;
            num: int32;
            int_field: int32;
            uint_field: hash64;
          }
        `,
        after: `
          struct B(102) {
            str: bytes;
            num: string;
            int_field: float64;
            uint_field: int32;
          }
        `,
      }),
    ).toMatch([
      {
        kind: "illegal-type-change",
        expression: {
          before: {
            kind: "property",
            structExpression: {
              kind: "record",
              recordName: {
                text: "B",
              },
            },
            fieldName: {
              text: "str",
            },
          },
          after: {
            kind: "property",
            structExpression: {
              kind: "record",
              recordName: {
                text: "B",
              },
            },
            fieldName: {
              text: "str",
            },
          },
        },
      },
      {
        kind: "illegal-type-change",
        expression: {
          before: {
            kind: "property",
            structExpression: {
              kind: "record",
              recordName: {
                text: "B",
              },
            },
            fieldName: {
              text: "num",
            },
          },
          after: {
            kind: "property",
            structExpression: {
              kind: "record",
              recordName: {
                text: "B",
              },
            },
            fieldName: {
              text: "num",
            },
          },
        },
      },
      {
        kind: "illegal-type-change",
        expression: {
          before: {
            kind: "property",
            structExpression: {
              kind: "record",
              recordName: {
                text: "B",
              },
            },
            fieldName: {
              text: "int_field",
            },
          },
          after: {
            kind: "property",
            structExpression: {
              kind: "record",
              recordName: {
                text: "B",
              },
            },
            fieldName: {
              text: "int_field",
            },
          },
        },
      },
      {
        kind: "illegal-type-change",
        expression: {
          before: {
            kind: "property",
            structExpression: {
              kind: "record",
              recordName: {
                text: "B",
              },
            },
            fieldName: {
              text: "uint_field",
            },
          },
          after: {
            kind: "property",
            structExpression: {
              kind: "record",
              recordName: {
                text: "B",
              },
            },
            fieldName: {
              text: "uint_field",
            },
          },
        },
      },
    ]);
  });

  it("incompatible method request/response types", () => {
    expect(
      doCheckBackwardCompatibility({
        before: `
          method Get(string): string = 101;
        `,
        after: `
          method Get(bool): bool = 101; 
        `,
      }),
    ).toMatch([
      {
        kind: "illegal-type-change",
        expression: {
          before: {
            kind: "request-type",
          },
          after: {
            kind: "request-type",
          },
        },
        type: {
          before: {
            kind: "primitive",
            primitive: "string",
          },
          after: {
            kind: "primitive",
            primitive: "bool",
          },
        },
      },
    ]);
  });

  it("method streaming changes", () => {
    expect(
      doCheckBackwardCompatibility({
        before: `
          method Watch(stream string): stream int32 = 101;
        `,
        after: `
          method Watch(stream string): stream int64 = 101;
        `,
      }),
    ).toMatch([]);

    expect(
      doCheckBackwardCompatibility({
        before: `
          method Watch(string): stream string = 101;
        `,
        after: `
          method Watch(stream string): string = 101;
        `,
      }),
    ).toMatch([
      {
        kind: "request-stream-change",
      },
      {
        kind: "response-stream-change",
      },
    ]);
  });

  it("skips modules whose path starts with '@'", () => {
    // The @-prefixed module has a numbered struct and a numbered method; both
    // disappear in "after". Because the module is skipped, no breaking changes
    // should be reported.
    expect(
      doCheckCompatibilityMulti({
        before: new Map([
          [
            "@pkg/foo.skir",
            `
              struct Foo(101) { x: string; }
              method Bar(string): string = 201;
            `,
          ],
        ]),
        after: new Map([["@pkg/foo.skir", ""]]),
      }),
    ).toMatch([]);
  });

  it("still checks non-'@' modules when '@' modules are present", () => {
    // The @-prefixed module loses its method — that should be silently skipped.
    // The regular module loses its numbered struct — that SHOULD be reported.
    expect(
      doCheckCompatibilityMulti({
        before: new Map([
          ["@pkg/foo.skir", "method Bar(string): string = 201;"],
          ["path/to/module", "struct A(101) {}"],
        ]),
        after: new Map([
          ["@pkg/foo.skir", ""],
          ["path/to/module", "struct A {}"],
        ]),
      }),
    ).toMatch([
      {
        kind: "missing-record",
        record: {
          record: {
            name: { text: "A" },
          },
        },
        recordNumber: 101,
      },
    ]);
  });
});

function doCheckBackwardCompatibility(
  sourceCode: BeforeAfter<string>,
): readonly BreakingChange[] {
  const moduleSet: BeforeAfter<ModuleSet> = {
    before: parseModuleSet(sourceCode.before),
    after: parseModuleSet(sourceCode.after),
  };
  return checkCompatibility(moduleSet);
}

function parseModuleSet(sourceCode: string): ModuleSet {
  const modulePath = "path/to/module";
  const modulePathToSourceCode = new Map<string, string>();
  modulePathToSourceCode.set(modulePath, sourceCode);
  const moduleSet = ModuleSet.compile(
    modulePathToSourceCode,
    "no-cache",
    "strict",
  );
  const moduleResult = moduleSet.modules.get(modulePath)!;
  if (moduleResult.errors.length > 0) {
    const firstError = moduleResult.errors[0]!;
    const message = firstError.message ?? `expected: ${firstError.expected}`;
    throw new Error("Error while parsing module set: " + message);
  }
  return moduleSet;
}

function doCheckCompatibilityMulti(
  modulePathToSourceCode: BeforeAfter<Map<string, string>>,
): readonly BreakingChange[] {
  const moduleSet: BeforeAfter<ModuleSet> = {
    before: parseModuleSetMulti(modulePathToSourceCode.before),
    after: parseModuleSetMulti(modulePathToSourceCode.after),
  };
  return checkCompatibility(moduleSet);
}

function parseModuleSetMulti(
  modulePathToSourceCode: Map<string, string>,
): ModuleSet {
  const moduleSet = ModuleSet.compile(
    modulePathToSourceCode,
    "no-cache",
    "strict",
  );
  for (const [modulePath, moduleResult] of moduleSet.modules) {
    if (moduleResult.errors.length > 0) {
      const firstError = moduleResult.errors[0]!;
      const message = firstError.message ?? `expected: ${firstError.expected}`;
      throw new Error(`Error while parsing module '${modulePath}': ` + message);
    }
  }
  return moduleSet;
}
