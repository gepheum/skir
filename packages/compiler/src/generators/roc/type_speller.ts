import {
  type RecordKey,
  type RecordLocation,
  type ResolvedType,
} from "skir-internal";
import { modulePathToImportAlias, toRocStringLiteral } from "./naming.js";

export class TypeSpeller {
  constructor(
    private readonly recordMap: ReadonlyMap<RecordKey, RecordLocation>,
    private readonly allTypeNames: ReadonlyMap<RecordKey, string>,
    private readonly currentModulePath: string,
    private readonly importedModulePaths: Set<string>,
    private readonly markUsesSkir: () => void,
    private readonly markUsesSkirInternal: () => void,
  ) {}

  getRecordRef(key: RecordKey): string {
    const loc = this.recordMap.get(key)!;
    const typeName = this.allTypeNames.get(key)!;
    if (loc.modulePath === this.currentModulePath) {
      return typeName;
    }
    this.importedModulePaths.add(loc.modulePath);
    return `${modulePathToImportAlias(loc.modulePath)}.${typeName}`;
  }

  getRocType(
    type: ResolvedType,
    options?: { hardRecursive?: boolean },
  ): string {
    switch (type.kind) {
      case "primitive":
        switch (type.primitive) {
          case "bool":
            return "Bool";
          case "int32":
            return "I32";
          case "int64":
            return "I64";
          case "hash64":
            return "U64";
          case "float32":
            return "F32";
          case "float64":
            return "F64";
          case "timestamp":
            this.markUsesSkir();
            return "Skir.Timestamp";
          case "string":
            return "Str";
          case "bytes":
            return "List(U8)";
        }
        break;
      case "optional":
        this.markUsesSkir();
        return `Skir.Option(${this.getRocType(type.other)})`;
      case "array":
        return `List(${this.getRocType(type.item)})`;
      case "record": {
        const ref = this.getRecordRef(type.key);
        if (options?.hardRecursive) {
          this.markUsesSkir();
          return `Skir.Recursive(${ref})`;
        }
        return ref;
      }
    }
  }

  getDefaultExpr(
    type: ResolvedType,
    options?: { hardRecursive?: boolean },
  ): string {
    switch (type.kind) {
      case "primitive":
        switch (type.primitive) {
          case "bool":
            return "False";
          case "int32":
          case "int64":
          case "hash64":
            return "0";
          case "float32":
          case "float64":
            return "0.0";
          case "timestamp":
            this.markUsesSkir();
            return "Skir.Timestamp.epoch";
          case "string":
            return '""';
          case "bytes":
            return "[]";
        }
        break;
      case "optional":
        return "None";
      case "array":
        return "[]";
      case "record": {
        if (options?.hardRecursive) {
          this.markUsesSkir();
          return "Skir.Recursive.default()";
        }
        const ref = this.getRecordRef(type.key);
        return `${ref}.default`;
      }
    }
  }

  getSerializerExpr(
    type: ResolvedType,
    options?: { hardRecursive?: boolean; lazyRecords?: boolean },
  ): string {
    switch (type.kind) {
      case "primitive":
        this.markUsesSkir();
        return `Skir.${type.primitive}_serializer()`;
      case "optional":
        this.markUsesSkir();
        return `Skir.optional_serializer(${this.getSerializerExpr(type.other, { lazyRecords: options?.lazyRecords })})`;
      case "array": {
        const itemSer = this.getSerializerExpr(type.item, {
          lazyRecords: options?.lazyRecords,
        });
        if (type.key) {
          this.markUsesSkirInternal();
          const keyPath = type.key.path.map((p) => p.name.text).join(".");
          return `SkirInternal.keyed_array_serializer(${itemSer}, ${toRocStringLiteral(keyPath)})`;
        }
        this.markUsesSkir();
        return `Skir.array_serializer(${itemSer})`;
      }
      case "record": {
        const ref = this.getRecordRef(type.key);
        if (options?.hardRecursive) {
          this.markUsesSkirInternal();
          return `SkirInternal.recursive_serializer(|| ${ref}.serializer())`;
        }
        if (options?.lazyRecords) {
          this.markUsesSkirInternal();
          return `SkirInternal.lazy_serializer(|| ${ref}.serializer())`;
        }
        return `${ref}.serializer()`;
      }
    }
  }

  getEqExpr(
    type: ResolvedType,
    lhsExpr: string,
    rhsExpr: string,
    options?: { hardRecursive?: boolean },
  ): string {
    if (options?.hardRecursive && type.kind === "record") {
      this.markUsesSkirInternal();
      const ref = this.getRecordRef(type.key);
      return `SkirInternal.recursive_eq(${lhsExpr}, ${rhsExpr}, || ${ref}.default)`;
    }
    if (type.kind === "primitive") {
      if (type.primitive === "float32") {
        this.markUsesSkirInternal();
        return `SkirInternal.float32_eq(${lhsExpr}, ${rhsExpr})`;
      }
      if (type.primitive === "float64") {
        this.markUsesSkirInternal();
        return `SkirInternal.float64_eq(${lhsExpr}, ${rhsExpr})`;
      }
    }
    return `${lhsExpr} == ${rhsExpr}`;
  }

  getHashExpr(
    type: ResolvedType,
    valExpr: string,
    hasherExpr: string,
    options?: { hardRecursive?: boolean },
  ): string {
    if (options?.hardRecursive && type.kind === "record") {
      this.markUsesSkirInternal();
      const ref = this.getRecordRef(type.key);
      return `SkirInternal.recursive_hash(${valExpr}, ${hasherExpr}, || ${ref}.default)`;
    }
    switch (type.kind) {
      case "primitive":
        switch (type.primitive) {
          case "bool":
            return `Hasher.write_bool(${hasherExpr}, ${valExpr})`;
          case "int32":
            return `Hasher.write_i32(${hasherExpr}, ${valExpr})`;
          case "int64":
            return `Hasher.write_i64(${hasherExpr}, ${valExpr})`;
          case "hash64":
            return `Hasher.write_u64(${hasherExpr}, ${valExpr})`;
          case "float32":
            return `Hasher.write_f32(${hasherExpr}, ${valExpr})`;
          case "float64":
            return `Hasher.write_f64(${hasherExpr}, ${valExpr})`;
          case "string":
            return `Hasher.write_str(${hasherExpr}, ${valExpr})`;
          case "bytes":
            return `Hasher.write_bytes(${hasherExpr}, ${valExpr})`;
          case "timestamp":
            this.markUsesSkir();
            return `Skir.Timestamp.to_hash(${valExpr}, ${hasherExpr})`;
        }
        break;
      case "optional":
        this.markUsesSkir();
        return `Skir.Option.to_hash(${valExpr}, ${hasherExpr})`;
      case "array":
        return `List.to_hash(${valExpr}, ${hasherExpr})`;
      case "record": {
        const ref = this.getRecordRef(type.key);
        return `${ref}.to_hash(${valExpr}, ${hasherExpr})`;
      }
    }
  }
}
