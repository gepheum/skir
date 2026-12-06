import type {
  Declaration,
  Doc,
  Module,
  MutableModule,
  Range,
  Record,
  SkirError,
  Token,
  Value,
} from "skir-internal";
import { formatImportBlock } from "./import_block_formatter.js";
import { parseModule } from "./parser.js";
import { ModuleTokens, tokenizeModule } from "./tokenizer.js";

export interface FormattedModule {
  readonly newSourceCode: string;
  /**
   * For VSCode extension: text edits to convert the original source code into
   * the formatted source code.
   */
  readonly textEdits: readonly TextEdit[];

  /**
   * Tokenization and parsing errors.
   * If there is any error, the original source code is returned and no text edits are
   * provided.
   */
  readonly errors: readonly SkirError[];
}

export interface TextEdit {
  readonly oldStart: number;
  readonly oldEnd: number;
  readonly newText: string;
}

/** A function which returns a random number between 0 and 1. */
export type RandomGenerator = () => number;

/**
 * Formats the given module and returns the new source code.
 * If a resolved module is provided, the formatter will try to convert enum
 * variants spelled with the legacy UPPERCASE format to the preferred lowercase
 * format.
 */
export function formatModule(args: {
  sourceCode: string;
  modulePath: string;
  resolvedModule?: Module;
  randomGenerator?: RandomGenerator;
}): FormattedModule {
  const { modulePath, resolvedModule, randomGenerator = Math.random } = args;
  const originalSourceCode = args.sourceCode;
  let sourceCode = originalSourceCode;

  const makeErroredResult = (
    errors: readonly SkirError[],
  ): FormattedModule => ({
    newSourceCode: originalSourceCode,
    textEdits: [],
    errors: errors,
  });

  if (resolvedModule) {
    if (resolvedModule.sourceCode !== originalSourceCode) {
      throw new Error(
        "Resolved module's source code does not match the provided source code.",
      );
    }
    sourceCode = convertLegacyVariantNames(resolvedModule).newSourceCode;
  }

  const moduleTokens = tokenizeModule(sourceCode, modulePath);
  if (moduleTokens.errors.length > 0) {
    return makeErroredResult(moduleTokens.errors);
  }

  const module = parseModule(moduleTokens.result, "lenient");
  if (module.errors.length > 0) {
    return makeErroredResult(module.errors);
  }

  const blocks = getBlocks(
    moduleTokens.result,
    module.result,
    originalSourceCode,
    randomGenerator,
  );
  const keywordTokens = collectKeywordTokens(blocks, module.result);
  const splitMethodParens = collectSplitMethodParens(
    blocks,
    module.result,
    keywordTokens,
  );

  const context: Context = {
    context: null,
    indentStack: [{ indent: "" }],
    keywordTokens: keywordTokens,
    splitMethodParens: splitMethodParens,
  };

  let newSourceCode = "";
  const textEdits: TextEdit[] = [];

  const appendBlock = (block: Block): void => {
    if (block.kind === "import-block") {
      if (block.newBlock !== block.oldBlock) {
        textEdits.push({
          oldStart: block.oldRange.start,
          oldEnd: block.oldRange.end,
          newText: block.newBlock,
        });
      }
      newSourceCode += block.newBlock;
    } else {
      const { token, newText } = block;
      const oldTokenText = originalSourceCode.slice(
        token.position,
        token.position + token.text.length,
      );
      if (newText !== oldTokenText) {
        textEdits.push({
          oldStart: token.position,
          oldEnd: token.position + token.text.length,
          newText: newText,
        });
      }
      newSourceCode += newText;
    }
  };
  {
    const firstBlock = blocks[0]!;
    const firstBlockStart = getStartPosition(firstBlock);
    if (firstBlockStart > 0) {
      textEdits.push({
        oldStart: 0,
        oldEnd: firstBlockStart,
        newText: "",
      });
    }
    appendBlock(firstBlock);
  }

  for (let i = 1; i < blocks.length; i++) {
    const block = blocks[i - 1]!;
    const next = blocks[i]!;

    // Find the next non-comment block
    let nextNonComment = next;
    for (let j = i; j < blocks.length; j++) {
      const block = blocks[j]!;
      if (!blockIsComment(block)) {
        nextNonComment = block;
        break;
      }
    }

    // Determine the text to add after 'block' and before 'next': a possible
    // trailing comma followed by whitespace.
    let newSeparator = shouldAddTrailingComma(block, nextNonComment!, context)
      ? ","
      : "";
    newSeparator += getWhitespaceAfterBlock(
      block,
      next,
      nextNonComment!,
      context,
    );
    const topOfStack = context.indentStack.at(-1)!;
    if (newSeparator.endsWith("\n")) {
      newSeparator = newSeparator + topOfStack.indent;
    }

    const oldSeparator = originalSourceCode.slice(
      getEndPosition(block),
      getStartPosition(next),
    );
    if (oldSeparator !== newSeparator) {
      textEdits.push({
        oldStart: getEndPosition(block),
        oldEnd: getStartPosition(next),
        newText: newSeparator,
      });
    }

    newSourceCode += newSeparator;

    appendBlock(next);
  }

  return {
    newSourceCode: newSourceCode,
    textEdits: textEdits,
    errors: [],
  };
}

const MAX_LINE_LENGTH = 88;
const EMPTY_TOKEN_SET: ReadonlySet<Token> = new Set<Token>();

type Block =
  | {
      kind: "token";
      token: Token;
      newText: string;
    }
  | {
      kind: "import-block";
      newBlock: string;
      oldBlock: string;
      oldRange: Range;
    };

interface KeywordTokens {
  readonly streamTokens: ReadonlySet<Token>;
  readonly constTokens: ReadonlySet<Token>;
}

function getBlocks(
  moduleTokens: ModuleTokens,
  module: Module,
  originalSourceCode: string,
  randomGenerator: RandomGenerator,
): readonly Block[] {
  const blocks: Block[] = moduleTokens.tokensWithComments.map((t): Block => ({
    kind: "token",
    token: t,
    newText: t.text,
  }));
  const { importBlockRange } = module;
  if (importBlockRange) {
    const importBlock: Block = {
      kind: "import-block",
      newBlock: formatImportBlock(module.pathToImportedNames),
      oldBlock: originalSourceCode.slice(
        importBlockRange.start,
        importBlockRange.end,
      ),
      oldRange: importBlockRange,
    };
    // Index of the first token in the import block.
    const importTokenIndex = blocks.findIndex(
      (t) => t.kind === "token" && t.token.position >= importBlockRange.start,
    );
    // Number of tokens in the import block.
    const importTokenCount = blocks
      .slice(importTokenIndex)
      .findIndex(
        (t) => t.kind === "token" && t.token.position >= importBlockRange.end,
      );
    // Replace the tokens in the import block with a single "import-block" block.
    blocks.splice(importTokenIndex, importTokenCount, importBlock);
  }

  let lastNonCommentToken = "";
  for (const block of blocks) {
    if (block.kind === "token") {
      block.newText = normalizeToken(
        block.token.text,
        lastNonCommentToken,
        randomGenerator,
      );
      if (!isComment(block.token)) {
        lastNonCommentToken = block.token.text;
      }
    }
  }
  return blocks;
}

type Context = {
  context:
    | "const" // Between 'const' and '='
    | "in-value" // After 'const', between '=' and ';'
    | "removed" // Between 'removed' and ';'
    | null;
  readonly indentStack: IndentStackItem[];
  readonly keywordTokens: KeywordTokens;
  readonly splitMethodParens: ReadonlySet<Token>;
};

interface IndentStackItem {
  indent: string;
  methodRequest?: true;
}

function getWhitespaceAfterBlock(
  block: Block,
  nextBlock: Block,
  // If 'next' is a comment, the next non-comment block after 'next'.
  // Otherwise, 'next' itself.
  nextNonComment: Block,
  context: Context,
): "" | " " | "  " | "\n" | "\n\n" {
  if (block.kind === "import-block") {
    return nextBlock.kind === "token" && nextBlock.token.text === ""
      ? "\n"
      : "\n\n";
  }
  if (nextBlock.kind === "import-block") {
    return "\n\n";
  }

  const token = block.token;
  const next = nextBlock.token;
  const isRemovedKeyword =
    token.text === "removed" &&
    context.context === null &&
    nextNonComment.kind === "token" &&
    nextNonComment.token.text !== ".";

  // Update declaration-level context before any early comment returns so
  // comments immediately following 'const', '=', 'removed', or ';' never
  // skip state transitions.
  if (token.text === ";") {
    context.context = null;
  } else if (context.keywordTokens.constTokens.has(token)) {
    context.context = "const";
  } else if (token.text === "=" && context.context === "const") {
    context.context = "in-value";
  } else if (isRemovedKeyword) {
    context.context = "removed";
  }

  const topOfStack = (): IndentStackItem => context.indentStack.at(-1)!;

  const indentUnit = "  ";
  if (
    token.text === "{" ||
    token.text === "{|" ||
    (context.context === "in-value" && token.text === "[")
  ) {
    context.indentStack.push({
      indent: topOfStack().indent + indentUnit,
    });
  } else if (context.splitMethodParens.has(token)) {
    context.indentStack.push({
      indent: topOfStack().indent + indentUnit,
      methodRequest: true,
    });
  }

  let dedent: true | undefined;
  if (
    next.text === "}" ||
    next.text === "|}" ||
    (context.context === "in-value" && next.text === "]") ||
    (next.text === ")" && topOfStack().methodRequest)
  ) {
    context.indentStack.pop();
    dedent = true;
  }

  if (isComment(token)) {
    return oneOrTwoLineBreaks(token, next);
  } else if (
    token.text !== "{" &&
    next.text === "}" &&
    context.context !== "in-value"
  ) {
    return "\n";
  } else if (next.text === ")" && dedent) {
    return "\n";
  } else if (isComment(next)) {
    return getLastLineNumber(token) === next.line.lineNumber
      ? "  "
      : oneOrTwoLineBreaks(token, next);
  } else if (context.keywordTokens.streamTokens.has(token)) {
    return " ";
  } else if (next.text === "=") {
    return " ";
  } else if (
    (token.text === "[" && next.text === "]") ||
    (token.text === "{" && next.text === "}") ||
    (token.text === "{|" && next.text === "|}")
  ) {
    return "";
  } else if (["{", "{|"].includes(token.text)) {
    return "\n";
  } else if (token.text === "[") {
    return context.context === "in-value" ? "\n" : "";
  } else if (["*", ":"].includes(token.text)) {
    return " ";
  } else if (token.text === "(") {
    return context.splitMethodParens.has(token) ? "\n" : "";
  } else if (token.text === ")") {
    return next.text === "{" ? " " : "";
  } else if (token.text === ";") {
    return oneOrTwoLineBreaks(token, next);
  } else if (token.text === "}") {
    return [",", ";", ")"].includes(next.text)
      ? ""
      : oneOrTwoLineBreaks(token, next);
  } else if (token.text === ",") {
    return context.context === "removed" ? " " : "\n";
  } else if (token.text === "=") {
    return " ";
  } else if (context.keywordTokens.constTokens.has(token)) {
    return " ";
  } else if (isRemovedKeyword) {
    return nextNonComment.kind === "token" && nextNonComment.token.text === ";"
      ? ""
      : " ";
  } else if (
    context.context === "in-value" &&
    ["]", "}", "|}"].includes(next.text)
  ) {
    return "\n";
  } else if (
    /^[A-Za-z]/.test(token.text) &&
    !["(", ":", ",", ";", "|", ".", ")", "]", "?"].includes(next.text)
  ) {
    return " ";
  } else {
    return "";
  }
}

function shouldAddTrailingComma(
  first: Block,
  nextNonComment: Block,
  context: Context,
): boolean {
  return (
    first.kind !== "import-block" &&
    nextNonComment.kind !== "import-block" &&
    !blockIsComment(first) &&
    context.context === "in-value" &&
    ["]", "}", "|}"].includes(nextNonComment.token.text) &&
    !["[", "{", "{|", ","].includes(first.token.text)
  );
}

function getLastLineNumber(token: Token): number {
  return token.line.lineNumber + token.text.split("\n").length - 1;
}

function oneOrTwoLineBreaks(first: Token, second: Token): "\n" | "\n\n" {
  const firstLineNumber = getLastLineNumber(first);
  if (
    firstLineNumber < second.line.lineNumber - 1 &&
    (isComment(second) || /^[A-Za-z]/.test(second.text))
  ) {
    return "\n\n";
  } else {
    return "\n";
  }
}

function isComment(token: Token): boolean {
  return token.text.startsWith("//") || token.text.startsWith("/*");
}

function blockIsComment(block: Block): boolean {
  return block.kind === "token" && isComment(block.token);
}

function getBlockNewText(block: Block): string {
  return block.kind === "import-block" ? block.newBlock : block.newText;
}

function getStartPosition(block: Block): number {
  if (block.kind === "import-block") {
    return block.oldRange.start;
  } else {
    return block.token.position;
  }
}

function getEndPosition(block: Block): number {
  if (block.kind === "import-block") {
    return block.oldRange.end;
  } else {
    const { token } = block;
    return token.position + token.text.length;
  }
}

function normalizeToken(
  token: string,
  lastNonCommentToken: string,
  randomGenerator: RandomGenerator,
): string {
  if (token.startsWith("//")) {
    // Make sure there is a space between the double slash and the comment text.
    if (
      token.startsWith("// ") ||
      token.startsWith("/// ") ||
      token === "//" ||
      token === "///"
    ) {
      return token;
    } else if (token.startsWith("///")) {
      return "/// " + token.slice(3);
    } else {
      return "// " + token.slice(2);
    }
  } else if (token.startsWith("'") || token.startsWith('"')) {
    return normalizeStringLiteral(token);
  } else if (token === "?" && ["=", "("].includes(lastNonCommentToken)) {
    const randomNumber = Math.floor(randomGenerator() * 1_000_000);
    return String(randomNumber);
  } else {
    return token;
  }
}

function normalizeStringLiteral(token: string): string {
  const content = token.slice(1, -1);
  const chunks = content.match(/\\(?:\r\n|.)|[^\\]/gs) ?? [];
  if (token.startsWith("'") && token.includes('"')) {
    // Keep single quotes when the literal contains a double quote; unescape any
    // unnecessary `\"` while preserving `\'` and `\\`.
    const normalized = chunks.map((c) => (c === '\\"' ? '"' : c)).join("");
    return `'${normalized}'`;
  }
  // Otherwise normalize to double quotes and unescape any unnecessary `\'`.
  const normalized = chunks.map((c) => (c === "\\'" ? "'" : c)).join("");
  return `"${normalized}"`;
}

function collectKeywordTokens(
  blocks: readonly Block[],
  module: MutableModule,
): KeywordTokens {
  const streamTokens = new Set<Token>();
  const constTokens = new Set<Token>();

  for (const method of module.methods) {
    if (method.requestStreamToken) {
      streamTokens.add(method.requestStreamToken);
    }
    if (method.responseStreamToken) {
      streamTokens.add(method.responseStreamToken);
    }
  }
  for (const method of module.brokenMethods) {
    if (method.requestStreamToken) {
      streamTokens.add(method.requestStreamToken);
    }
    if (method.responseStreamToken) {
      streamTokens.add(method.responseStreamToken);
    }
  }

  if (module.constants.length > 0) {
    const tokenToBlockIndex = new Map<Token, number>();
    for (let i = 0; i < blocks.length; i++) {
      const b = blocks[i]!;
      if (b.kind === "token") {
        tokenToBlockIndex.set(b.token, i);
      }
    }
    for (const constant of module.constants) {
      const nameIdx = tokenToBlockIndex.get(constant.name);
      if (nameIdx === undefined) {
        continue;
      }
      let constIdx = nameIdx - 1;
      while (constIdx >= 0 && blockIsComment(blocks[constIdx]!)) {
        constIdx--;
      }
      const constBlock = blocks[constIdx];
      if (
        constBlock &&
        constBlock.kind === "token" &&
        constBlock.token.text === "const"
      ) {
        constTokens.add(constBlock.token);
      }
    }
  }

  return {
    streamTokens,
    constTokens,
  };
}

function collectSplitMethodParens(
  blocks: readonly Block[],
  module: MutableModule,
  keywordTokens: KeywordTokens,
): ReadonlySet<Token> {
  const splitParens = new Set<Token>();
  if (module.methods.length === 0) {
    return splitParens;
  }

  const tokenToBlockIndex = new Map<Token, number>();
  for (let i = 0; i < blocks.length; i++) {
    const b = blocks[i]!;
    if (b.kind === "token") {
      tokenToBlockIndex.set(b.token, i);
    }
  }

  for (const method of module.methods) {
    const nameIdx = tokenToBlockIndex.get(method.name);
    if (nameIdx === undefined) {
      continue;
    }
    let methodIdx = nameIdx - 1;
    while (methodIdx >= 0 && blockIsComment(blocks[methodIdx]!)) {
      methodIdx--;
    }
    if (methodIdx < 0) {
      continue;
    }

    let openParenIdx = nameIdx + 1;
    while (
      openParenIdx < blocks.length &&
      blockIsComment(blocks[openParenIdx]!)
    ) {
      openParenIdx++;
    }
    const openParenBlock = blocks[openParenIdx];
    if (
      !openParenBlock ||
      openParenBlock.kind !== "token" ||
      openParenBlock.token.text !== "("
    ) {
      continue;
    }

    let braceDepth = 0;
    let semiIdx = -1;
    for (let j = openParenIdx + 1; j < blocks.length; j++) {
      const b = blocks[j]!;
      if (b.kind !== "token" || isComment(b.token)) {
        continue;
      }
      const t = b.token.text;
      if (t === "{" || t === "{|") {
        braceDepth++;
      } else if (t === "}" || t === "|}") {
        braceDepth--;
      } else if (t === ";" && braceDepth === 0) {
        semiIdx = j;
        break;
      }
    }
    if (semiIdx < 0) {
      continue;
    }

    let candidate = getBlockNewText(blocks[methodIdx]!);
    const tempContext: Context = {
      context: null,
      indentStack: [{ indent: "" }],
      keywordTokens: keywordTokens,
      splitMethodParens: EMPTY_TOKEN_SET,
    };
    for (let i = methodIdx + 1; i <= semiIdx; i++) {
      const block = blocks[i - 1]!;
      const next = blocks[i]!;
      let nextNonComment = next;
      for (let j = i; j <= semiIdx; j++) {
        const b = blocks[j]!;
        if (!blockIsComment(b)) {
          nextNonComment = b;
          break;
        }
      }
      let sep = shouldAddTrailingComma(block, nextNonComment, tempContext)
        ? ","
        : "";
      sep += getWhitespaceAfterBlock(block, next, nextNonComment, tempContext);
      const topOfStack = tempContext.indentStack.at(-1)!;
      if (sep.endsWith("\n")) {
        sep += topOfStack.indent;
      }
      candidate += sep + getBlockNewText(next);
    }

    if (candidate.includes("\n") || candidate.length > MAX_LINE_LENGTH) {
      splitParens.add(openParenBlock.token);
    }
  }

  return splitParens;
}

/**
 * Converts the constant variants spelled with the legacy UPPERCASE format to
 * the preferred lowercase format.
 * The enum must not be declared in an external dependency.
 */
function convertLegacyVariantNames(resolvedModule: Module): {
  newSourceCode: string;
} {
  const legacyTokens: Token[] = [];
  const isEligibleEnum = (record: Record): boolean =>
    record.recordType === "enum" &&
    !record.name.line.modulePath.startsWith("@");
  const collectInDoc = (doc: Doc): void => {
    for (const piece of doc.pieces) {
      if (piece.kind !== "reference") continue;
      const { referee } = piece;
      if (
        referee?.kind === "field" &&
        !referee.field.unresolvedType &&
        isEligibleEnum(referee.record) &&
        /^[A-Z]/.test(referee.field.name.text)
      ) {
        const { token } = piece.nameParts.at(-1)!;
        legacyTokens.push(token);
      }
    }
  };
  const collectInValue = (value: Value): void => {
    switch (value.kind) {
      case "array": {
        return value.items.forEach(collectInValue);
      }
      case "object": {
        return Object.values(value.entries).forEach((val) => {
          collectInValue(val.value);
        });
      }
      case "literal": {
        if (
          value.type &&
          value.type.kind === "enum" &&
          isEligibleEnum(value.type.enum) &&
          /^['"][A-Z]/.test(value.token.text)
        ) {
          legacyTokens.push(value.token);
        }
      }
    }
  };
  const collect = (declaration: Declaration, inEligibleEnum: boolean): void => {
    // First, collect tokens from doc references.
    switch (declaration.kind) {
      case "constant":
      case "field":
      case "method":
      case "record": {
        collectInDoc(declaration.doc);
      }
    }
    switch (declaration.kind) {
      case "constant": {
        return collectInValue(declaration.value);
      }
      case "field": {
        if (
          inEligibleEnum &&
          !declaration.unresolvedType &&
          /^[A-Z]/.test(declaration.name.text)
        ) {
          legacyTokens.push(declaration.name);
        }
        break;
      }
      case "record": {
        const isEligible = isEligibleEnum(declaration);
        declaration.declarations.forEach((decl) => collect(decl, isEligible));
      }
    }
  };
  for (const declaration of resolvedModule.declarations) {
    const inEligibleEnum = false;
    collect(declaration, inEligibleEnum);
  }

  const oldSourceCode = resolvedModule.sourceCode;
  if (legacyTokens.length === 0) {
    return { newSourceCode: oldSourceCode };
  }
  legacyTokens.sort((a, b) => a.position - b.position);

  const fragments: string[] = [];
  let lastPosition = 0;
  for (const legacyToken of legacyTokens) {
    if (legacyToken.position < lastPosition) {
      continue;
    }
    fragments.push(oldSourceCode.slice(lastPosition, legacyToken.position));
    fragments.push(legacyToken.text.toLowerCase());
    lastPosition = legacyToken.position + legacyToken.text.length;
  }
  fragments.push(oldSourceCode.slice(lastPosition));
  return {
    newSourceCode: fragments.join(""),
  };
}
