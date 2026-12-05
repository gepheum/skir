import {
  convertCase,
  type Field,
  type RecordKey,
  type RecordLocation,
} from "skir-internal";

export const ROC_KEYWORDS: ReadonlySet<string> = new Set<string>([
  "and",
  "app",
  "as",
  "break",
  "crash",
  "dbg",
  "else",
  "expect",
  "exposes",
  "exposing",
  "for",
  "generates",
  "has",
  "hosted",
  "if",
  "implements",
  "import",
  "imports",
  "in",
  "interface",
  "match",
  "module",
  "or",
  "package",
  "packages",
  "platform",
  "provides",
  "requires",
  "return",
  "targets",
  "var",
  "where",
  "while",
  "with",
]);

export const ROC_BUILTIN_TYPE_NAMES: ReadonlySet<string> = new Set<string>([
  "Bool",
  "Try",
  "Dict",
  "Set",
  "Str",
  "Hasher",
  "Iter",
  "Stream",
  "List",
  "Box",
  "Encoding",
  "Json",
  "ParseTagUnionSpec",
  "FieldNames",
  "FieldName",
  "JsonState",
  "JsonEncodeState",
  "JsonContainerEncodeState",
  "JsonEncoding",
  "HttpHeaderState",
  "HttpHeaderEncoding",
  "HttpHeader",
  "Utf8Problem",
  "Utf16Problem",
  "Utf32Problem",
  "Range",
  "RawOrder",
  "U8",
  "I8",
  "U16",
  "I16",
  "U32",
  "I32",
  "U64",
  "I64",
  "U128",
  "I128",
  "Dec",
  "F32",
  "F64",
  "U8x16",
  "I8x16",
  "U16x8",
  "I16x8",
  "U32x4",
  "I32x4",
  "U64x2",
  "I64x2",
  "Numeral",
  "Crypto",
  "DigestBytesErr",
  "DigestHexErr",
  "Digest",
  "Builtin",
  "Num",
]);

/**
 * Splits a `.skir` module path into normalized directory segments and a Roc Type Module name.
 * Examples:
 * - `"user.skir"` -> `{ dirSegments: [], moduleName: "UserSkir" }`
 * - `"vehicles/car.skir"` -> `{ dirSegments: ["vehicles"], moduleName: "CarSkir" }`
 * - `"@gepheum/skir-golden-tests/goldens.readonly.skir"`
 *   -> `{ dirSegments: ["external", "gepheum", "skir_golden_tests"], moduleName: "GoldensReadonlySkir" }`
 */
export function parseRocModulePath(modulePath: string): {
  dirSegments: string[];
  moduleName: string;
} {
  const withoutSkir = modulePath.replace(/\.skir$/, "");
  const normalized = withoutSkir.startsWith("@")
    ? `external/${withoutSkir.slice(1)}`
    : withoutSkir;
  const parts = normalized.split("/");
  const rawStem = parts.pop()!;
  const dirSegments = parts.map((seg) =>
    seg.replace(/[^a-zA-Z0-9]+/g, "_").toLowerCase(),
  );
  const cleanStem = rawStem.replace(/[^a-zA-Z0-9]+/g, "_");
  let moduleName = `${convertCase(cleanStem, "UpperCamel")}Skir`;
  if (ROC_BUILTIN_TYPE_NAMES.has(moduleName)) {
    moduleName = `${moduleName}_`;
  }
  return { dirSegments, moduleName };
}

export function modulePathToRocOutputPath(modulePath: string): string {
  const { dirSegments, moduleName } = parseRocModulePath(modulePath);
  if (dirSegments.length === 0) {
    return `${moduleName}.roc`;
  }
  return `${dirSegments.join("/")}/${moduleName}.roc`;
}

export function modulePathToRocModuleName(modulePath: string): string {
  return parseRocModulePath(modulePath).moduleName;
}

export function modulePathToImportAlias(modulePath: string): string {
  const { dirSegments, moduleName } = parseRocModulePath(modulePath);
  const flat = [...dirSegments, moduleName].join("_");
  return `SkirMod_${flat}`;
}

/**
 * Computes the relative Roc import path from `fromModulePath` to `toModulePath`
 * (without the `.roc` extension, starting with `./` or `../`).
 */
export function relativeRocImportPath(
  fromModulePath: string,
  toModulePath: string,
): string {
  const fromInfo = parseRocModulePath(fromModulePath);
  const toInfo = parseRocModulePath(toModulePath);
  const fromDirs = fromInfo.dirSegments;
  const toDirs = toInfo.dirSegments;

  let common = 0;
  while (
    common < fromDirs.length &&
    common < toDirs.length &&
    fromDirs[common] === toDirs[common]
  ) {
    common++;
  }

  const upCount = fromDirs.length - common;
  const downDirs = toDirs.slice(common);
  const prefix = upCount === 0 ? "./" : "../".repeat(upCount);
  const tail = [...downDirs, toInfo.moduleName].join("/");
  return `${prefix}${tail}`;
}

export interface ModuleRecordNames {
  readonly typeNames: ReadonlyMap<RecordKey, string>;
  readonly kindTypeNames: ReadonlyMap<RecordKey, string>;
}

/**
 * Computes collision-free PascalCase Roc nominal type names for all records
 * within a single `.skir` module (shallowest records get priority).
 */
export function computeModuleRecordNames(
  modulePath: string,
  records: readonly RecordLocation[],
): ModuleRecordNames {
  const used = new Set<string>(ROC_BUILTIN_TYPE_NAMES);
  used.add("Skir");
  used.add("SkirInternal");
  used.add(modulePathToRocModuleName(modulePath));

  const sortedByDepth = [...records].sort(
    (a, b) => a.recordAncestors.length - b.recordAncestors.length,
  );

  const typeNames = new Map<RecordKey, string>();
  const kindTypeNames = new Map<RecordKey, string>();

  for (const loc of sortedByDepth) {
    const base = loc.recordAncestors
      .map((r) => convertCase(r.name.text, "UpperCamel"))
      .join("_");
    let candidate = base;
    if (loc.record.recordType === "enum") {
      while (used.has(candidate) || used.has(`${candidate}_Kind`)) {
        candidate = `${candidate}_`;
      }
      used.add(candidate);
      const kindName = `${candidate}_Kind`;
      used.add(kindName);
      typeNames.set(loc.record.key, candidate);
      kindTypeNames.set(loc.record.key, kindName);
    } else {
      while (used.has(candidate)) {
        candidate = `${candidate}_`;
      }
      used.add(candidate);
      typeNames.set(loc.record.key, candidate);
    }
  }

  return { typeNames, kindTypeNames };
}

export function toStructFieldName(rawName: string): string {
  const snake = convertCase(rawName, "lower_underscore");
  if (ROC_KEYWORDS.has(snake) || snake === "skir_unrecognized") {
    return `${snake}_`;
  }
  return snake;
}

export function toEnumVariantTag(rawName: string): string {
  return convertCase(rawName, "UpperCamel");
}

/**
 * Computes collision-free `<Enum>_Kind` tag names for all variants of an enum.
 */
export function computeEnumKindTags(
  variants: readonly Field[],
): ReadonlyMap<string, string> {
  const used = new Set<string>(["Unknown"]);
  const result = new Map<string, string>();

  for (const v of variants) {
    let tag = convertCase(v.name.text, "UpperCamel");
    while (used.has(tag)) {
      tag = `${tag}_`;
    }
    used.add(tag);
    result.set(v.name.text, tag);
  }

  return result;
}

export function toSafeRocLowerName(
  rawName: string,
  reserved: ReadonlySet<string>,
): string {
  let candidate = convertCase(rawName, "lower_underscore");
  while (ROC_KEYWORDS.has(candidate) || reserved.has(candidate)) {
    candidate = `${candidate}_`;
  }
  return candidate;
}

export function toRocStringLiteral(input: string): string {
  let out = '"';
  for (const ch of input) {
    const cp = ch.codePointAt(0)!;
    if (ch === "\\") {
      out += "\\\\";
    } else if (ch === '"') {
      out += '\\"';
    } else if (ch === "\n") {
      out += "\\n";
    } else if (ch === "\r") {
      out += "\\r";
    } else if (ch === "\t") {
      out += "\\t";
    } else if (ch === "$" || cp < 0x20 || cp >= 0x7f) {
      out += `\\u(${cp.toString(16)})`;
    } else {
      out += ch;
    }
  }
  out += '"';
  return out;
}
