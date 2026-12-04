import { convertCase, type RecordLocation } from "skir-internal";

const PHP_KEYWORDS = new Set<string>([
  "__halt_compiler",
  "abstract",
  "and",
  "array",
  "as",
  "bool",
  "break",
  "callable",
  "case",
  "catch",
  "class",
  "clone",
  "const",
  "continue",
  "declare",
  "default",
  "die",
  "do",
  "echo",
  "else",
  "elseif",
  "empty",
  "enddeclare",
  "endfor",
  "endforeach",
  "endif",
  "endswitch",
  "endwhile",
  "enum",
  "eval",
  "exit",
  "extends",
  "false",
  "final",
  "finally",
  "fn",
  "for",
  "foreach",
  "function",
  "global",
  "goto",
  "if",
  "implements",
  "include",
  "include_once",
  "instanceof",
  "insteadof",
  "int",
  "interface",
  "isset",
  "iterable",
  "list",
  "match",
  "mixed",
  "namespace",
  "never",
  "new",
  "null",
  "numeric",
  "object",
  "or",
  "parent",
  "print",
  "private",
  "protected",
  "public",
  "readonly",
  "require",
  "require_once",
  "resource",
  "return",
  "self",
  "static",
  "string",
  "switch",
  "throw",
  "trait",
  "true",
  "try",
  "unset",
  "use",
  "var",
  "void",
  "while",
  "xor",
  "yield",
  "float",
]);

const RESERVED_RECORD_METHODS = new Set<string>([
  "__construct",
  "__tostring",
  "default",
  "partial",
  "replace",
  "serializer",
  "unknown",
  "isunknown",
]);

export function escapePhpTypeIdentifier(name: string): string {
  if (PHP_KEYWORDS.has(name.toLowerCase())) {
    return `${name}_`;
  }
  return name;
}

export function modulePathToPhpPath(modulePath: string): string {
  const normalized = modulePath
    .replace(/^@/, "external/")
    .replace(/\.skir$/, "")
    .split("/")
    .map((p) => p.replace(/-/g, "_").toLowerCase())
    .join("/");
  return `${normalized}.php`;
}

export function modulePathToPhpNamespace(
  modulePath: string,
  namespacePrefix?: string,
): string {
  const prefix = namespacePrefix ?? "";
  const segments = modulePath
    .replace(/^@/, "external/")
    .replace(/\.skir$/, "")
    .split("/")
    .map((s) => {
      const upper = convertCase(s.replace(/-/g, "_"), "UpperCamel");
      return escapePhpTypeIdentifier(upper);
    });
  return `${prefix}Skirout\\${segments.join("\\")}`;
}

export function getClassName(record: RecordLocation): string {
  const parts: string[] = [];
  for (let i = 0; i < record.recordAncestors.length; i++) {
    const ancestor = record.recordAncestors[i]!;
    let part = escapePhpTypeIdentifier(
      convertCase(ancestor.name.text, "UpperCamel"),
    );
    if (parts.length === 0 && (part === "Consts" || part === "Methods")) {
      part = `${part}_`;
    }
    if (parts.at(-1) === part) {
      part = `${part}_`;
    }
    if (i > 0) {
      const parent = record.recordAncestors[i - 1]!;
      if (parent.recordType === "enum" && part === "Kind") {
        part = "Kind_";
      }
    }
    parts.push(part);
  }
  return parts.join("_");
}

export function getFullPhpClassName(
  record: RecordLocation,
  currentModulePath: string,
  namespacePrefix?: string,
): string {
  const className = getClassName(record);
  if (record.modulePath === currentModulePath) {
    return className;
  }
  const ns = modulePathToPhpNamespace(record.modulePath, namespacePrefix);
  return `\\${ns}\\${className}`;
}

export function toStructPropertyName(rawName: string): string {
  let name = convertCase(rawName, "lowerCamel");
  if (name === "this" || PHP_KEYWORDS.has(name.toLowerCase())) {
    name = `${name}_`;
  }
  return name;
}

export function toEnumVariantPascal(rawName: string): string {
  const name = convertCase(rawName, "UpperCamel");
  return escapePhpTypeIdentifier(name);
}

export function toEnumConstMethodName(rawName: string): string {
  let name = convertCase(rawName, "lowerCamel");
  if (
    PHP_KEYWORDS.has(name.toLowerCase()) ||
    RESERVED_RECORD_METHODS.has(name.toLowerCase()) ||
    name.startsWith("wrap") ||
    name.startsWith("create") ||
    name.startsWith("is") ||
    name.startsWith("as")
  ) {
    name = `${name}_`;
  }
  return name;
}

export function toConstantMethodName(rawName: string): string {
  let name = convertCase(rawName, "lowerCamel");
  if (PHP_KEYWORDS.has(name.toLowerCase())) {
    name = `${name}_`;
  }
  return name;
}

export function toMethodFunctionName(rawName: string): string {
  let name = convertCase(rawName, "lowerCamel");
  if (PHP_KEYWORDS.has(name.toLowerCase())) {
    name = `${name}_`;
  }
  return name;
}
