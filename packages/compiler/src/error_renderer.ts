import type {
  RecordLocation,
  ResolvedType,
  SkirError,
  Token,
} from "skir-internal";
import {
  type BeforeAfter,
  type BreakingChange,
  type Expression,
  getTokenForBreakingChange,
} from "./compatibility_checker.js";
import type { SkirConfigError } from "./config_parser.js";
import type { ModuleSet } from "./module_set.js";

export function renderErrors(
  errors: readonly SkirError[],
  severity: "error" | "warning",
): void {
  errors = errors.filter((e) => !e.errorIsInOtherModule);
  const MAX_ERRORS = 10;
  for (let i = 0; i < errors.length && i < MAX_ERRORS; ++i) {
    const error = errors[i];
    console.error(formatError(error!, severity));
  }
  // Count the number of distinct modules with errors.
  if (errors.length <= 0) {
    return;
  }
  const modules = new Set<string>();
  for (const error of errors) {
    modules.add(error.token.line.modulePath);
  }
  const formatCount = (n: number, thing: string): string =>
    `${n} ${thing}${n <= 1 ? "" : "s"}`;
  const numErrors = formatCount(errors.length, severity);
  const numFiles = formatCount(modules.size, "file");
  console.error(`Found ${numErrors} in ${numFiles}\n`);
}

export function formatError(
  error: SkirError,
  severity: "error" | "warning",
): string {
  const makeRedOrOrange = severity === "error" ? makeRed : makeOrange;
  const { token } = error;
  const { line, colNumber } = token;
  const lineNumberStr = (line.lineNumber + 1).toString();
  let result = formatLocation(token);
  result += " - ";
  if (error.expected !== undefined) {
    result += makeRedOrOrange("expected");
    result += `: ${error.expected}`;
  } else {
    result += makeRedOrOrange(severity);
    result += `: ${error.message}`;
  }
  result += "\n\n";
  result += makeBlackOnWhite(lineNumberStr);
  result += " ";
  result += line.line;
  result += "\n";
  result += makeBlackOnWhite(" ".repeat(lineNumberStr.length));
  result += " ".repeat(colNumber + 1);
  const underline = "~".repeat(Math.max(token.originalText.length, 1));
  result += makeRedOrOrange(underline);
  result += "\n";
  if (error.suggestReformat) {
    result += "\n";
    result += makeGreen("To fix, run: npx skir format");
    result += "\n";
  }
  return result;
}

export function renderSkirConfigErrors(
  errors: readonly SkirConfigError[],
  context: {
    skirConfigPath: string;
    maybeForgotToEditAfterInit: boolean | undefined;
  },
): void {
  for (const error of errors) {
    console.error();
    console.error(formatSkirConfigError(error, context));
  }
  console.error();
  if (context.maybeForgotToEditAfterInit) {
    const { skirConfigPath } = context;
    console.warn(
      `Did you forget to edit ${skirConfigPath} after running 'npx skir init'?`,
    );
    console.warn();
  }
}

export function formatSkirConfigError(
  error: SkirConfigError,
  context: {
    skirConfigPath: string;
  },
): string {
  const { message, range } = error;
  const { skirConfigPath } = context;
  const location = range
    ? [
        makeCyan(skirConfigPath),
        // Already 1-based
        makeYellow(range.start.lineNumber.toString()),
        // Already 1-based
        makeYellow(range.start.colNumber.toString()),
      ].join(":")
    : makeCyan(skirConfigPath);
  return [location, " - ", makeRed("error"), ": ", message].join("");
}

export function renderBreakingChanges(
  breakingChanges: readonly BreakingChange[],
  moduleSet: BeforeAfter<ModuleSet>,
): void {
  const MAX = 10;
  for (let i = 0; i < breakingChanges.length && i < MAX; ++i) {
    const breakingChange = breakingChanges[i]!;
    console.error(formatBreakingChange(breakingChange, moduleSet));
    console.error();
  }
  const numBreakingChanges = breakingChanges.length;
  const s = numBreakingChanges === 1 ? "" : "s";
  if (numBreakingChanges) {
    console.error(`Found ${numBreakingChanges} breaking change${s}\n`);
  }
}

function formatBreakingChange(
  breakingChange: BreakingChange,
  moduleSet: BeforeAfter<ModuleSet>,
): string {
  const token = getTokenForBreakingChange(breakingChange);
  const locationPrefix = token ? formatLocation(token) + " - " : "";
  switch (breakingChange.kind) {
    case "illegal-type-change": {
      const { expression, type } = breakingChange;
      const errorHeader = makeRed("Illegal type change");
      return [
        `${locationPrefix}${errorHeader}\n`,
        "  [Last snapshot]\n",
        `    ${makeGray("Expression:")} ${formatExpression(expression.before)}`,
        `          ${makeGray("Type:")} ${formatType(type.before, moduleSet.before)}\n`,
        "  [Now]\n",
        `    ${makeGray("Expression:")} ${formatExpression(expression.after)}`,
        `          ${makeGray("Type:")} ${formatType(type.after, moduleSet.after)}`,
      ].join("\n");
    }
    case "missing-slots": {
      const { missingRangeEnd, missingRangeStart, recordExpression, record } =
        breakingChange;
      const errorHeader = makeRed("Missing slots in struct");
      return [
        `${locationPrefix}${errorHeader}\n`,
        "  [Last snapshot]\n",
        `    ${makeGray("Expression:")} ${formatExpression(recordExpression.before)}`,
        `        ${makeGray("Record:")} ${record.before.record.name.text}`,
        `         ${makeGray("Slots:")} ${missingRangeEnd}\n`,
        "  [Now]\n",
        `    ${makeGray("Expression:")} ${formatExpression(recordExpression.after)}`,
        `        ${makeGray("Record:")} ${record.after.record.name.text}`,
        `         ${makeGray("Slots:")} ${missingRangeStart}\n`,
        `  ${makeGray("Fix:")} mark the field numbers as removed`,
      ].join("\n");
    }
    case "missing-record": {
      const { record, recordNumber } = breakingChange;
      const recordDefinition = [
        record.record.recordType,
        " ",
        getQualifiedName(record),
      ].join("");
      return [
        `${makeRed("Missing record")}\n`,
        "  [Last snapshot]\n",
        `    ${makeGray("Record:")} ${recordDefinition}`,
        `    ${makeGray("Number:")} ${recordNumber}`,
      ].join("\n");
    }
    case "missing-method": {
      const { method } = breakingChange;
      const methodDefinition = [
        "method ",
        method.name.text,
        "(",
        method.requestStream ? "stream " : "",
        formatType(method.requestType!, moduleSet.before),
        "): ",
        method.responseStream ? "stream " : "",
        formatType(method.responseType!, moduleSet.before),
      ].join("");
      return [
        `${makeRed("Missing method")}\n`,
        "  [Last snapshot]\n",
        `    ${makeGray("Method:")} ${methodDefinition}`,
        `    ${makeGray("Number:")} ${method.number}`,
      ].join("\n");
    }
    case "request-stream-change":
    case "response-stream-change": {
      const { method } = breakingChange;
      const isRequest = breakingChange.kind === "request-stream-change";
      const expression = map(method, (m) => ({
        kind: (isRequest ? "request-type" : "response-type") as
          "request-type" | "response-type",
        methodName: m.name,
      }));
      const isStream = (m: typeof method.before): boolean =>
        isRequest ? m.requestStream : m.responseStream;
      const errorHeader = makeRed("Method streaming change");
      return [
        `${locationPrefix}${errorHeader}\n`,
        "  [Last snapshot]\n",
        `    ${makeGray("Expression:")} ${formatExpression(expression.before)}`,
        `     ${makeGray("Streaming:")} ${isStream(method.before)}\n`,
        "  [Now]\n",
        `    ${makeGray("Expression:")} ${formatExpression(expression.after)}`,
        `     ${makeGray("Streaming:")} ${isStream(method.after)}`,
      ].join("\n");
    }
    case "wrapper-to-constant-variant": {
      const { enumEpression, number, record, variantName } = breakingChange;
      const errorHeader = makeRed("Illegal variant kind change");
      const enumName = map(record, getQualifiedName);
      return [
        `${locationPrefix}${errorHeader}\n`,
        "  [Last snapshot]\n",
        `    ${makeGray("Expression:")} ${formatExpression(enumEpression.before)}`,
        `          ${makeGray("Enum:")} ${enumName.before}`,
        `       ${makeGray("Variant:")} ${variantName.before.text}`,
        `        ${makeGray("Number:")} ${number}`,
        `          ${makeGray("Kind:")} wrapper\n`,
        "  [Now]\n",
        `    ${makeGray("Expression:")} ${formatExpression(enumEpression.after)}`,
        `          ${makeGray("Enum:")} ${enumName.after}`,
        `       ${makeGray("Variant:")} ${variantName.after.text}`,
        `        ${makeGray("Number:")} ${number}`,
        `          ${makeGray("Kind:")} constant`,
      ].join("\n");
    }
    case "missing-variant": {
      const { enumEpression, number, record, variantName } = breakingChange;
      const errorHeader = makeRed("Missing variant");
      const enumName = map(record, getQualifiedName);
      return [
        `${locationPrefix}${errorHeader}\n`,
        "  [Last snapshot]\n",
        `    ${makeGray("Expression:")} ${formatExpression(enumEpression.before)}`,
        `          ${makeGray("Enum:")} ${enumName.before}`,
        `       ${makeGray("Variant:")} ${variantName.text}`,
        `        ${makeGray("Number:")} ${number}\n`,
        "  [Now]\n",
        `    ${makeGray("Expression:")} ${formatExpression(enumEpression.after)}`,
        `          ${makeGray("Enum:")} ${enumName.after}`,
      ].join("\n");
    }
    case "record-kind-change": {
      const { record, recordExpression, recordType } = breakingChange;
      const errorHeader = makeRed("Record kind change");
      return [
        `${locationPrefix}${errorHeader}\n`,
        "  [Last snapshot]\n",
        `    ${makeGray("Expression:")} ${formatExpression(recordExpression.before)}`,
        `        ${makeGray("Record:")} ${record.before.record.name.text}`,
        `          ${makeGray("Kind:")} ${recordType.before}\n`,
        "  [Now]\n",
        `    ${makeGray("Expression:")} ${formatExpression(recordExpression.after)}`,
        `        ${makeGray("Record:")} ${record.after.record.name.text}`,
        `          ${makeGray("Kind:")} ${recordType.after}`,
      ].join("\n");
    }
    case "removed-number-reintroduced": {
      const { record, recordExpression, reintroducedAs, removedNumber } =
        breakingChange;
      const errorHeader = makeRed("Removed number reintroduced");
      return [
        `${locationPrefix}${errorHeader}\n`,
        "  [Last snapshot]\n",
        `    ${makeGray("Expression:")} ${formatExpression(recordExpression.before)}`,
        `        ${makeGray("Record:")} ${record.before.record.name.text}`,
        `       ${makeGray("Removed:")} ${removedNumber}\n`,
        "  [Now]\n",
        `    ${makeGray("Expression:")} ${formatExpression(recordExpression.after)}`,
        `        ${makeGray("Record:")} ${record.after.record.name.text}`,
        record.after.record.recordType === "struct"
          ? `         ${makeGray("Field:")} ${reintroducedAs.text}`
          : `       ${makeGray("Variant:")} ${reintroducedAs.text}`,
      ].join("\n");
    }
  }
}

/**
 * Returns a short error message for a breaking change, meant to be rendered
 * directly in the IDE.
 */
export function getShortMessageForBreakingChange(
  breakingChange: BreakingChange,
  before: ModuleSet,
): string {
  switch (breakingChange.kind) {
    case "illegal-type-change": {
      const { type } = breakingChange;
      return "illegal type change; was: " + formatType(type.before, before);
    }
    case "missing-slots": {
      const { missingRangeEnd } = breakingChange;
      return `missing slots; had ${missingRangeEnd}`;
    }
    case "wrapper-to-constant-variant": {
      return `was a wrapper variant`;
    }
    case "missing-variant": {
      const { number } = breakingChange;
      return `missing variant: ${number}`;
    }
    case "record-kind-change": {
      const { recordType } = breakingChange;
      return recordType.before === "struct" ? "was a struct" : "was an enum";
    }
    case "removed-number-reintroduced": {
      return "number was marked as removed";
    }
    case "request-stream-change": {
      return breakingChange.method.before.requestStream
        ? "request was streaming"
        : "request was non-streaming";
    }
    case "response-stream-change": {
      return breakingChange.method.before.responseStream
        ? "response was streaming"
        : "response was non-streaming";
    }
    case "missing-record":
    case "missing-method": {
      // No token in the new module set, so we cannot render these errors in the IDE.
      return "";
    }
  }
}

function formatLocation(token: Token): string {
  const { line, colNumber } = token;
  return [
    makeCyan(line.modulePath),
    makeYellow((line.lineNumber + 1).toString()),
    makeYellow((colNumber + 1).toString()),
  ].join(":");
}

function formatExpression(expression: Expression): string {
  switch (expression.kind) {
    case "request-type":
      return `(${expression.methodName.text}::request)`;
    case "response-type":
      return `(${expression.methodName.text}::response)`;
    case "record":
      return `${expression.recordName.text}`;
    case "item":
      return formatExpression(expression.arrayExpression) + "[*]";
    case "optional-value":
      return formatExpression(expression.optionalExpression) + "!";
    case "property": {
      const structExpression = formatExpression(expression.structExpression);
      return `${structExpression}.${expression.fieldName.text}`;
    }
    case "as-variant": {
      const enumExpression = formatExpression(expression.enumExpression);
      return `${enumExpression}.as_${expression.variantName.text}`;
    }
  }
}

function formatType(resolvedType: ResolvedType, moduleSet: ModuleSet): string {
  switch (resolvedType.kind) {
    case "array":
      return `[${formatType(resolvedType.item, moduleSet)}]`;
    case "optional":
      return `${formatType(resolvedType.other, moduleSet)}?`;
    case "primitive":
      return resolvedType.primitive;
    case "record": {
      const record = moduleSet.recordMap.get(resolvedType.key)!;
      return getQualifiedName(record);
    }
  }
}

function getQualifiedName(recordLocation: RecordLocation): string {
  return recordLocation.recordAncestors.map((r) => r.name.text).join(".");
}

function map<T, U>(
  beforeAfter: BeforeAfter<T>,
  fn: (value: T) => U,
): BeforeAfter<U> {
  return {
    before: fn(beforeAfter.before),
    after: fn(beforeAfter.after),
  };
}

export function makeRed(text: string): string {
  return `\x1b[31m${text}\x1b[0m`;
}

export function makeGreen(text: string): string {
  return `\x1b[32m${text}\x1b[0m`;
}

export function makeOrange(text: string): string {
  return `\x1b[38;5;208m${text}\x1b[0m`;
}

export function makeGray(text: string): string {
  return `\x1b[90m${text}\x1b[0m`;
}

function makeCyan(text: string): string {
  return `\x1b[36m${text}\x1b[0m`;
}

function makeYellow(text: string): string {
  return `\x1b[33m${text}\x1b[0m`;
}

function makeBlackOnWhite(text: string): string {
  return `\x1b[47m${text}\x1b[0m`;
}
