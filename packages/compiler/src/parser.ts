import type {
  BrokenConstant,
  BrokenMethod,
  Declaration,
  Doc,
  ErrorSink,
  FieldPath,
  Import,
  ImportAlias,
  MutableConstant,
  MutableDeclaration,
  MutableDoc,
  MutableField,
  MutableImport,
  MutableImportAlias,
  MutableMethod,
  MutableModule,
  MutableModuleLevelDeclaration,
  MutableObjectEntry,
  MutableRecord,
  MutableRecordLevelDeclaration,
  MutableRecordLocation,
  MutableValue,
  ObjectValue,
  PathToImportedNames,
  Primitive,
  Range,
  Record,
  Removed,
  Result,
  SkirError,
  Token,
  UnresolvedArrayType,
  UnresolvedRecordRef,
  UnresolvedType,
} from "skir-internal";
import { convertCase, unquoteAndUnescape } from "skir-internal";
import * as Casing from "./casing.js";
import { mergeDocs } from "./doc_comment_parser.js";
import { ModuleTokens } from "./tokenizer.js";

/** Runs syntactic analysis on a module. */
export function parseModule(
  moduleTokens: ModuleTokens,
  mode: "strict" | "lenient",
): Result<MutableModule> {
  const { modulePath, sourceCode } = moduleTokens;
  const errors: SkirError[] = [];
  const warnings: SkirError[] = [];
  const it = new TokenIterator(moduleTokens, mode, errors, warnings);
  const maybeBrokenDeclarations = parseDeclarations(it, "module");
  const brokenConstants: BrokenConstant[] = maybeBrokenDeclarations.filter(
    (d) => d.kind === "broken-constant",
  );
  const brokenMethods: BrokenMethod[] = maybeBrokenDeclarations.filter(
    (d) => d.kind === "broken-method",
  );
  const declarations = maybeBrokenDeclarations.filter(
    (d): d is MutableModuleLevelDeclaration =>
      d.kind !== "broken-constant" && d.kind !== "broken-method",
  );
  it.expectThenNext([""]);
  // Create a mappinng from names to declarations, and check for duplicates.
  const nameToDeclaration: { [name: string]: MutableModuleLevelDeclaration } =
    {};
  const pathToImports = new Map<string, Array<Import | ImportAlias>>();
  for (const declaration of declarations) {
    let nameTokens: Token[];
    let otherModulePath: string | undefined;
    let importDeclaration: MutableImport | MutableImportAlias | undefined;
    if (declaration.kind === "import") {
      nameTokens = declaration.importedNames;
      otherModulePath = resolveModulePath(
        declaration.modulePath,
        modulePath,
        errors,
      );
      importDeclaration = declaration;
    } else if (declaration.kind === "import-alias") {
      nameTokens = [declaration.name];
      otherModulePath = resolveModulePath(
        declaration.modulePath,
        modulePath,
        errors,
      );
      importDeclaration = declaration;
    } else {
      nameTokens = [declaration.name];
    }
    if (otherModulePath) {
      let imports = pathToImports.get(otherModulePath);
      if (!imports) {
        imports = [];
        pathToImports.set(otherModulePath, imports);
      }
      imports.push(importDeclaration!);
      importDeclaration!.resolvedModulePath = otherModulePath;
    }
    for (const nameToken of nameTokens) {
      const name = nameToken.text;
      if (name in nameToDeclaration) {
        errors.push({
          token: nameToken,
          message: `Duplicate identifier '${name}'`,
        });
      } else {
        nameToDeclaration[name] = declaration;
      }
    }
  }
  const importBlockRange = validateImportBlock(
    declarations,
    moduleTokens,
    errors,
  );
  const pathToImportedNames: PathToImportedNames = {};
  for (const [path, imports] of pathToImports) {
    const importsNoAlias = imports.filter(
      (i): i is Import => i.kind === "import",
    );
    const importsWithAlias = imports.filter(
      (i): i is ImportAlias => i.kind === "import-alias",
    );

    if (importsNoAlias.length && importsWithAlias.length) {
      for (const importNoAlias of importsNoAlias) {
        errors.push({
          token: importNoAlias.modulePath,
          message: "Module already imported with an alias",
        });
      }
      continue;
    }
    if (importsWithAlias.length >= 2) {
      for (const importWithAlias of importsWithAlias.slice(1)) {
        errors.push({
          token: importWithAlias.modulePath,
          message: "Module already imported with a different alias",
        });
      }
      continue;
    }

    if (importsNoAlias.length) {
      const names = new Set<string>();
      for (const importNoAlias of importsNoAlias) {
        for (const importedName of importNoAlias.importedNames) {
          names.add(importedName.text);
        }
      }
      pathToImportedNames[path] = {
        kind: "some",
        names: names,
      };
    } else {
      const alias = importsWithAlias[0]!.name.text;
      pathToImportedNames[path] = {
        kind: "all",
        alias: alias,
      };
    }
  }

  const methods = declarations.filter(
    (d): d is MutableMethod => d.kind === "method",
  );
  const constants = declarations.filter(
    (d): d is MutableConstant => d.kind === "constant",
  );
  return {
    result: {
      kind: "module",
      path: modulePath,
      sourceCode: sourceCode,
      nameToDeclaration: nameToDeclaration,
      declarations: declarations,
      importBlockRange: importBlockRange,
      records: collectModuleRecords(declarations),
      pathToImportedNames: pathToImportedNames,
      methods: methods,
      brokenMethods: brokenMethods,
      constants: constants,
      brokenConstants: brokenConstants,
    },
    errors: errors,
    warnings: warnings,
  };
}

function parseDeclarations(
  it: TokenIterator,
  parentNode: "module",
): ReadonlyArray<MutableModuleLevelDeclaration | BrokenConstant | BrokenMethod>;

function parseDeclarations(
  it: TokenIterator,
  parentNode: "struct" | "enum",
): MutableRecordLevelDeclaration[];

function parseDeclarations(
  it: TokenIterator,
  parentNode: "module" | "struct" | "enum",
): ReadonlyArray<MutableDeclaration | BrokenConstant | BrokenMethod> {
  const result: Array<MutableDeclaration | BrokenConstant | BrokenMethod> = [];
  // Returns true on a next token if it indicates that the statement is over.
  const isEndToken = (t: string): boolean =>
    t === "" || (parentNode !== "module" && t === "}");
  // Returns true if the token may be the last token of a valid statement.
  const isLastToken = (t: string): boolean => t === "}" || t === ";";
  while (!isEndToken(it.current)) {
    const startIndex = it.index;
    const declaration = parseDeclaration(it, parentNode);
    if (declaration !== null) {
      result.push(declaration);
      if (
        declaration.kind === "method" ||
        declaration.kind === "broken-method"
      ) {
        if (declaration.inlineRequestRecord) {
          result.push(declaration.inlineRequestRecord);
        }
        if (declaration.inlineResponseRecord) {
          result.push(declaration.inlineResponseRecord);
        }
      }
    } else {
      // We have an invalid statement. An error was already registered. Perhaps
      // the statement was parsed entirely but was incorrect (`removed 1, 1;`), or
      // zero tokens were consumed (`a`), or a few tokens were consumed but did
      // not form a statement. We want to recover from whichever scenario to avoid
      // showing unhelpful extra error messages.
      const noTokenWasConsumed = it.index === startIndex;
      if (noTokenWasConsumed) {
        it.next();
        if (isLastToken(it.previous)) {
          // For example: two semicolons in a row.
          continue;
        }
      }
      if (
        noTokenWasConsumed ||
        (it.current !== "" && !isLastToken(it.previous))
      ) {
        let nestedLevel = 0;
        while (true) {
          const token = it.current;
          if (token === "") {
            break;
          }
          it.next();
          if (token === "{") {
            ++nestedLevel;
          } else if (token === "}") {
            --nestedLevel;
          }
          if (nestedLevel <= 0 && isLastToken(token)) {
            break;
          }
        }
      }
    }
  }
  return result;
}

function parseDeclaration(
  it: TokenIterator,
  parentNode: "module" | "struct" | "enum",
): MutableDeclaration | BrokenConstant | BrokenMethod | null {
  const doc = collectDoc(it);
  let recordType: "struct" | "enum" = "enum";
  const parentIsRoot = parentNode === "module";
  const expected = [
    /*0:*/ "struct",
    /*1:*/ "enum",
    /*2:*/ parentIsRoot ? null : "removed",
    /*3:*/ parentIsRoot ? null : TOKEN_IS_IDENTIFIER,
    /*4:*/ parentIsRoot ? "import" : null,
    /*5:*/ parentIsRoot ? "method" : null,
    /*6:*/ parentIsRoot ? "const" : null,
  ];
  const match = it.expectThenNext(expected);
  switch (match.case) {
    case 0:
      recordType = "struct";
    // Falls through.
    case 1:
      return parseRecord(it, recordType, doc);
    case 2:
      return parseRemoved(it, match.token);
    case 3:
      return parseField(it, match.token, doc, parentNode as "struct" | "enum");
    case 4:
      return parseImport(it, match.token);
    case 5:
      return parseMethod(it, doc);
    case 6:
      return parseConstant(it, doc);
    default:
      return null;
  }
}

class RecordBuilder {
  constructor(
    private readonly recordName: Token,
    private readonly recordType: "struct" | "enum",
    private readonly doc: Doc,
    private readonly stableId: number | null,
    private readonly inlineContext: InlineRecordContext | undefined,
    private readonly errors: ErrorSink,
  ) {}

  addDeclaration(declaration: MutableRecordLevelDeclaration): void {
    if (this.numbering === "broken") {
      return;
    }

    let nameToken: Token | undefined;
    let errorToken: Token;
    let numbers: readonly number[] = [];
    let newNumbering = this.numbering;

    // Unless explicitly specified, the number assigned to the first field of an
    // enum is 1.
    const nextImplicitNumber =
      this.numbers.size + (this.recordType === "enum" ? 1 : 0);

    switch (declaration.kind) {
      case "field": {
        nameToken = declaration.name;
        errorToken = nameToken;
        newNumbering = declaration.number < 0 ? "implicit" : "explicit";
        if (declaration.number < 0) {
          declaration = { ...declaration, number: nextImplicitNumber };
        }
        numbers = [declaration.number];
        break;
      }
      case "record": {
        nameToken = declaration.name;
        errorToken = nameToken;
        break;
      }
      case "removed": {
        errorToken = declaration.removedToken;
        if (declaration.numbers.length) {
          newNumbering = "explicit";
          numbers = declaration.numbers;
        } else {
          newNumbering = "implicit";
          numbers = [nextImplicitNumber];
        }
      }
    }

    // Make sure we're not mixing implicit and explicit numbering.
    if (this.numbering === "") {
      this.numbering = newNumbering;
    } else if (this.numbering !== newNumbering) {
      this.errors.push({
        token: errorToken,
        message: "Cannot mix implicit and explicit numbering",
      });
      this.numbering = "broken";
    }

    // Register the record/field name and make sure it's unique.
    if (nameToken !== undefined) {
      const name = nameToken.text;
      if (this.recordType === "enum" && declaration.kind === "field") {
        const foldedName = name.toLowerCase();
        if (this.enumFoldedVariantNames.has(foldedName)) {
          this.errors.push({
            token: nameToken,
            message: `Duplicate identifier '${name}'`,
          });
          return;
        }
        this.enumFoldedVariantNames.add(foldedName);
      }
      if (name in this.nameToDeclaration) {
        this.errors.push({
          token: nameToken,
          message: `Duplicate identifier '${name}'`,
        });
        return;
      }
      this.nameToDeclaration[name] = declaration;
    }

    // Register the field number and make sure it's unique.
    for (const number of numbers) {
      if (this.numbers.has(number)) {
        this.errors.push({
          token: errorToken,
          message: `Duplicate field number ${number}`,
        });
        this.numbering = "broken";
        return;
      } else if (number === 0 && this.recordType === "enum") {
        this.errors.push({
          token: errorToken,
          message: "Number 0 is reserved for UNKNOWN field",
        });
        return;
      }
      this.numbers.add(number);
    }

    // Register the removed field numbers.
    if (declaration.kind === "removed") {
      this.removedNumbers.push(...numbers);
    }
  }

  build(): MutableRecord {
    const isStruct = this.recordType === "struct";

    // If the record is a struct, make sure that all field numbers are
    // consecutive starting from 0. The fields of an enum, on the other hand,
    // can be sparse.
    if (isStruct) {
      for (let i = 0; i < this.numbers.size; ++i) {
        if (this.numbers.has(i)) {
          continue;
        }
        this.errors.push({
          token: this.recordName,
          message: `Missing field number ${i}`,
        });
        break;
      }
    } else {
      // An enum. Make sure that constant variants are either all spelled in
      // lowercase or all spelled in uppercase (legacy format).
      const firstLegacyConstant = Object.values(this.nameToDeclaration).find(
        (d): d is MutableField =>
          d.kind === "field" &&
          !d.unresolvedType &&
          Casing.caseMatches(d.name.text, "UPPER_UNDERSCORE"),
      );
      if (
        firstLegacyConstant &&
        Object.values(this.nameToDeclaration).some(
          (d) =>
            d.kind === "field" &&
            !d.unresolvedType &&
            Casing.caseMatches(d.name.text, "lower_underscore"),
        )
      ) {
        this.errors.push({
          token: firstLegacyConstant.name,
          message: "Cannot mix legacy format and lowercase format",
        });
      }
    }

    const declarations = Object.values(this.nameToDeclaration);
    const fields = declarations.filter(
      (d): d is MutableField => d.kind === "field",
    );
    const nestedRecords = declarations.filter(
      (d): d is MutableRecord => d.kind === "record",
    );

    const { recordName } = this;
    let key = `${recordName.line.modulePath}:${recordName.position}`;
    if (this.inlineContext) {
      key += `:${this.inlineContext.context}`;
    }

    const numSlots =
      isStruct && fields.length
        ? Math.max(...fields.map((f) => f.number)) + 1
        : 0;
    const numSlotsInclRemovedNumbers = isStruct ? this.numbers.size : 0;

    return {
      kind: "record",
      key: key,
      name: this.recordName,
      recordType: this.recordType,
      doc: this.doc,
      nameToDeclaration: this.nameToDeclaration,
      declarations: Object.values(this.nameToDeclaration),
      fields: fields,
      nestedRecords: nestedRecords,
      removedNumbers: this.removedNumbers.sort(),
      recordNumber: this.stableId,
      numSlots: numSlots,
      numSlotsInclRemovedNumbers: numSlotsInclRemovedNumbers,
    };
  }

  private nameToDeclaration: { [n: string]: MutableRecordLevelDeclaration } =
    {};
  private enumFoldedVariantNames = new Set<string>();
  private numbers = new Set<number>();
  private numbering: Numbering = "";
  private removedNumbers: number[] = [];
}

type Numbering =
  // The record does not have fields .
  | ""
  // Field numbers are not explicit in the schema.
  | "implicit"
  // Field numbers are explicit in the schema.
  | "explicit"
  // The record has both fields with implicit and explicit numbering.
  | "broken";

interface InlineRecordContext {
  context: "field" | "method-request" | "method-response";
  /** Name of the field or method. */
  originalName: Token;
}

function parseRecord(
  it: TokenIterator,
  recordType: "struct" | "enum",
  doc: Doc,
  inlineContext?: InlineRecordContext,
): MutableRecord | null {
  // A struct or an enum.
  let nameToken: Token;
  if (inlineContext) {
    const { originalName } = inlineContext;
    let transformedName = convertCase(originalName.text, "UpperCamel");
    if (inlineContext.context === "method-request") {
      transformedName += "Request";
    } else if (inlineContext.context === "method-response") {
      transformedName += "Response";
    }
    nameToken = {
      ...originalName,
      text: transformedName,
    };
  } else {
    // Read the name.
    const nameMatch = it.expectThenNext([TOKEN_IS_IDENTIFIER]);
    if (nameMatch.case < 0) {
      return null;
    }
    Casing.validate(nameMatch.token, "UpperCamel", it.errors);
    nameToken = nameMatch.token;
  }
  let stableId: number | null = null;
  if (it.current === "(") {
    it.next();
    stableId = parseUint32(it, "?");
    if (stableId === -2) {
      return null;
    }
    if (it.expectThenNext([")"]).case < 0) {
      return null;
    }
  }
  if (it.expectThenNext(["{"]).case < 0) {
    return null;
  }
  const declarations = parseDeclarations(it, recordType);
  it.expectThenNext(["}"]);
  const builder = new RecordBuilder(
    nameToken,
    recordType,
    doc,
    stableId,
    inlineContext,
    it.errors,
  );
  for (const declaration of declarations) {
    builder.addDeclaration(declaration);
    if (declaration.kind === "field" && declaration.inlineRecord) {
      builder.addDeclaration(declaration.inlineRecord);
    }
  }
  return builder.build();
}

function parseField(
  it: TokenIterator,
  name: Token,
  doc: Doc,
  recordType: "struct" | "enum",
): MutableField | null {
  // May only be undefined if the type is an enum.
  let type: UnresolvedType | undefined;
  let inlineRecord: MutableRecord | undefined;
  let number = -1;
  const makeField = (): MutableField => {
    return {
      kind: "field",
      name: name,
      number: number,
      doc: doc,
      unresolvedType: type,
      // Will be populated at a later stage.
      type: undefined,
      // Will be populated at a later stage.
      isRecursive: false,
      inlineRecord: inlineRecord,
    };
  };
  while (true) {
    const typeAllowed = type === undefined && number < 0;
    const endAllowed = type !== undefined || recordType === "enum";
    const numberAllowed = number < 0 && endAllowed;
    const expected = [
      /*0:*/ typeAllowed ? ":" : null,
      /*1:*/ numberAllowed ? "=" : null,
      /*2:*/ endAllowed ? ";" : null,
    ];
    const match = it.expectThenNext(expected);
    switch (match.case) {
      case 0: {
        const inlineContext: InlineRecordContext = {
          context: "field",
          originalName: name,
        };
        const typeOrInlineRecord = parseTypeOrInlineRecord(it, inlineContext);
        type = typeOrInlineRecord.type;
        inlineRecord = typeOrInlineRecord.inlineRecord;
        if (type === undefined) {
          return null;
        }
        break;
      }
      case 1: {
        number = parseUint32(it);
        if (number < 0) {
          return null;
        }
        break;
      }
      case 2: {
        if (!type && Casing.caseMatches(name.text, "UPPER_UNDERSCORE")) {
          // Legacy format for enum constant variants: UPPER_UNDERSCORE.
          // Raise a warning unless the variant is defined in an external
          // dependency.
          if (!name.line.modulePath.startsWith("@")) {
            it.warnings.push({
              token: name,
              message:
                "Constant variants should be spelled in lowercase; uppercase format is legacy",
              suggestReformat: true,
            });
          }
        } else {
          Casing.validate(name, "lower_underscore", it.errors);
        }
        if (
          recordType === "enum" &&
          ["UNKNOWN", "unknown"].includes(name.text)
        ) {
          it.errors.push({
            token: name,
            message: `Cannot name field of enum: unknown`,
          });
        }
        return makeField();
      }
      case -1: {
        if (endAllowed) {
          return makeField();
        } else {
          return null;
        }
      }
    }
  }
}

const PRIMITIVE_TYPES: ReadonlySet<string> = new Set<Primitive>([
  "bool",
  "int32",
  "int64",
  "hash64",
  "float32",
  "float64",
  "timestamp",
  "string",
  "bytes",
]);

function parseTypeOrInlineRecord(
  it: TokenIterator,
  inlineContext: InlineRecordContext,
): {
  readonly type: UnresolvedType | undefined;
  readonly inlineRecord: MutableRecord | undefined;
} {
  if (it.current === "struct" || it.current === "enum") {
    const recordType = it.current as "struct" | "enum";
    it.next();
    const inlineRecord = parseRecord(it, recordType, EMPTY_DOC, inlineContext);
    const type: UnresolvedRecordRef | undefined = inlineRecord
      ? {
          kind: "record",
          nameParts: [inlineRecord.name],
          absolute: false,
        }
      : undefined;
    return {
      type: type,
      inlineRecord: inlineRecord ? inlineRecord : undefined,
    };
  } else {
    return {
      type: parseType(it),
      inlineRecord: undefined,
    };
  }
}

function parseType(it: TokenIterator): UnresolvedType | undefined {
  const match = it.expectThenNext([
    /*0:*/ "[",
    /*1:*/ TOKEN_IS_IDENTIFIER,
    /*2:*/ ".",
  ]);
  let value: UnresolvedType | undefined;
  switch (match.case) {
    case 0: {
      // Left square bracket.
      value = parseArrayType(it);
      break;
    }
    case 1:
      // An identifier.
      if (PRIMITIVE_TYPES.has(match.token.text)) {
        value = {
          kind: "primitive",
          primitive: match.token.text as Primitive,
        };
        break;
      }
    // Falls through.
    case 2: {
      // Dot.
      value = parseRecordRef(it, match.token);
      break;
    }
    default:
      return undefined;
  }
  if (value === undefined) {
    return undefined;
  }
  if (it.current === "?") {
    it.next();
    return { kind: "optional", other: value };
  } else {
    return value;
  }
}

function parseArrayType(it: TokenIterator): UnresolvedArrayType | undefined {
  const item = parseType(it);
  if (item === undefined) {
    return undefined;
  }
  let key: FieldPath | undefined = undefined;
  while (true) {
    const keyAllowed = !key && item.kind === "record";
    const match = it.expectThenNext([
      /*0:*/ keyAllowed ? "|" : null,
      /*1:*/ "]",
    ]);
    switch (match.case) {
      case 0: {
        // '|'
        key = parseFieldPath(it, match.token);
        if (key === null) {
          return undefined;
        }
        break;
      }
      case 1:
        return { kind: "array", item: item, key: key };
      default:
        return undefined;
    }
  }
}

function parseFieldPath(
  it: TokenIterator,
  pipeToken: Token,
): FieldPath | undefined {
  const fieldNames: Token[] = [];
  while (true) {
    const match = it.expectThenNext([TOKEN_IS_IDENTIFIER]);
    if (match.case < 0) {
      return undefined;
    }
    fieldNames.push(match.token);
    if (it.current === ".") {
      it.next();
    } else {
      break;
    }
  }
  const path = fieldNames.map((name) => ({
    name: name,
  }));
  return {
    pipeToken: pipeToken,
    path,
    // Just because we need to provide a value.
    // The correct value will be populated at a later stage.
    keyType: { kind: "primitive", primitive: "bool" },
  };
}

function parseRecordRef(
  it: TokenIterator,
  nameOrDot: Token,
): UnresolvedRecordRef | undefined {
  const absolute = nameOrDot.text === ".";
  const nameParts: Token[] = [];
  if (nameOrDot.text === ".") {
    const match = it.expectThenNext([TOKEN_IS_IDENTIFIER]);
    if (match.case < 0) {
      return undefined;
    }
    nameParts.push(match.token);
  } else {
    nameParts.push(nameOrDot);
  }
  while (it.current === ".") {
    it.next();
    const match = it.expectThenNext([TOKEN_IS_IDENTIFIER]);
    if (match.case < 0) {
      return undefined;
    }
    nameParts.push(match.token);
  }
  return { kind: "record", nameParts: nameParts, absolute: absolute };
}

function parseUint32(it: TokenIterator, maybeQuestionMark?: "?"): number {
  if (maybeQuestionMark && it.mode === "lenient" && it.current === "?") {
    it.next();
    return -1;
  }
  const match = it.expectThenNext([TOKEN_IS_POSITIVE_INT]);
  if (match.case < 0) {
    return -2;
  }
  const { text } = match.token;
  const valueAsBigInt = BigInt(text);
  if (valueAsBigInt < BigInt(2 ** 32)) {
    return +text;
  } else {
    it.errors.push({
      token: match.token,
      message: "Value out of uint32 range",
    });
    return -2;
  }
}

// Parses the 'removed' declaration.
// Assumes the current token is the token after 'removed'.
function parseRemoved(it: TokenIterator, removedToken: Token): Removed | null {
  const numbers: number[] = [];
  // The 5 states are:
  //   ·  '?': expect a number or a semicolon
  //   ·  ',': expect a comma or a semicolon
  //   · '..': expect a comma, a semicolon or a '..'
  //   ·  '0': expect a single number or the lower bound of a range
  //   ·  '1': expect the upper bound of a range
  let expect: "?" | "," | ".." | "0" | "1" = "?";
  let lowerBound: number | undefined;
  loop: while (true) {
    const endAllowed = expect === "?" || expect === "," || expect === "..";
    const expected: Array<string | TokenPredicate | null> = [
      /*0:*/ expect === "," || expect === ".." ? "," : null,
      /*1:*/ expect === "?" || expect === "0" || expect === "1"
        ? TOKEN_IS_POSITIVE_INT
        : null,
      /*2:*/ endAllowed ? ";" : null,
      /*3:*/ expect === ".." ? ".." : null,
    ];
    const match = it.expectThenNext(expected);
    switch (match.case) {
      case 0: {
        // A comma.
        expect = "0";
        break;
      }
      case 1: {
        // A number.
        const number = +match.token.text;
        if (lowerBound === undefined) {
          expect = "..";
          numbers.push(number);
        } else {
          expect = ",";
          if (number <= lowerBound) {
            it.errors.push({
              token: removedToken,
              message: "Upper bound must be greater than lower bound",
            });
          }
          for (let n = lowerBound; n <= number; ++n) {
            numbers.push(n);
          }
          lowerBound = undefined;
        }
        break;
      }
      case 2: {
        // A semicolon.
        break loop;
      }
      case 3: {
        // A '..'
        expect = "1";
        lowerBound = numbers.pop()!;
        break;
      }
      case -1:
        if (endAllowed) {
          break loop;
        } else {
          return null;
        }
    }
  }
  // Make sure we don't have a duplicate number.
  const seenNumbers = new Set<number>();
  for (const number of numbers) {
    if (seenNumbers.has(number)) {
      it.errors.push({
        token: removedToken,
        message: `Duplicate field number ${number}`,
      });
      return null;
    }
    seenNumbers.add(number);
  }

  return {
    kind: "removed",
    removedToken: removedToken,
    numbers: numbers,
  };
}

function parseImport(
  it: TokenIterator,
  importToken: Token,
): Import | ImportAlias | null {
  const tokenMatch = it.expectThenNext(["*", "{", TOKEN_IS_IDENTIFIER]);
  switch (tokenMatch.case) {
    case 0:
      return parseImportAs(it, importToken);
    case 1:
      return parseImportGivenNames(it, importToken);
    case 2:
      // TODO: drop this case once the curly bracket syntax becomes mandatory.
      return parseImportGivenNames(it, importToken, tokenMatch.token);
    default:
      return null;
  }
}

function parseImportAs(
  it: TokenIterator,
  importToken: Token,
): ImportAlias | null {
  if (it.expectThenNext(["as"]).case < 0) return null;
  const aliasMatch = it.expectThenNext([TOKEN_IS_IDENTIFIER]);
  if (aliasMatch.case < 0) {
    return null;
  }
  Casing.validate(aliasMatch.token, "lower_underscore", it.errors);
  if (it.expectThenNext(["from"]).case < 0) return null;
  const modulePathMatch = it.expectThenNext([TOKEN_IS_STRING_LITERAL]);
  if (modulePathMatch.case < 0) {
    return null;
  }
  const range: Range = {
    start: importToken.position,
    end: it.currentToken.position + it.current.length,
  };
  it.expectThenNext([";"]);
  const modulePath = modulePathMatch.token;
  return {
    kind: "import-alias",
    importToken: importToken,
    name: aliasMatch.token,
    range: range,
    modulePath: modulePath,
  };
}

function parseImportGivenNames(
  it: TokenIterator,
  importToken: Token,
  // TODO: remove this parameter once the curly bracket syntax becomes mandatory
  firstName?: Token,
): Import | null {
  const importedNames = firstName ? [firstName] : [];
  if (firstName) {
    // Old syntax
    while (it.current === ",") {
      it.next();
      const nameMatch = it.expectThenNext([TOKEN_IS_IDENTIFIER]);
      if (nameMatch.case < 0) {
        return null;
      }
      importedNames.push(nameMatch.token);
    }
  } else {
    // New syntax with curly brackets
    while (true) {
      let match = it.expectThenNext([TOKEN_IS_IDENTIFIER, "}"]);
      if (match.case === 0) {
        importedNames.push(match.token);
      } else if (match.case === 1) {
        break;
      } else {
        return null;
      }
      match = it.expectThenNext([",", "}"]);
      if (match.case === 1) {
        break;
      } else if (match.case < 0) {
        return null;
      }
    }
  }
  if (it.expectThenNext(["from"]).case < 0) return null;
  const modulePathMatch = it.expectThenNext([TOKEN_IS_STRING_LITERAL]);
  if (modulePathMatch.case < 0) {
    return null;
  }
  const range: Range = {
    start: importToken.position,
    end: it.currentToken.position + it.current.length,
  };
  it.expectThenNext([";"]);
  const modulePath = modulePathMatch.token;
  return {
    kind: "import",
    importToken: importToken,
    importedNames: importedNames,
    range: range,
    modulePath: modulePath,
  };
}

function parseMethod(
  it: TokenIterator,
  doc: Doc,
): MutableMethod | BrokenMethod | null {
  const nameMatch = it.expectThenNext([TOKEN_IS_IDENTIFIER]);
  if (nameMatch.case < 0) {
    return null;
  }
  const name = nameMatch.token;
  Casing.validate(name, "UpperCamel", it.errors);
  if (it.expectThenNext(["("]).case < 0) {
    return null;
  }
  let requestStreamToken: Token | undefined;
  if (it.current === "stream") {
    requestStreamToken = it.currentToken;
    it.next();
  }
  const requestTypeOrInlineRecord = parseTypeOrInlineRecord(it, {
    context: "method-request",
    originalName: name,
  });
  const requestType = requestTypeOrInlineRecord.type;
  if (!requestType) {
    return null;
  }
  if (it.expectThenNext([")"]).case < 0) {
    return null;
  }
  if (it.expectThenNext([":"]).case < 0) {
    return {
      kind: "broken-method",
      requestStreamToken: requestStreamToken,
      unresolvedRequestType: requestType,
      inlineRequestRecord: requestTypeOrInlineRecord.inlineRecord,
      responseStreamToken: undefined,
      unresolvedResponseType: undefined,
      inlineResponseRecord: undefined,
    };
  }
  let responseStreamToken: Token | undefined;
  if (it.current === "stream") {
    responseStreamToken = it.currentToken;
    it.next();
  }
  const responseTypeOrInlineRecord = parseTypeOrInlineRecord(it, {
    context: "method-response",
    originalName: name,
  });
  const responseType = responseTypeOrInlineRecord.type;
  if (!responseType) {
    return null;
  }

  if (it.expectThenNext(["="]).case < 0) {
    return {
      kind: "broken-method",
      requestStreamToken: requestStreamToken,
      unresolvedRequestType: requestType,
      inlineRequestRecord: requestTypeOrInlineRecord.inlineRecord,
      responseStreamToken: responseStreamToken,
      unresolvedResponseType: responseType,
      inlineResponseRecord: responseTypeOrInlineRecord.inlineRecord,
    };
  }
  const number = parseUint32(it, "?");
  if (number === -2) {
    return null;
  }
  it.expectThenNext([";"]);

  return {
    kind: "method",
    name: nameMatch.token,
    doc: doc,
    requestStreamToken: requestStreamToken,
    requestStream: requestStreamToken !== undefined,
    unresolvedRequestType: requestType,
    responseStreamToken: responseStreamToken,
    responseStream: responseStreamToken !== undefined,
    unresolvedResponseType: responseType,
    // Will be populated at a later stage.
    requestType: undefined,
    // Will be populated at a later stage.
    responseType: undefined,
    number: number,
    inlineRequestRecord: requestTypeOrInlineRecord.inlineRecord,
    inlineResponseRecord: responseTypeOrInlineRecord.inlineRecord,
  };
}

function parseConstant(
  it: TokenIterator,
  doc: Doc,
): MutableConstant | BrokenConstant | null {
  const nameMatch = it.expectThenNext([TOKEN_IS_IDENTIFIER]);
  if (nameMatch.case < 0) {
    return null;
  }
  Casing.validate(nameMatch.token, "UPPER_UNDERSCORE", it.errors);
  if (it.expectThenNext([":"]).case < 0) {
    return null;
  }
  const type = parseType(it);
  if (!type) {
    return null;
  }
  if (it.expectThenNext(["="]).case < 0) {
    return {
      kind: "broken-constant",
      unresolvedType: type,
    };
  }
  const value = parseValue(it);
  if (value === null) {
    return null;
  }
  it.expectThenNext([";"]);
  return {
    kind: "constant",
    name: nameMatch.token,
    doc: doc,
    unresolvedType: type,
    type: undefined,
    value: value,
    valueAsDenseJson: undefined,
  };
}

function parseValue(it: TokenIterator): MutableValue | null {
  const expected = [
    /*0:*/ "{",
    /*1:*/ "{|",
    /*2:*/ "[",
    /*3:*/ "false",
    /*4:*/ "true",
    /*5:*/ "null",
    /*6:*/ TOKEN_IS_NUMBER,
    /*7:*/ TOKEN_IS_STRING_LITERAL,
  ];
  const match = it.expectThenNext(expected);
  switch (match.case) {
    case 0:
    case 1: {
      const partial = match.case === 1;
      return parseObjectValue(match.token, it, partial);
    }
    case 2: {
      const items = parseArrayValue(it);
      if (items === null) {
        return null;
      }
      return {
        kind: "array",
        token: match.token,
        items: items,
      };
    }
    case 3:
    case 4:
    case 5:
    case 6:
    case 7:
      return {
        kind: "literal",
        token: match.token,
      };
    default:
      return null;
  }
}

function parseObjectValue(
  objectToken: Token,
  it: TokenIterator,
  partial: boolean,
): ObjectValue | null {
  const closingToken = partial ? "|}" : "}";
  const entries: { [f: string]: MutableObjectEntry } = {};
  const orphanNames: Token[] = [];
  const makeObjectValue = (): ObjectValue => ({
    kind: "object",
    token: objectToken,
    entries: entries,
    orphanNames: orphanNames,
    partial: partial,
  });
  while (true) {
    if (it.current === closingToken) {
      it.next();
      return makeObjectValue();
    }
    const fieldNameMatch = it.expectThenNext([TOKEN_IS_IDENTIFIER]);
    if (fieldNameMatch.case < 0) {
      return null;
    }
    const fieldNameToken = fieldNameMatch.token;
    const fieldName = fieldNameMatch.token.text;
    if (it.expectThenNext([":"]).case < 0) {
      orphanNames.push(fieldNameToken);
      continue;
    }
    if (fieldName in entries) {
      it.errors.push({
        token: fieldNameMatch.token,
        message: "Duplicate field",
      });
    }
    const value = parseValue(it);
    if (value === null) {
      return null;
    }
    entries[fieldName] = {
      name: fieldNameToken,
      value: value,
    };
    const endMatch = it.expectThenNext([",", closingToken]);
    if (endMatch.case < 0) {
      return null;
    }
    if (endMatch.token.text === closingToken) {
      return makeObjectValue();
    }
  }
}

function parseArrayValue(it: TokenIterator): MutableValue[] | null {
  if (it.current === "]") {
    it.next();
    return [];
  }
  const items: MutableValue[] = [];
  while (true) {
    const item = parseValue(it);
    if (item === null) {
      return null;
    }
    items.push(item);
    const match = it.expectThenNext([",", "]"]);
    if (match.case < 0) {
      return null;
    }
    if (match.token.text === "]") {
      return items;
    }
    if (it.current === "]") {
      it.next();
      return items;
    }
  }
}

function collectDoc(it: TokenIterator): MutableDoc {
  const { moduleTokens } = it;
  const docComments: Token[] = [];
  while (it.current.startsWith("///")) {
    docComments.push(it.currentToken);
    it.next();
  }
  return mergeDocs(
    docComments.map((c) => moduleTokens.posToDoc[c.position] ?? EMPTY_DOC),
  );
}

const EMPTY_DOC: Doc = Object.freeze({
  text: "",
  pieces: Object.freeze([]),
});

abstract class TokenPredicate {
  abstract matches(token: string): boolean;
  abstract what(): string;
}

class TokenIsIdentifier extends TokenPredicate {
  override matches(token: string): boolean {
    // "..." is the autocompletion placeholder
    return /^\w/.test(token) || token === "...";
  }

  override what(): string {
    return "identifier";
  }
}

const TOKEN_IS_IDENTIFIER = new TokenIsIdentifier();

class TokenIsPositiveInt extends TokenPredicate {
  override matches(token: string): boolean {
    return /^[0-9]+$/.test(token);
  }

  override what(): string {
    return "positive integer";
  }
}

const TOKEN_IS_POSITIVE_INT = new TokenIsPositiveInt();

class TokenIsNumber extends TokenPredicate {
  override matches(token: string): boolean {
    return /^[0-9-]/.test(token);
  }

  override what(): string {
    return "number";
  }
}

const TOKEN_IS_NUMBER = new TokenIsNumber();

class TokenIsStringLiteral extends TokenPredicate {
  override matches(token: string): boolean {
    return /^["']/.test(token);
  }

  override what(): string {
    return "string literal";
  }
}

const TOKEN_IS_STRING_LITERAL = new TokenIsStringLiteral();

interface TokenMatch {
  case: number;
  token: Token;
}

class TokenIterator {
  private readonly tokens: readonly Token[];

  constructor(
    readonly moduleTokens: ModuleTokens,
    readonly mode: "strict" | "lenient",
    readonly errors: ErrorSink,
    readonly warnings: ErrorSink,
  ) {
    this.tokens = moduleTokens.tokens;
  }

  // Returns both:
  //   · the index of the first predicate matching the current token, or -1 if
  //       there is none
  //   · the current token (before the move)
  //
  // If the current token matches any predicate, i.e. if the index is not -1,
  // moves to the next token before returning. Otherwise, registers an error.
  expectThenNext(
    expected: ReadonlyArray<string | TokenPredicate | null>,
  ): TokenMatch {
    let token = this.tokens[this.tokenIndex]!;
    while (token.text.startsWith("///")) {
      this.errors.push({
        token: token,
        message: "Doc comments can only precede declarations",
      });
      ++this.tokenIndex;
      token = this.tokens[this.tokenIndex]!;
    }
    for (let i = 0; i < expected.length; ++i) {
      const e = expected[i];
      if (e === null) {
        continue;
      }
      const match =
        e instanceof TokenPredicate ? e.matches(token.text) : token.text === e;
      if (!match) {
        continue;
      }
      ++this.tokenIndex;
      return {
        case: i,
        token: token,
      };
    }

    // No match: register an error.
    const expectedParts: string[] = [];
    for (let i = 0; i < expected.length; ++i) {
      const e = expected[i];
      if (e === null) {
        continue;
      }
      expectedParts.push(e instanceof TokenPredicate ? e.what() : `'${e}'`);
    }
    const expectedMsg =
      expectedParts.length === 1
        ? expectedParts[0]!
        : `one of: ${expectedParts.join(", ")}`;

    this.errors.push({
      token: token,
      expected: expectedMsg,
    });

    return {
      case: -1,
      token: token,
    };
  }

  get currentToken(): Token {
    return this.tokens[this.tokenIndex]!;
  }

  get current(): string {
    return this.currentToken.text;
  }

  get previous(): string {
    return this.tokens[this.tokenIndex - 1]!.text;
  }

  next(): void {
    ++this.tokenIndex;
  }

  get index(): number {
    return this.tokenIndex;
  }

  private tokenIndex = 0;
}

function collectModuleRecords(
  declarations: readonly Declaration[],
): MutableRecordLocation[] {
  const result: MutableRecordLocation[] = [];
  const collect = (
    declarations: readonly Declaration[],
    ancestors: readonly Record[],
  ): void => {
    for (const record of declarations) {
      if (record.kind !== "record") continue;
      const updatedRecordAncestors = ancestors.concat([record]);
      const modulePath = record.name.line.modulePath;
      const recordLocation: MutableRecordLocation = {
        kind: "record-location",
        record: record,
        recordAncestors: updatedRecordAncestors,
        modulePath: modulePath,
      };
      // We want depth-first.
      collect(record.declarations, updatedRecordAncestors);
      result.push(recordLocation);
    }
  };
  collect(declarations, []);
  return result;
}

function validateImportBlock(
  declarations: readonly Declaration[],
  moduleTokens: ModuleTokens,
  errors: ErrorSink,
): Range | null {
  let state:
    "no-import-seen" | "first-legal-import-seen" | "last-legal-import-seen" =
    "no-import-seen";
  let startPosition: number | undefined;
  let endPosition = -1;
  let anyError = false;
  for (const declaration of declarations) {
    if (declaration.kind === "import" || declaration.kind === "import-alias") {
      if (state === "no-import-seen") {
        state = "first-legal-import-seen";
        startPosition = declaration.range.start;
      } else if (state === "last-legal-import-seen") {
        errors.push({
          token: declaration.importToken,
          message: "Import declarations must be grouped together at the top",
        });
        anyError = true;
      }
      endPosition = Math.max(endPosition, declaration.range.end);
    } else {
      // Not an import
      state = "last-legal-import-seen";
    }
  }
  if (startPosition === undefined || anyError) {
    return null;
  }
  const range: Range = {
    start: startPosition,
    end: endPosition,
  };
  // Look for comments within `range`.
  {
    let tokens = moduleTokens.tokensWithComments;
    tokens = tokens.slice(tokens.findIndex((t) => t.position >= range.start));
    tokens = tokens.slice(
      0,
      tokens.findIndex((t) => t.position >= range.end),
    );
    for (const token of tokens) {
      if (token.text.startsWith("//")) {
        errors.push({
          token: token,
          message: "Comments not allowed within import block",
        });
        anyError = true;
      }
    }
  }
  return anyError ? null : range;
}

/** Extracts the "@{...}/{...}/" package prefix from a module path. */
export function extractPackagePrefix(modulePath: string): string {
  const match = modulePath.match(/^(@[^/]+\/[^/]+\/)/);
  return match?.at(1) ?? "";
}

function posixDirname(p: string): string {
  const i = p.lastIndexOf("/");
  return i >= 0 ? p.slice(0, i) : "";
}

function posixNormalize(p: string): string {
  const parts = p.split("/");
  const result: string[] = [];
  for (const part of parts) {
    if (part === "..") {
      if (result.length > 0 && result[result.length - 1] !== "..") {
        result.pop();
      } else {
        result.push("..");
      }
    } else if (part !== "." && part !== "") {
      result.push(part);
    }
  }
  return result.length === 0 ? "." : result.join("/");
}

function resolveModulePath(
  pathToken: Token,
  originModulePath: string,
  errors: ErrorSink,
): string | undefined {
  let modulePath = unquoteAndUnescape(pathToken.text);
  if (/\\/.test(modulePath)) {
    errors.push({
      token: pathToken,
      message: "Replace backslash with slash",
    });
    return undefined;
  }
  if (modulePath.startsWith("./") || modulePath.startsWith("../")) {
    if (modulePath.includes("/@")) {
      errors.push({
        token: pathToken,
        message: "Use absolute path",
      });
      return undefined;
    }
    // This is a relative path from the module. Let's transform it into a
    // relative path from root.
    modulePath = posixNormalize(
      posixDirname(originModulePath) + "/" + modulePath,
    );
  } else if (originModulePath.startsWith("@") && !modulePath.startsWith("@")) {
    const packagePrefix = extractPackagePrefix(originModulePath);
    modulePath = packagePrefix + modulePath;
  }
  // "a/./b/../c" => "a/c"
  modulePath = posixNormalize(modulePath);
  if (modulePath.startsWith(`../`)) {
    errors.push({
      token: pathToken,
      message: "Module path must point to a file within skir-src",
    });
    return undefined;
  }
  return modulePath;
}
