import { type RecordLocation, convertCase } from "skir-internal";

// Gleam keywords that cannot be used as identifiers.
const GLEAM_KEYWORDS = new Set([
  "as",
  "assert",
  "auto",
  "case",
  "const",
  "delegate",
  "derive",
  "echo",
  "else",
  "fn",
  "if",
  "implement",
  "import",
  "let",
  "macro",
  "opaque",
  "panic",
  "pub",
  "test",
  "todo",
  "type",
  "use",
]);

/**
 * Returns the simple Gleam type name for a record — just the last ancestor's UpperCamel name.
 * e.g. FooBar → "FooBar", FooBar.ItemType → "ItemType", FooBar.ItemType.Equipment → "Equipment"
 */
export function getTypeName(record: RecordLocation): string {
  return convertCase(record.recordAncestors.at(-1)!.name.text, "UpperCamel");
}

/**
 * Returns the directory portion of a Skir module path.
 * Strips "@", converts "-" to "_", strips ".skir".
 * e.g. "@gepheum/skir-golden-tests/goldens.skir" → "gepheum/skir_golden_tests/goldens"
 */
export function getModuleDir(modulePath: string): string {
  return modulePath
    .replace(/^@/, "")
    .replace(/-/g, "_")
    .replace(/\.skir$/, "");
}

/**
 * Converts a skir field name to a safe Gleam label (snake_case, appends "_" if keyword).
 */
export function toFieldName(skirName: string): string {
  const snake = convertCase(skirName, "lower_underscore");
  return GLEAM_KEYWORDS.has(snake) ? snake + "_" : snake;
}
