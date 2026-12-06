import { expect } from "buckwheat";
import { describe, it } from "mocha";
import { Module } from "skir-internal";
import { formatModule, FormattedModule } from "./formatter.js";
import { ModuleSet } from "./module_set.js";
import { parseModule } from "./parser.js";
import { tokenizeModule } from "./tokenizer.js";

/**
 * Like `formatModule`, but additionally asserts that the formatted output can
 * be tokenized and parsed in strict mode without any errors.  Use this helper
 * in every new test so that a formatter bug producing syntactically invalid
 * output is caught immediately.
 */
function formatModuleAndCheck(args: {
  sourceCode: string;
  modulePath: string;
  resolvedModule?: Module;
  randomGenerator?: () => number;
}): FormattedModule {
  const formatted = formatModule(args);
  if (formatted.errors.length === 0) {
    const tokens = tokenizeModule(formatted.newSourceCode, args.modulePath);
    if (tokens.errors.length > 0) {
      throw new Error(
        `Formatted output failed to tokenize: ${tokens.errors.map((e) => e.message).join(", ")}\n\nFormatted source:\n${formatted.newSourceCode}`,
      );
    }
    const parsed = parseModule(tokens.result, "strict");
    if (parsed.errors.length > 0) {
      throw new Error(
        `Formatted output failed to parse: ${parsed.errors.map((e) => e.message).join(", ")}\n\nFormatted source:\n${formatted.newSourceCode}`,
      );
    }
    const edited = formatted.textEdits.reduceRight(
      (source, edit) =>
        source.slice(0, edit.oldStart) +
        edit.newText +
        source.slice(edit.oldEnd),
      args.sourceCode,
    );
    if (edited !== formatted.newSourceCode) {
      throw new Error(
        `Applying textEdits to sourceCode did not match newSourceCode.\nEdited:\n${edited}\nExpected:\n${formatted.newSourceCode}`,
      );
    }
    const secondPass = formatModule({
      sourceCode: formatted.newSourceCode,
      modulePath: args.modulePath,
      randomGenerator: args.randomGenerator,
    });
    if (
      secondPass.newSourceCode !== formatted.newSourceCode ||
      secondPass.textEdits.length > 0
    ) {
      throw new Error(
        `Formatter is not idempotent!\nPass 1:\n${formatted.newSourceCode}\nPass 2:\n${secondPass.newSourceCode}`,
      );
    }
  }
  return formatted;
}

const UNFORMATTED_MODULE = `//module
import A from 'module.skir';  import * as foo from 'other_module.skir';
import  c,a,b  from  './path/to/other_module.skir';



import {Foo} from "@gepheum/foo.skir";
  struct Empty1 { }
struct Empty2 { //
  }  //

struct S1 {
  a: int32;
  c: double?;

//
//a
// b
///a
/// b
///
b: string;
removed;
    enum E {


    }
}

// doc for
  /* foo
  */
// s2
struct S2 {
  a : int32=0 ;
  b : string=1;//
  c:[[x|foo.a.kind]?] ?=2;
  removed 3, 4..12, 13;
/*
*
*/
/// foo
  struct Nested {
}
}

enum E1 {
  A;
  B;
  c: bool;
}
enum E2 {
  A=1;
  B=2;
}

method M(Request):Response = 123;

const CONST: [Type] = [
  1, [], {}, {
    a : true,
    b: null,
    c: 'n\\\\"',
    d: 'n\\"',
// c doc
      e: [ ]  //c
  },
  {||}, {|  
    a: true,
    b://
3.14
,
  |},
[
'fo',"fo'",
"fo\\"",
'fo"',
'fo\\"',
'fo\\\\"',
]

];

const F: Foo? = {
  a: null,b: 3.14,c:false
}

;struct S {
  // a
}

struct So ( 100 ) { // a
  // b
    }  // d

// a

  // c

//d

method GetFoo(struct {a: enum { z: int32; g
:
bool;
h: //
[
int32 //
?];}; b: bool; }): struct {
  x: int32; y: int32;} = 123;

  struct G {
  // a

  // b
  // b2


  // c


  struct WithQuestionMarkStableIdentifier( ? ) {}
}

  method WithQuestionMarkStableIdentifier(bool):bool = /**/ ?;`;

const EXPECTED_FORMATTED_MODULE = [
  "// module",
  "",
  'import { Foo } from "@gepheum/foo.skir";',
  "",
  'import { A } from "module.skir";',
  'import * as foo from "other_module.skir";',
  "import {",
  "  a,",
  "  b,",
  "  c,",
  '} from "path/to/path/to/other_module.skir";',
  "",
  "struct Empty1 {}",
  "struct Empty2 {  //",
  "}  //",
  "",
  "struct S1 {",
  "  a: int32;",
  "  c: double?;",
  "",
  "  //",
  "  // a",
  "  // b",
  "  /// a",
  "  /// b",
  "  ///",
  "  b: string;",
  "  removed;",
  "  enum E {}",
  "}",
  "",
  "// doc for",
  "/* foo",
  "  */",
  "// s2",
  "struct S2 {",
  "  a: int32 = 0;",
  "  b: string = 1;  //",
  "  c: [[x|foo.a.kind]?]? = 2;",
  "  removed 3, 4..12, 13;",
  "  /*",
  "*",
  "*/",
  "  /// foo",
  "  struct Nested {}",
  "}",
  "",
  "enum E1 {",
  "  A;",
  "  B;",
  "  c: bool;",
  "}",
  "enum E2 {",
  "  A = 1;",
  "  B = 2;",
  "}",
  "",
  "method M(Request): Response = 123;",
  "",
  "const CONST: [Type] = [",
  "  1,",
  "  [],",
  "  {},",
  "  {",
  "    a: true,",
  "    b: null,",
  "    c: 'n\\\\\"',",
  "    d: 'n\"',",
  "    // c doc",
  "    e: [],  // c",
  "  },",
  "  {||},",
  "  {|",
  "    a: true,",
  "    b:  //",
  "    3.14,",
  "  |},",
  "  [",
  '    "fo",',
  '    "fo\'",',
  '    "fo\\"",',
  "    'fo\"',",
  "    'fo\"',",
  "    'fo\\\\\"',",
  "  ],",
  "];",
  "",
  "const F: Foo? = {",
  "  a: null,",
  "  b: 3.14,",
  "  c: false,",
  "};",
  "struct S {",
  "  // a",
  "}",
  "",
  "struct So(100) {  // a",
  "  // b",
  "}  // d",
  "",
  "// a",
  "",
  "// c",
  "",
  "// d",
  "",
  "method GetFoo(",
  "  struct {",
  "    a: enum {",
  "      z: int32;",
  "      g: bool;",
  "      h:  //",
  "      [int32  //",
  "      ?];",
  "    };",
  "    b: bool;",
  "  }",
  "): struct {",
  "  x: int32;",
  "  y: int32;",
  "} = 123;",
  "",
  "struct G {",
  "  // a",
  "",
  "  // b",
  "  // b2",
  "",
  "  // c",
  "",
  "  struct WithQuestionMarkStableIdentifier(500000) {}",
  "}",
  "",
  "method WithQuestionMarkStableIdentifier(",
  "  bool",
  "): bool =  /**/",
  "500000;",
  "",
].join("\n");

describe("formatModule", () => {
  it("works", () => {
    const formatted = formatModule({
      sourceCode: UNFORMATTED_MODULE,
      modulePath: "path/to/module",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({
      newSourceCode: EXPECTED_FORMATTED_MODULE,
      textEdits: [
        {
          oldStart: 0,
          oldEnd: 8,
          newText: "// module",
        },
        {
          oldStart: 8,
          oldEnd: 9,
          newText: "\n\n",
        },
        {
          oldStart: 9,
          oldEnd: 174,
          newText: [
            'import { Foo } from "@gepheum/foo.skir";',
            "",
            'import { A } from "module.skir";',
            'import * as foo from "other_module.skir";',
            "import {",
            "  a,",
            "  b,",
            "  c,",
            '} from "path/to/path/to/other_module.skir";',
          ].join("\n"),
        },
        {
          oldStart: 174,
          oldEnd: 177,
          newText: "\n\n",
        },
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
        {},
      ],
      errors: [],
    });
  });

  it("does not add trailing comma after semicolon followed by comment", () => {
    // Regression test: when a scalar const declaration's semicolon is followed
    // by a comment, the "in-value" context was not being reset, causing
    // spurious trailing commas in the next enum/struct.
    const input = [
      'const FOO: string = "bar";',
      "",
      "// Comment before enum",
      "enum E {",
      "  A = 1;",
      "  B = 2;",
      "}",
      "",
    ].join("\n");
    const expected = [
      'const FOO: string = "bar";',
      "",
      "// Comment before enum",
      "enum E {",
      "  A = 1;",
      "  B = 2;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModule({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({
      newSourceCode: expected,
      errors: [],
    });
  });

  it("does not add trailing comma in struct after const with comment", () => {
    const input = [
      'const REGEX: string = "foo";',
      "",
      "// Section",
      "",
      "struct Request {",
      "  id: string;",
      "}",
      "",
    ].join("\n");
    const expected = [
      'const REGEX: string = "foo";',
      "",
      "// Section",
      "",
      "struct Request {",
      "  id: string;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModule({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({
      newSourceCode: expected,
      errors: [],
    });
  });

  for (const { type, open, close, item } of [
    { type: "[int32]", open: "[", close: "]", item: "1" },
    { type: "Foo", open: "{", close: "}", item: "a: 1" },
    { type: "Foo", open: "{|", close: "|}", item: "a: 1" },
  ]) {
    for (const comment of ["// one", "/* one */"]) {
      for (const hasComma of [false, true]) {
        it(`formats ${open} value with ${comment} and ${hasComma ? "a" : "no"} trailing comma`, () => {
          const input = [
            `const X: ${type} = ${open}`,
            `  ${item}${hasComma ? "," : ""}  ${comment}`,
            `${close};`,
            "",
          ].join("\n");
          const expected = [
            `const X: ${type} = ${open}`,
            `  ${item},  ${comment}`,
            `${close};`,
            "",
          ].join("\n");
          const formatted = formatModuleAndCheck({
            sourceCode: input,
            modulePath: "test.skir",
          });
          expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
          const edited = formatted.textEdits.reduceRight(
            (source, edit) =>
              source.slice(0, edit.oldStart) +
              edit.newText +
              source.slice(edit.oldEnd),
            input,
          );
          expect(edited).toMatch(expected);

          const reformatted = formatModuleAndCheck({
            sourceCode: formatted.newSourceCode,
            modulePath: "test.skir",
          });
          expect(reformatted).toMatch({
            newSourceCode: expected,
            textEdits: [],
            errors: [],
          });
        });
      }

      it(`formats empty ${open} value with ${comment}`, () => {
        const input = [
          `const X: ${type} = ${open}`,
          `  ${comment}`,
          `${close};`,
          "",
        ].join("\n");
        const formatted = formatModuleAndCheck({
          sourceCode: input,
          modulePath: "test.skir",
        });
        expect(formatted).toMatch({
          newSourceCode: input,
          textEdits: [],
          errors: [],
        });
      });
    }
  }

  it("adds commas before trailing comments in nested values", () => {
    const input = [
      "const X: [[int32]] = [",
      "  [",
      "    1  /* inner */",
      "    // another comment",
      "  ]  // outer",
      "];",
      "",
    ].join("\n");
    const expected = [
      "const X: [[int32]] = [",
      "  [",
      "    1,  /* inner */",
      "    // another comment",
      "  ],  // outer",
      "];",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
    const reformatted = formatModuleAndCheck({
      sourceCode: formatted.newSourceCode,
      modulePath: "test.skir",
    });
    expect(reformatted).toMatch({
      newSourceCode: expected,
      textEdits: [],
      errors: [],
    });
  });

  // ---------------------------------------------------------------------------
  // Keyed array types
  // ---------------------------------------------------------------------------

  it("formats keyed array field [User|id]", () => {
    const input = "struct Foo { users: [User|id]; }";
    const expected = ["struct Foo {", "  users: [User|id];", "}", ""].join(
      "\n",
    );
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats keyed array with chained field path [Item|a.b.c]", () => {
    const input = "struct Foo { items: [Item|a.b.c]; }";
    const expected = ["struct Foo {", "  items: [Item|a.b.c];", "}", ""].join(
      "\n",
    );
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats keyed array with .kind suffix [WeekdayWorkStatus|weekday.kind]", () => {
    const input = "struct Foo { schedule: [WeekdayWorkStatus|weekday.kind]; }";
    const expected = [
      "struct Foo {",
      "  schedule: [WeekdayWorkStatus|weekday.kind];",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats optional keyed array [User|id]?", () => {
    const input = "struct Foo { users: [User|id]?; }";
    const expected = ["struct Foo {", "  users: [User|id]?;", "}", ""].join(
      "\n",
    );
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // Import with curly-brace syntax
  // ---------------------------------------------------------------------------

  it("formats import with curly braces, single name", () => {
    const input = 'import {Foo} from "mod.skir";\nstruct S { x: Foo; }';
    const expected = [
      'import { Foo } from "mod.skir";',
      "",
      "struct S {",
      "  x: Foo;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats import with curly braces, multiple names sorted alphabetically", () => {
    const input = 'import {Baz,Foo,Bar} from "mod.skir";\nstruct S { x: Foo; }';
    const expected = [
      "import {",
      "  Bar,",
      "  Baz,",
      "  Foo,",
      '} from "mod.skir";',
      "",
      "struct S {",
      "  x: Foo;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // removed keyword
  // ---------------------------------------------------------------------------

  it("formats removed with explicit range 1..3", () => {
    const input = "struct Foo { a: int32 = 0; removed 1..3; b: int32 = 4; }";
    const expected = [
      "struct Foo {",
      "  a: int32 = 0;",
      "  removed 1..3;",
      "  b: int32 = 4;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats removed with mixed comma-separated items and range", () => {
    const input =
      "struct Foo { a: int32 = 0; removed 1, 2..4, 5; b: int32 = 6; }";
    const expected = [
      "struct Foo {",
      "  a: int32 = 0;",
      "  removed 1, 2..4, 5;",
      "  b: int32 = 6;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats implicit removed (no numbers)", () => {
    const input = "struct Foo { a: int32; removed; b: int32; }";
    const expected = [
      "struct Foo {",
      "  a: int32;",
      "  removed;",
      "  b: int32;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats multiple consecutive implicit removed", () => {
    const input =
      "struct Foo { a: int32; removed; removed; removed; b: int32; }";
    const expected = [
      "struct Foo {",
      "  a: int32;",
      "  removed;",
      "  removed;",
      "  removed;",
      "  b: int32;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats implicit removed in enum", () => {
    const input = "enum E { A; removed; B; }";
    const expected = ["enum E {", "  A;", "  removed;", "  B;", "}", ""].join(
      "\n",
    );
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("does not leak removed context after trailing comment", () => {
    // After 'removed 1, 2; // comment', context must reset to null at ';',
    // so that the next struct field is not treated as part of a removed list.
    const input = [
      "struct Foo {",
      "  a: int32 = 0;",
      "  removed 1, 2; // keep these free",
      "  b: int32 = 3;",
      "}",
      "",
    ].join("\n");
    const expected = [
      "struct Foo {",
      "  a: int32 = 0;",
      "  removed 1, 2;  // keep these free",
      "  b: int32 = 3;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // ? stable identifier replacement
  // ---------------------------------------------------------------------------

  it("replaces ? stable id in struct", () => {
    const input = "struct Foo(?) { x: int32; }";
    const expected = "struct Foo(500000) {\n  x: int32;\n}\n";
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("replaces ? stable id in enum", () => {
    const input = "enum Foo(?) { A; }";
    const expected = "enum Foo(500000) {\n  A;\n}\n";
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("replaces ? stable id in method", () => {
    const input = "method Foo(bool): bool = ?;";
    const expected = "method Foo(bool): bool = 500000;\n";
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("replaces ? stable id in method with inline struct request", () => {
    const input = "method Foo(struct { a: int32; }): bool = ?;";
    const expected = [
      "method Foo(",
      "  struct {",
      "    a: int32;",
      "  }",
      "): bool = 500000;",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("does not replace ? used as optional type marker", () => {
    const input = "struct Foo { x: int32?; }";
    const expected = "struct Foo {\n  x: int32?;\n}\n";
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // Doc comment normalization
  // ---------------------------------------------------------------------------

  it("adds space after /// when missing", () => {
    const input = "///my comment\nstruct Foo {}";
    const expected = "/// my comment\nstruct Foo {}\n";
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("adds space after // when missing", () => {
    const input = "//my comment\nstruct Foo {}";
    const expected = "// my comment\nstruct Foo {}\n";
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("does not alter empty /// comment", () => {
    const input = "///\nstruct Foo {}";
    const expected = "///\nstruct Foo {}\n";
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // const with partial-default struct {| |}
  // ---------------------------------------------------------------------------

  it("formats const with partial-default struct value {| |}", () => {
    const input = "const X: Foo = {| a: 1, b: true |};";
    const expected = [
      "const X: Foo = {|",
      "  a: 1,",
      "  b: true,",
      "|};",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats const with array of partial-default structs", () => {
    const input = "const X: [Foo] = [{| a: 1 |}, {| b: 2 |}];";
    const expected = [
      "const X: [Foo] = [",
      "  {|",
      "    a: 1,",
      "  |},",
      "  {|",
      "    b: 2,",
      "  |},",
      "];",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // const with nested arrays [[...]]
  // ---------------------------------------------------------------------------

  it("formats const with nested array type [[string]] and value", () => {
    const input = 'const X: [[string]] = [["a", "b"], ["c"]];';
    const expected = [
      "const X: [[string]] = [",
      "  [",
      '    "a",',
      '    "b",',
      "  ],",
      "  [",
      '    "c",',
      "  ],",
      "];",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats struct field with nested array type [[string]]", () => {
    const input = "struct Foo { matrix: [[string]]; }";
    const expected = ["struct Foo {", "  matrix: [[string]];", "}", ""].join(
      "\n",
    );
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // Methods with inline request / response
  // ---------------------------------------------------------------------------

  it("formats method with inline enum response", () => {
    const input = "method Foo(Request): enum { OK; err: string; } = 42;";
    const expected = [
      "method Foo(",
      "  Request",
      "): enum {",
      "  OK;",
      "  err: string;",
      "} = 42;",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats method with inline struct request and inline struct response", () => {
    const input =
      "method Foo(struct { a: int32; b: string; }): struct { ok: bool; code: int32; } = 42;";
    const expected = [
      "method Foo(",
      "  struct {",
      "    a: int32;",
      "    b: string;",
      "  }",
      "): struct {",
      "  ok: bool;",
      "  code: int32;",
      "} = 42;",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats method with deeply nested inline request (enum inside struct)", () => {
    const input =
      "method Foo(struct { a: enum { X; y: struct { z: int32; }; }; }): bool = 1;";
    const expected = [
      "method Foo(",
      "  struct {",
      "    a: enum {",
      "      X;",
      "      y: struct {",
      "        z: int32;",
      "      };",
      "    };",
      "  }",
      "): bool = 1;",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats method with inline struct response containing nested struct", () => {
    const input =
      "method Foo(bool): struct { inner: struct { x: int32; }; } = 1;";
    const expected = [
      "method Foo(",
      "  bool",
      "): struct {",
      "  inner: struct {",
      "    x: int32;",
      "  };",
      "} = 1;",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats method with inline response enum containing nested struct", () => {
    const input =
      "method Foo(bool): enum { OK; error: struct { msg: string; code: int32; }; } = 5;";
    const expected = [
      "method Foo(",
      "  bool",
      "): enum {",
      "  OK;",
      "  error: struct {",
      "    msg: string;",
      "    code: int32;",
      "  };",
      "} = 5;",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats method with comment in request before closing paren", () => {
    // A comment between the request type and the closing ')' should be
    // formatted and must not corrupt the indentation of the ')' line.
    const input =
      "method Foo(\n  MyRequest\n  // some comment\n): MyResponse = 1;";
    const expected = [
      "method Foo(",
      "  MyRequest",
      "  // some comment",
      "): MyResponse = 1;",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats streaming methods (client, server, bidi, inline records, leading-dot, and stream alias/field)", () => {
    const input = [
      'import * as stream from "./stream.skir";',
      "method Upload(stream Chunk):Summary=100;",
      "method Watch(Filter):stream Event=101;",
      "method Chat(stream Msg):stream Msg=102;",
      "method Sync(stream struct{a:int32;}):stream enum{ok;err:string;}=103;",
      "method Pipe(stream .TopLevel):stream [string]?=104;",
      "method Aliased(stream stream.Req):stream stream.Resp=105;",
      "method VeryLongStreamingMethodName(stream VeryLongStreamingRequestType):stream VeryLongStreamingResponseType=106;",
      "struct S{stream:stream.Foo;}",
    ].join("\n");
    const expected = [
      'import * as stream from "stream.skir";',
      "",
      "method Upload(stream Chunk): Summary = 100;",
      "method Watch(Filter): stream Event = 101;",
      "method Chat(stream Msg): stream Msg = 102;",
      "method Sync(",
      "  stream struct {",
      "    a: int32;",
      "  }",
      "): stream enum {",
      "  ok;",
      "  err: string;",
      "} = 103;",
      "method Pipe(stream .TopLevel): stream [string]? = 104;",
      "method Aliased(stream stream.Req): stream stream.Resp = 105;",
      "method VeryLongStreamingMethodName(",
      "  stream VeryLongStreamingRequestType",
      "): stream VeryLongStreamingResponseType = 106;",
      "struct S {",
      "  stream: stream.Foo;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("splits method definitions only when single-line form exceeds 88 characters", () => {
    // Exactly 88 characters: "method " (7) + "M" (1) + "(" (1) + req (35) + "): " (3) + resp (35) + " = 123;" (7) = 89 -> req=34 gives 88!
    const req88 = "R".repeat(34);
    const resp = "S".repeat(35);
    const exact88 = `method M(${req88}): ${resp} = 123;`;
    expect(exact88.length).toBe(88);

    // Collapses multi-line input to single line when <= 88 chars:
    const multiLine88 = `method M(\n  ${req88}\n): ${resp} = 123;`;
    expect(
      formatModuleAndCheck({
        sourceCode: multiLine88,
        modulePath: "test.skir",
      }),
    ).toMatch({
      newSourceCode: `${exact88}\n`,
      errors: [],
    });

    // Splits onto multiple lines at 89 characters:
    const req89 = "R".repeat(35);
    const over88 = `method M(${req89}): ${resp} = 123;`;
    expect(over88.length).toBe(89);
    const expectedSplit89 = `method M(\n  ${req89}\n): ${resp} = 123;\n`;
    expect(
      formatModuleAndCheck({
        sourceCode: over88,
        modulePath: "test.skir",
      }),
    ).toMatch({
      newSourceCode: expectedSplit89,
      errors: [],
    });
    // Idempotent on second pass:
    expect(
      formatModuleAndCheck({
        sourceCode: expectedSplit89,
        modulePath: "test.skir",
      }),
    ).toMatch({
      newSourceCode: expectedSplit89,
      errors: [],
    });

    // '?' replacement ('?' -> '500000', +5 chars) pushing 88 chars -> 93 chars splits immediately on pass 1:
    const reqWithQ = "R".repeat(36);
    const withQuestion = `method M(${reqWithQ}): ${resp} = ?;`;
    expect(withQuestion.length).toBe(88);
    expect(
      formatModuleAndCheck({
        sourceCode: withQuestion,
        modulePath: "test.skir",
        randomGenerator: () => 0.5,
      }),
    ).toMatch({
      newSourceCode: `method M(\n  ${reqWithQ}\n): ${resp} = 500000;\n`,
      errors: [],
    });

    // Empty inline structs stay on a single line when <= 88 chars:
    expect(
      formatModuleAndCheck({
        sourceCode: "method Ping(struct {}): struct {} = 1;",
        modulePath: "test.skir",
      }),
    ).toMatch({
      newSourceCode: "method Ping(struct {}): struct {} = 1;\n",
      errors: [],
    });
  });

  it("preserves escapes and quotes accurately in tricky string literals", () => {
    const input = [
      "const STRINGS: [string] = [",
      `  'it\\'s',`,
      `  'it\\'s "ok"',`,
      `  'foo"bar\\\\',`,
      `  "foo\\\\'bar",`,
      `  "foo\\\\\\'bar",`,
      `  'unnecessary\\"quote',`,
      "];",
    ].join("\n");
    const expected = [
      "const STRINGS: [string] = [",
      `  "it's",`,
      `  'it\\'s "ok"',`,
      `  'foo"bar\\\\',`,
      `  "foo\\\\'bar",`,
      `  "foo\\\\'bar",`,
      `  'unnecessary"quote',`,
      "];",
      "",
    ].join("\n");
    expect(
      formatModuleAndCheck({
        sourceCode: input,
        modulePath: "test.skir",
      }),
    ).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("preserves context transitions across comments after const, =, and removed", () => {
    const input = [
      "struct S {",
      "  a: int32 = 0;",
      "  removed // comment after removed",
      "  1, 2;",
      "  b: int32 = 3;",
      "}",
      "const /* c1 */ X: [string] = // c2",
      '[ "line1\\',
      'line2"  // same-line comment on multiline string',
      "];",
    ].join("\n");
    const expected = [
      "struct S {",
      "  a: int32 = 0;",
      "  removed  // comment after removed",
      "  1, 2;",
      "  b: int32 = 3;",
      "}",
      "const  /* c1 */",
      "X: [string] =  // c2",
      "[",
      '  "line1\\',
      'line2",  // same-line comment on multiline string',
      "];",
      "",
    ].join("\n");
    expect(
      formatModuleAndCheck({
        sourceCode: input,
        modulePath: "test.skir",
      }),
    ).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("handles contextual keywords (const, import) used as field names, object keys, or import aliases, and single trailing newline on import-only files", () => {
    const importOnly = formatModuleAndCheck({
      sourceCode: 'import * as const from "./mod.skir";',
      modulePath: "test.skir",
    });
    expect(importOnly).toMatch({
      newSourceCode: 'import * as const from "mod.skir";\n',
      errors: [],
    });

    const input = [
      'import * as const from "./mod.skir";',
      "struct Config { const: int32; import: string; list: [int32]; }",
      'const CFG: Config = { const: 1, import: "ok", list: [10, 20] };',
      "method Check(const.Req): const.Resp = 1;",
    ].join("\n");
    const expected = [
      'import * as const from "mod.skir";',
      "",
      "struct Config {",
      "  const: int32;",
      "  import: string;",
      "  list: [int32];",
      "}",
      "const CFG: Config = {",
      "  const: 1,",
      '  import: "ok",',
      "  list: [",
      "    10,",
      "    20,",
      "  ],",
      "};",
      "method Check(const.Req): const.Resp = 1;",
      "",
    ].join("\n");
    expect(
      formatModuleAndCheck({
        sourceCode: input,
        modulePath: "test.skir",
      }),
    ).toMatch({ newSourceCode: expected, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // Nesting records inside other records
  // ---------------------------------------------------------------------------

  it("formats enum with nested struct", () => {
    const input =
      "enum Status { OK; struct Error { message: string; } error: Error; }";
    const expected = [
      "enum Status {",
      "  OK;",
      "  struct Error {",
      "    message: string;",
      "  }",
      "  error: Error;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats deeply nested inline struct fields", () => {
    const input = "struct A { b: struct { c: struct { d: int32; }; }; }";
    const expected = [
      "struct A {",
      "  b: struct {",
      "    c: struct {",
      "      d: int32;",
      "    };",
      "  };",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("formats struct and enum with stable identifiers", () => {
    const input = "struct Outer(10) { enum Inner(20) { A; B; } x: Inner; }";
    const expected = [
      "struct Outer(10) {",
      "  enum Inner(20) {",
      "    A;",
      "    B;",
      "  }",
      "  x: Inner;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // const – context must not leak into subsequent declarations
  // ---------------------------------------------------------------------------

  it("does not add trailing comma inside struct after const with object value", () => {
    const input = [
      "const C: Foo = {",
      "  a: 1,",
      "};",
      "struct S {",
      "  x: int32;",
      "}",
      "",
    ].join("\n");
    const expected = [
      "const C: Foo = {",
      "  a: 1,",
      "};",
      "struct S {",
      "  x: int32;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("does not add trailing comma inside struct after const with array value", () => {
    const input = [
      "const C: [int32] = [",
      "  1,",
      "  2,",
      "];",
      "struct S {",
      "  x: int32;",
      "}",
      "",
    ].join("\n");
    const expected = [
      "const C: [int32] = [",
      "  1,",
      "  2,",
      "];",
      "struct S {",
      "  x: int32;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  it("does not treat struct field explicit number as entering const in-value context", () => {
    // `x: int32 = 0` in a struct must not set context to "in-value",
    // which would cause trailing commas in subsequent fields.
    const input = "struct Foo { x: int32 = 0; y: string = 1; }";
    const expected = [
      "struct Foo {",
      "  x: int32 = 0;",
      "  y: string = 1;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // Idempotency
  // ---------------------------------------------------------------------------

  it("is idempotent for struct with keyed array field", () => {
    const input = "struct Foo {\n  users: [User|id];\n}\n";
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: input, errors: [] });
  });

  it("is idempotent for method with inline struct request and response", () => {
    const input = [
      "method Foo(",
      "  struct {",
      "    a: int32;",
      "    b: string;",
      "  }",
      "): struct {",
      "  ok: bool;",
      "  code: int32;",
      "} = 42;",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: input, errors: [] });
  });

  it("is idempotent for const with nested arrays", () => {
    const input = [
      "const X: [[string]] = [",
      "  [",
      '    "a",',
      '    "b",',
      "  ],",
      "  [",
      '    "c",',
      "  ],",
      "];",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: input, errors: [] });
  });

  it("is idempotent for const with partial-default struct array", () => {
    const input = [
      "const X: [Foo] = [",
      "  {|",
      "    a: 1,",
      "  |},",
      "];",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: input, errors: [] });
  });

  it("is idempotent for method with inline enum response", () => {
    const input = [
      "method Foo(",
      "  Request",
      "): enum {",
      "  OK;",
      "  err: string;",
      "} = 42;",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: input, errors: [] });
  });

  it("is idempotent for import with curly braces", () => {
    const input = [
      'import { Foo } from "mod.skir";',
      "",
      "struct S {",
      "  x: Foo;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: input, errors: [] });
  });

  it("is idempotent for removed with range", () => {
    const input = [
      "struct Foo {",
      "  a: int32 = 0;",
      "  removed 1, 2..4, 5;",
      "  b: int32 = 6;",
      "}",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: input, errors: [] });
  });

  it("is idempotent for enum with removed", () => {
    const input = ["enum E {", "  A;", "  removed;", "  B;", "}", ""].join(
      "\n",
    );
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: input, errors: [] });
  });

  it("is idempotent for deeply nested inline method request", () => {
    const input = [
      "method Foo(",
      "  struct {",
      "    a: enum {",
      "      X;",
      "      y: struct {",
      "        z: int32;",
      "      };",
      "    };",
      "  }",
      "): bool = 1;",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
      randomGenerator: () => 0.5,
    });
    expect(formatted).toMatch({ newSourceCode: input, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // Trailing comment between '}' of inline response struct and '= <id>'
  // ---------------------------------------------------------------------------

  it("formats method where a comment separates '}' of inline response from '= <id>;'", () => {
    // When a line comment sits between the closing '}' of the inline response
    // struct and the stable-id assignment '= 42;', the formatter moves '= 42;'
    // to a new line.  The result is valid Skir and parses correctly.
    const input = "method Foo(bool): struct { x: int32; } // comment\n= 42;";
    const expected = [
      "method Foo(",
      "  bool",
      "): struct {",
      "  x: int32;",
      "}  // comment",
      "= 42;",
      "",
    ].join("\n");
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ newSourceCode: expected, errors: [] });
  });

  // ---------------------------------------------------------------------------
  // Leading whitespace / content removal before the first token
  // ---------------------------------------------------------------------------

  it("strips leading spaces before the first token and emits a delete textEdit", () => {
    const input = "   struct Foo {}";
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ errors: [] });
    // The first textEdit must delete exactly the 3 leading spaces.
    expect(formatted.textEdits[0]).toMatch({
      oldStart: 0,
      oldEnd: 3,
      newText: "",
    });
    // The formatted output must not start with any leading whitespace.
    if (!formatted.newSourceCode.startsWith("struct")) {
      throw new Error(
        `Expected newSourceCode to start with 'struct', got: ${JSON.stringify(formatted.newSourceCode.slice(0, 20))}`,
      );
    }
  });

  it("strips leading newlines before the first token and emits a delete textEdit", () => {
    const input = "\n\nimport * as foo from 'foo.skir';";
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ errors: [] });
    // The first textEdit must delete exactly the 2 leading newlines.
    expect(formatted.textEdits[0]).toMatch({
      oldStart: 0,
      oldEnd: 2,
      newText: "",
    });
    if (!formatted.newSourceCode.startsWith("import")) {
      throw new Error(
        `Expected newSourceCode to start with 'struct', got: ${JSON.stringify(formatted.newSourceCode.slice(0, 20))}`,
      );
    }
  });

  it("does not emit a leading-delete textEdit when the first token is at position 0", () => {
    // firstBlockStart == 0, so the `if (firstBlockStart > 0)` branch is not
    // taken and no delete edit should be pushed for position 0.
    const input = "struct Foo {}";
    const formatted = formatModuleAndCheck({
      sourceCode: input,
      modulePath: "test.skir",
    });
    expect(formatted).toMatch({ errors: [] });
    const hasLeadingDeleteEdit = formatted.textEdits.some(
      (e) => e.oldStart === 0 && e.oldEnd > 0 && e.newText === "",
    );
    if (hasLeadingDeleteEdit) {
      throw new Error("Expected no leading-delete textEdit but found one");
    }
  });

  // ---------------------------------------------------------------------------
  // Constant variant legacy format
  // ---------------------------------------------------------------------------

  it("converts constant variants with legacy format", () => {
    const moduleSetBuilder = new ModuleSetBuilder();
    const sourceCodeA = `
      /// Foo [Weekday.MONDAY] and [Zoo.Weekday.TUESDAY] and [Weekday]
      struct Zoo {
        enum Weekday {
          MONDAY;
          TUESDAY;
        }
      }

      /// Foo [Zoo.Weekday.MONDAY]
      method GetSchedule(Zoo.Weekday): string = 1;
      `;
    const sourceCodeB = `
      import { Foo } from "@gepheum/foo/bar.skir";
      import { Zoo } from "path/to/a.skir";

      /// Foo [Foo.A]
      const FOO_A: Foo = "A";
      const WEEKDAYS: [Zoo.Weekday?] = ["MONDAY", null, "TUESDAY"];
      `;
    moduleSetBuilder.pathToCode.set("path/to/a.skir", sourceCodeA);
    moduleSetBuilder.pathToCode.set("path/to/b.skir", sourceCodeB);
    moduleSetBuilder.pathToCode.set(
      "@gepheum/foo/bar.skir",
      `
      enum Foo {
        A;
        B;
      }
    `,
    );
    const moduleSet = moduleSetBuilder.doCompile();

    const resolvedModuleA = moduleSet.modules.get("path/to/a.skir")!;
    expect(resolvedModuleA.errors).toMatch([]);
    const resolvedModuleB = moduleSet.modules.get("path/to/b.skir")!;
    expect(resolvedModuleB.errors).toMatch([]);

    expect(
      formatModuleAndCheck({
        sourceCode: sourceCodeA,
        modulePath: "path/to/a.skir",
        resolvedModule: resolvedModuleA.result,
      }),
    ).toMatch({
      newSourceCode: [
        "/// Foo [Weekday.monday] and [Zoo.Weekday.tuesday] and [Weekday]",
        "struct Zoo {",
        "  enum Weekday {",
        "    monday;",
        "    tuesday;",
        "  }",
        "}",
        "",
        "/// Foo [Zoo.Weekday.monday]",
        "method GetSchedule(Zoo.Weekday): string = 1;",
        "",
      ].join("\n"),
      errors: [],
    });
    expect(
      formatModuleAndCheck({
        sourceCode: sourceCodeB,
        modulePath: "path/to/b.skir",
        resolvedModule: resolvedModuleB.result,
      }),
    ).toMatch({
      newSourceCode: [
        'import { Foo } from "@gepheum/foo/bar.skir";',
        "",
        'import { Zoo } from "path/to/a.skir";',
        "",
        "/// Foo [Foo.A]",
        'const FOO_A: Foo = "A";',
        "const WEEKDAYS: [Zoo.Weekday?] = [",
        '  "monday",',
        "  null,",
        '  "tuesday",',
        "];",
        "",
      ].join("\n"),
      errors: [],
    });
  });
});

class ModuleSetBuilder {
  readonly pathToCode = new Map<string, string>();
  cache: ModuleSet | "no-cache" = "no-cache";
  parseMode: "strict" | "lenient" = "lenient";

  doCompile(): ModuleSet {
    return ModuleSet.compile(this.pathToCode, this.cache, this.parseMode);
  }
}
