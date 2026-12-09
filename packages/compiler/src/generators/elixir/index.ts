import type {
  CodeGenerator,
  Field,
  Module,
  RecordKey,
  RecordLocation,
  ResolvedType,
} from "skir-internal";
import { z } from "zod";
import {
  atom,
  functionIdentifier,
  identifier,
  literal,
  moduleInfo,
  type ModuleInfo,
  pascal,
  string,
} from "./naming.js";

const PRIMITIVES = new Set([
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

const INTERNAL_FIELDS = new Set(["__struct__", "__skir_unknown_fields__"]);

const RESERVED_RECORD_FUNCTIONS = new Set([
  "new",
  "partial",
  "default",
  "schema",
  "type",
  "to_json",
  "to_json!",
  "from_json",
  "from_json!",
  "encode_json",
  "encode_json!",
  "decode_json",
  "decode_json!",
  "encode",
  "encode!",
  "decode",
  "decode!",
]);

const NAMESPACE_REGEX = /^[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)*$/;

const Config = z.strictObject({
  namespace: z.string().regex(NAMESPACE_REGEX).optional(),
});

export type Config = z.infer<typeof Config>;

interface ElixirRecordLocation extends RecordLocation {
  readonly elixirName: string;
}

class ElixirCodeGenerator implements CodeGenerator<Config> {
  readonly id = "skir-elixir-gen";
  readonly configType = Config;

  generateCode(input: CodeGenerator.Input<Config>): CodeGenerator.Output {
    return generateElixirCode(input);
  }
}

export const GENERATOR: CodeGenerator<Config> = new ElixirCodeGenerator();

export function generateElixirCode(
  input: CodeGenerator.Input<Config>,
): CodeGenerator.Output {
  const config = (input.config ?? {}) as Record<string, unknown>;
  for (const key of Object.keys(config)) {
    if (key !== "namespace") {
      throw new Error(`Unknown generator config: ${key}`);
    }
  }
  const namespace =
    (config.namespace as string | undefined) ?? "Skir.Generated";
  if (typeof namespace !== "string" || !NAMESPACE_REGEX.test(namespace)) {
    throw new Error("Invalid Elixir namespace");
  }
  if (!(input.recordMap instanceof Map)) {
    throw new Error("Expected a resolved recordMap");
  }

  const modules = [...input.modules].sort((a, b) =>
    a.path < b.path ? -1 : a.path > b.path ? 1 : 0,
  );
  const locations = new Map<RecordKey, ElixirRecordLocation>();
  const moduleNames = new Map<string, ModuleInfo>();
  const paths = new Set<string>();
  const names = new Set<string>();

  for (const mod of modules) {
    const info = moduleInfo(mod.path, namespace);
    claim(paths, info.path, "output path");
    claim(names, info.name, "module");
    moduleNames.set(mod.path, info);
    for (const loc of mod.records) {
      if (loc.modulePath !== mod.path) {
        throw new Error(`Record/module path mismatch: ${loc.record.key}`);
      }
      if (!loc.recordAncestors.length) {
        throw new Error("Record ancestor chain is empty");
      }
      const name = `${info.name}.${loc.recordAncestors
        .map((r) => pascal(r.name.text))
        .join(".")}`;
      claim(names, name, "module");
      if (locations.has(loc.record.key)) {
        throw new Error(`Duplicate record key: ${loc.record.key}`);
      }
      locations.set(loc.record.key, { ...loc, elixirName: name });
    }
  }

  const lookup = (key: RecordKey): ElixirRecordLocation => {
    const loc = locations.get(key);
    if (!loc || !input.recordMap.has(key)) {
      throw new Error(`Unresolved or missing record: ${key}`);
    }
    return loc;
  };

  const spellType = (t: ResolvedType | undefined): string => {
    if (!t) throw new Error("Unresolved field or declaration type");
    switch (t.kind) {
      case "primitive":
        if (!PRIMITIVES.has(t.primitive)) {
          throw new Error(`Unsupported primitive: ${t.primitive}`);
        }
        return `:${t.primitive}`;
      case "record":
        return `{:record, ${lookup(t.key).elixirName}}`;
      case "optional":
        return `{:optional, ${spellType(t.other)}}`;
      case "array": {
        const keyExtractor =
          t.key?.path?.map((p) => p.name.text).join(".") || "";
        return keyExtractor
          ? `{:array, ${spellType(t.item)}, ${string(keyExtractor)}}`
          : `{:array, ${spellType(t.item)}}`;
      }
      default: {
        const unknownKind = (t as { kind?: unknown }).kind;
        throw new Error(
          `Unsupported resolved type kind: ${String(unknownKind)}`,
        );
      }
    }
  };

  const spellSpec = (t: ResolvedType | undefined): string => {
    spellType(t);
    const resolved = t!;
    switch (resolved.kind) {
      case "primitive":
        switch (resolved.primitive) {
          case "bool":
            return "boolean()";
          case "int32":
          case "int64":
          case "hash64":
          case "timestamp":
            return "integer()";
          case "float32":
          case "float64":
            return "Skir.float_value()";
          case "string":
            return "String.t()";
          case "bytes":
            return "binary()";
        }
        break;
      case "array":
        return `[${spellSpec(resolved.item)}]`;
      case "optional":
        return `nil | ${spellSpec(resolved.other)}`;
      case "record": {
        const loc = lookup(resolved.key);
        return loc.record.recordType === "enum"
          ? `${loc.elixirName}.t()`
          : `${loc.elixirName}.t() | :skir_default`;
      }
    }
    throw new Error("Cannot spell type");
  };

  function orderedFields(loc: ElixirRecordLocation): Field[] {
    return [...loc.record.fields].sort((a, b) => a.number - b.number);
  }

  function validateRecord(loc: ElixirRecordLocation): void {
    const r = loc.record;
    if (r.recordType !== "struct" && r.recordType !== "enum") {
      throw new Error(`Unknown record kind: ${String(r.recordType)}`);
    }
    const fieldNames = new Set<string>();
    const fieldNumbers = new Set<number>();
    for (const f of r.fields) {
      const n = identifier(f.name.text);
      if (
        INTERNAL_FIELDS.has(n) ||
        (r.recordType === "enum" && n === "unknown")
      ) {
        throw new Error(`Reserved name: ${n}`);
      }
      claim(fieldNames, n, "field name");
      if (
        !Number.isSafeInteger(f.number) ||
        f.number < (r.recordType === "enum" ? 1 : 0) ||
        f.number > 0x7fffffff
      ) {
        throw new Error(`Invalid field number: ${f.number}`);
      }
      claim(fieldNumbers, f.number, "field number");
      if (f.type) {
        spellType(f.type);
      } else if (r.recordType === "struct") {
        throw new Error(`Unresolved field type: ${r.key}.${f.name.text}`);
      }
    }
    const removed = new Set<number>();
    for (const number of r.removedNumbers) {
      if (
        !Number.isSafeInteger(number) ||
        number < (r.recordType === "enum" ? 1 : 0) ||
        number > 0x7fffffff ||
        fieldNumbers.has(number)
      ) {
        throw new Error(`Invalid removed field number: ${number}`);
      }
      claim(removed, number, "removed field number");
    }
    const expectedSlots =
      r.recordType === "struct"
        ? Math.max(-1, ...fieldNumbers, ...removed) + 1
        : 0;
    if (r.numSlotsInclRemovedNumbers !== expectedSlots) {
      throw new Error(`Invalid slot count for ${r.key}`);
    }
  }

  for (const loc of locations.values()) {
    validateRecord(loc);
  }

  // Detect direct and mutual struct-field cycles: a struct field `S.f : T` is
  // recursive iff `T` is a struct that can reach `S` via direct struct fields.
  const canReachStruct = (
    fromKey: RecordKey,
    targetKey: RecordKey,
  ): boolean => {
    const visited = new Set<RecordKey>();
    const stack: RecordKey[] = [fromKey];
    while (stack.length > 0) {
      const cur = stack.pop()!;
      if (cur === targetKey) return true;
      if (visited.has(cur)) continue;
      visited.add(cur);
      const curLoc = lookup(cur);
      if (curLoc.record.recordType !== "struct") continue;
      for (const f of curLoc.record.fields) {
        if (f.type?.kind === "record") {
          const nextLoc = lookup(f.type.key);
          if (nextLoc.record.recordType === "struct") {
            stack.push(f.type.key);
          }
        }
      }
    }
    return false;
  };

  const isRecursiveField = (
    ownerKey: RecordKey,
    fieldType: ResolvedType | undefined,
  ): boolean => {
    if (fieldType?.kind !== "record") return false;
    const targetLoc = lookup(fieldType.key);
    if (targetLoc.record.recordType !== "struct") return false;
    return canReachStruct(fieldType.key, ownerKey);
  };

  let defaultBudget = 0;
  const defaultExpr = (
    t: ResolvedType,
    ownerKey: RecordKey | undefined,
  ): string => {
    if (++defaultBudget > 100_000) {
      throw new Error(
        "Expanded defaults are too large; introduce optional fields to bound the schema",
      );
    }
    spellType(t);
    switch (t.kind) {
      case "optional":
        return "nil";
      case "array":
        return "[]";
      case "primitive":
        switch (t.primitive) {
          case "bool":
            return "false";
          case "string":
            return '""';
          case "bytes":
            return "<<>>";
          case "float32":
          case "float64":
            return "0.0";
          default:
            return "0";
        }
      case "record": {
        const loc = lookup(t.key);
        if (loc.record.recordType === "enum") return ":unknown";
        if (ownerKey !== undefined && canReachStruct(t.key, ownerKey)) {
          return ":skir_default";
        }
        const fields = orderedFields(loc).map(
          (f) =>
            `${atom(identifier(f.name.text))} => ${defaultExpr(f.type!, t.key)}`,
        );
        return `%{${[
          `:__struct__ => ${loc.elixirName}`,
          ...fields,
          ":__skir_unknown_fields__ => %{}",
        ].join(", ")}}`;
      }
    }
  };

  const buildKeyedPath = (t: ResolvedType & { kind: "array" }): string => {
    if (!t.key) return "";
    const steps: string[] = [];
    let currentType: ResolvedType = t.item;
    for (const part of t.key.path) {
      const stepAtom = atom(identifier(part.name.text));
      if (currentType.kind === "record") {
        const recLoc = lookup(currentType.key);
        if (recLoc.record.recordType === "struct") {
          const matchedField = recLoc.record.fields.find(
            (f) => f.name.text === part.name.text,
          );
          if (matchedField?.type) {
            if (isRecursiveField(recLoc.record.key, matchedField.type)) {
              const targetLoc = lookup(
                (matchedField.type as { kind: "record"; key: RecordKey }).key,
              );
              steps.push(`{${stepAtom}, ${targetLoc.elixirName}}`);
            } else {
              steps.push(stepAtom);
            }
            currentType = matchedField.type;
            continue;
          }
        }
      }
      steps.push(stepAtom);
    }
    return steps.join(", ");
  };

  function recordCode(loc: ElixirRecordLocation): string {
    const r = loc.record;
    const fields = orderedFields(loc);
    const lines = [
      `defmodule ${loc.elixirName} do`,
      `  @moduledoc ${string(r.doc?.text || `Generated from ${loc.modulePath}:${r.name.text}`)}`,
    ];

    const recordFunctions = new Set<string>(RESERVED_RECORD_FUNCTIONS);

    if (r.recordType === "struct") {
      const defs = fields.map((f) => {
        defaultBudget = 0;
        return `{${atom(identifier(f.name.text))}, ${defaultExpr(f.type!, r.key)}}`;
      });
      lines.push(
        `  defstruct [${[...defs, "{:__skir_unknown_fields__, %{}}"].join(", ")}]`,
      );
      lines.push(
        `  @type t :: %__MODULE__{${[
          ...fields.map(
            (f) => `${atom(identifier(f.name.text))} => (${spellSpec(f.type)})`,
          ),
          ":__skir_unknown_fields__ => map()",
        ].join(", ")}}`,
      );
      if (fields.length > 0) {
        lines.push(
          "  @spec new(map() | keyword()) :: t()",
          "  def new(attrs), do: Skir.new_struct!(__MODULE__, attrs)",
        );
      } else {
        lines.push(
          "  @spec new(map() | keyword()) :: t()",
          "  def new(attrs \\\\ %{}), do: Skir.new_struct!(__MODULE__, attrs)",
        );
      }
      lines.push(
        "  @spec partial(map() | keyword()) :: t()",
        "  def partial(attrs \\\\ %{}), do: Skir.partial_struct!(__MODULE__, attrs)",
        "  @spec default() :: t()",
        "  def default(), do: %__MODULE__{}",
      );
    } else {
      const variants = fields.map((f) =>
        f.type
          ? `{${atom(identifier(f.name.text))}, (${spellSpec(f.type)})}`
          : atom(identifier(f.name.text)),
      );
      lines.push(
        `  @type t :: ${[":unknown", "{:unknown, Skir.Unknown.t()}", ...variants].join(" | ")}`,
      );
      lines.push("  @spec default() :: t()", "  def default(), do: :unknown");
    }

    const reflectionId = `${loc.modulePath}:${loc.recordAncestors
      .map((a) => a.name.text)
      .join(".")}`;
    lines.push(
      "  @doc false",
      "  def schema() do",
      `    %{kind: :${r.recordType}, module: __MODULE__, key: ${string(reflectionId)}, doc: ${string(r.doc?.text || "")},`,
      `      slots: ${r.numSlotsInclRemovedNumbers}, removed: ${literal([...r.removedNumbers].sort((a, b) => a - b))},`,
    );

    const entries = fields.map((f) => {
      const path =
        f.type?.kind === "array" && f.type.key ? buildKeyedPath(f.type) : "";
      const recFlag =
        r.recordType === "struct" && isRecursiveField(r.key, f.type)
          ? ", recursive: true"
          : "";
      return `%{name: ${atom(identifier(f.name.text))}, json_name: ${string(f.name.text)}, number: ${f.number}, doc: ${string(f.doc?.text || "")}, type: ${f.type ? spellType(f.type) : "nil"}, key_path: [${path}]${recFlag}}`;
    });
    lines.push(`      fields: [${entries.join(",\n        ")}]}`, "  end");
    lines.push(
      "  @spec type() :: Skir.type()",
      "  def type(), do: {:record, __MODULE__}",
    );

    for (const name of [
      "to_json",
      "from_json",
      "encode_json",
      "decode_json",
      "encode",
      "decode",
    ]) {
      for (const bang of ["", "!"]) {
        const returnType = bang
          ? name.startsWith("encode")
            ? "binary()"
            : "term()"
          : "{:ok, term()} | {:error, Skir.Error.t()}";
        lines.push(
          `  @spec ${name}${bang}(term(), keyword()) :: ${returnType}`,
          `  def ${name}${bang}(value, opts \\\\ []), do: Skir.${name}${bang}(type(), value, opts)`,
        );
      }
    }

    for (const f of fields) {
      if (f.type?.kind !== "array" || !f.type.key) continue;
      const name = identifier(f.name.text);
      const indexFn = `index_${name}`;
      recordFunctions.add(indexFn);
      const path = buildKeyedPath(f.type);
      lines.push(
        `  @doc "Builds a map index for ${name}; when duplicate keys exist, the last item wins."`,
        `  def ${indexFn}(value), do: Skir.index_by(Map.fetch!(value, ${atom(name)}), [${path}])`,
      );
    }

    if (r.recordType === "struct") {
      for (const f of fields) {
        if (!isRecursiveField(r.key, f.type)) continue;
        const name = identifier(f.name.text);
        const unwrapFn = `unwrap_${name}`;
        if (recordFunctions.has(unwrapFn)) continue;
        recordFunctions.add(unwrapFn);
        const targetLoc = lookup(
          (f.type as { kind: "record"; key: RecordKey }).key,
        );
        lines.push(
          `  @doc "Unwraps recursive field ${name}, resolving :skir_default to ${targetLoc.elixirName}.default()."`,
          `  @spec ${unwrapFn}(t()) :: ${targetLoc.elixirName}.t()`,
          `  def ${unwrapFn}(value), do: Skir.unwrap_recursive(Map.fetch!(value, ${atom(name)}), ${targetLoc.elixirName})`,
        );
      }
    }

    lines.push("end", "");
    return lines.join("\n");
  }

  function moduleCode(mod: Module, info: ModuleInfo): string {
    const lines = ["# Generated by skir-elixir-gen. DO NOT EDIT.", ""];
    for (const loc of [...mod.records].sort((a, b) =>
      lookup(a.record.key).elixirName.localeCompare(
        lookup(b.record.key).elixirName,
        "en",
      ),
    )) {
      lines.push(recordCode(lookup(loc.record.key)));
    }
    lines.push(
      `defmodule ${info.name} do`,
      '  @moduledoc "Constants and method descriptors for this Skir source file."',
    );
    const functions = new Set<string>();
    const hasMethodsList = mod.methods.length > 0;
    if (hasMethodsList) {
      functions.add("methods");
    }

    for (const c of mod.constants) {
      if (!c.type || c.valueAsDenseJson === undefined) {
        throw new Error(`Unresolved constant: ${c.name.text}`);
      }
      const n = `${identifier(c.name.text)}_const`;
      claim(functions, n, "function name");
      lines.push(
        `  @doc ${string(c.doc?.text || c.name.text)}`,
        `  @spec ${n}() :: ${spellSpec(c.type)}`,
        `  def ${n}(), do: Skir.from_json!(${spellType(c.type)}, ${literal(c.valueAsDenseJson)}, max_nodes: 10_000_000, max_bytes: 67_108_864, max_collection_length: 1_000_000)`,
      );
    }

    const methodFns: string[] = [];
    for (const m of mod.methods) {
      const base = identifier(m.name.text);
      const n = `${base}_method`;
      claim(functions, n, "function name");
      if (
        !Number.isSafeInteger(m.number) ||
        m.number < 0 ||
        m.number > 0xffffffff
      ) {
        throw new Error(`Invalid method number: ${m.number}`);
      }
      const methodModule =
        m.requestStream && m.responseStream
          ? "Skir.BidiStreamingMethod"
          : m.requestStream
            ? "Skir.RequestStreamingMethod"
            : m.responseStream
              ? "Skir.ResponseStreamingMethod"
              : "Skir.Method";
      methodFns.push(n);
      lines.push(
        `  @doc ${string(m.doc?.text || m.name.text)}`,
        `  @spec ${n}() :: ${methodModule}.t()`,
        `  def ${n}(), do: %${methodModule}{name: ${string(m.name.text)}, number: ${m.number}, doc: ${string(m.doc?.text || "")}, request: ${spellType(m.requestType)}, response: ${spellType(m.responseType)}}`,
      );
      if (!m.requestStream && !m.responseStream) {
        const add = `add_${base}`;
        claim(functions, add, "function name");
        const handlerType = `${base}_handler`;
        let invokeName = functionIdentifier(m.name.text);
        if (invokeName === "methods") {
          invokeName = "methods_";
        }
        claim(functions, invokeName, "function name");
        lines.push(
          `  @doc "Register a handler for ${m.name.text} on a Skir.RPC.Service."`,
          `  @type ${handlerType} :: (${spellSpec(m.requestType)}, term() -> {:ok, ${spellSpec(m.responseType)}} | {:error, Skir.RPC.ServiceError.t() | Skir.RPC.UnknownError.t()})`,
          `  @spec ${add}(Skir.RPC.Service.t(), ${handlerType}()) :: Skir.RPC.Service.t()`,
          `  def ${add}(service, handler), do: Skir.RPC.Service.add_method(service, ${n}(), handler)`,
          `  @doc "Invoke ${m.name.text} through a Skir.RPC.ServiceClient."`,
          `  @spec ${invokeName}(Skir.RPC.ServiceClient.t(), ${spellSpec(m.requestType)}, keyword()) :: {:ok, ${spellSpec(m.responseType)}} | {:error, Skir.RPC.RpcError.t()}`,
          `  def ${invokeName}(client, request, opts \\\\ []), do: Skir.RPC.ServiceClient.invoke(client, ${n}(), request, opts)`,
          `  @doc "Invoke ${m.name.text}; raise Skir.RPC.RpcError on failure."`,
          `  @spec ${invokeName}!(Skir.RPC.ServiceClient.t(), ${spellSpec(m.requestType)}, keyword()) :: ${spellSpec(m.responseType)}`,
          `  def ${invokeName}!(client, request, opts \\\\ []), do: Skir.RPC.ServiceClient.invoke!(client, ${n}(), request, opts)`,
        );
      }
    }

    if (methodFns.length) {
      lines.push(
        '  @doc "All SkirRPC methods declared in this source file."',
        "  @spec methods() :: [Skir.AnyMethod.t()]",
        `  def methods(), do: [${methodFns.map((n) => `${n}()`).join(", ")}]`,
      );
    }

    lines.push("end", "");
    return lines.join("\n");
  }

  return {
    files: modules
      .filter((m) => m.records.length || m.constants.length || m.methods.length)
      .map((m) => ({
        path: moduleNames.get(m.path)!.path,
        code: moduleCode(m, moduleNames.get(m.path)!),
      })),
  };
}

function claim<T>(set: Set<T>, value: T, kind: string): void {
  if (set.has(value)) throw new Error(`${kind} collision: ${String(value)}`);
  set.add(value);
}
