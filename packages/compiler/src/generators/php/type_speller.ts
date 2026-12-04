import type { RecordKey, RecordLocation, ResolvedType } from "skir-internal";
import { getFullPhpClassName, toStructPropertyName } from "./naming.js";

export class TypeSpeller {
  constructor(
    readonly recordMap: ReadonlyMap<RecordKey, RecordLocation>,
    private readonly currentModulePath: string,
    private readonly namespacePrefix?: string,
  ) {}

  getRecordClass(key: RecordKey): string {
    const loc = this.recordMap.get(key)!;
    return getFullPhpClassName(
      loc,
      this.currentModulePath,
      this.namespacePrefix,
    );
  }

  /**
   * Native PHP type hint (for parameters, properties, and return types).
   */
  getPhpType(type: ResolvedType, forInput = false, isKeyType = false): string {
    switch (type.kind) {
      case "primitive":
        switch (type.primitive) {
          case "bool":
            return "bool";
          case "int32":
          case "int64":
            return "int";
          case "hash64":
            return "string";
          case "float32":
          case "float64":
            return "float";
          case "timestamp":
            return "\\SkirClient\\Timestamp";
          case "string":
            return "string";
          case "bytes":
            return "\\SkirClient\\ByteString";
        }
        break;
      case "optional": {
        const inner = this.getPhpType(type.other, forInput, isKeyType);
        if (inner.includes("|")) {
          return `${inner}|null`;
        }
        return `?${inner}`;
      }
      case "array":
        if (type.key) {
          return forInput
            ? "array|\\SkirClient\\KeyedItems"
            : "\\SkirClient\\KeyedItems";
        }
        return "array";
      case "record": {
        const cls = this.getRecordClass(type.key);
        if (isKeyType) {
          const loc = this.recordMap.get(type.key)!;
          if (loc.record.recordType === "enum") {
            return `${cls}_Kind`;
          }
        }
        return cls;
      }
    }
  }

  /**
   * Detailed PHPDoc type annotation for PHPStan level 8.
   */
  getPhpDocType(
    type: ResolvedType,
    forInput = false,
    isKeyType = false,
  ): string {
    switch (type.kind) {
      case "primitive":
        return this.getPhpType(type, forInput, isKeyType);
      case "optional": {
        const inner = this.getPhpDocType(type.other, forInput, isKeyType);
        return `${inner}|null`;
      }
      case "array": {
        const itemDoc = this.getPhpDocType(type.item, false);
        if (type.key) {
          const keyDoc = this.getPhpDocType(type.key.keyType, false, true);
          return forInput
            ? `list<${itemDoc}>|\\SkirClient\\KeyedItems<${itemDoc}, ${keyDoc}>`
            : `\\SkirClient\\KeyedItems<${itemDoc}, ${keyDoc}>`;
        }
        return `list<${itemDoc}>`;
      }
      case "record":
        return this.getPhpType(type, forInput, isKeyType);
    }
  }

  getDefaultExpression(type: ResolvedType): string {
    switch (type.kind) {
      case "primitive":
        switch (type.primitive) {
          case "bool":
            return "false";
          case "int32":
          case "int64":
            return "0";
          case "hash64":
            return '"0"';
          case "float32":
          case "float64":
            return "0.0";
          case "timestamp":
            return "\\SkirClient\\Timestamp::unixEpoch()";
          case "string":
            return '""';
          case "bytes":
            return "\\SkirClient\\ByteString::empty()";
        }
        break;
      case "optional":
        return "null";
      case "array":
        if (type.key) {
          return "\\SkirClient\\KeyedItems::empty()";
        }
        return "[]";
      case "record": {
        const loc = this.recordMap.get(type.key)!;
        const cls = this.getRecordClass(type.key);
        return loc.record.recordType === "enum"
          ? `${cls}::unknown()`
          : `${cls}::default()`;
      }
    }
  }

  getKeyChainExpression(
    arrayType: Extract<ResolvedType, { kind: "array" }>,
    itemVar: string,
  ): string {
    let expr = itemVar;
    for (const p of arrayType.key!.path) {
      const prop = toStructPropertyName(p.name.text);
      expr = `${expr}->${prop}`;
    }
    return expr;
  }

  getKeyedArrayKeySpecExpression(
    arrayType: Extract<ResolvedType, { kind: "array" }>,
  ): string {
    const key = arrayType.key!;
    const itemType = this.getPhpType(arrayType.item);
    const keyType = this.getPhpType(key.keyType, false, true);
    const keyExpr = this.getKeyChainExpression(arrayType, "$it");
    const keyChain = key.path.map((n) => n.name.text).join(".");
    const itemDef = this.getDefaultExpression(arrayType.item);
    const specKey = `${itemType}|${keyChain}`;
    return `\\SkirClient\\KeyedItems::keySpec(${JSON.stringify(specKey)}, static fn(${itemType} $it): ${keyType} => ${keyExpr}, ${itemDef})`;
  }

  getSerializerExpression(type: ResolvedType): string {
    switch (type.kind) {
      case "primitive":
        switch (type.primitive) {
          case "bool":
            return "\\SkirClient\\Serializers::bool()";
          case "int32":
            return "\\SkirClient\\Serializers::int32()";
          case "int64":
            return "\\SkirClient\\Serializers::int64()";
          case "hash64":
            return "\\SkirClient\\Serializers::hash64()";
          case "float32":
            return "\\SkirClient\\Serializers::float32()";
          case "float64":
            return "\\SkirClient\\Serializers::float64()";
          case "timestamp":
            return "\\SkirClient\\Serializers::timestamp()";
          case "string":
            return "\\SkirClient\\Serializers::string()";
          case "bytes":
            return "\\SkirClient\\Serializers::bytes()";
        }
        break;
      case "optional":
        return `\\SkirClient\\Serializers::optional(${this.getSerializerExpression(type.other)})`;
      case "array": {
        const itemSer = this.getSerializerExpression(type.item);
        if (type.key) {
          const keyChain = type.key.path.map((n) => n.name.text).join(".");
          const keySpecExpr = this.getKeyedArrayKeySpecExpression(type);
          return `\\SkirClient\\Serializers::keyedArray(${itemSer}, ${JSON.stringify(keyChain)}, (${keySpecExpr})[0], (${keySpecExpr})[1])`;
        }
        return `\\SkirClient\\Serializers::array(${itemSer})`;
      }
      case "record":
        return `${this.getRecordClass(type.key)}::serializer()`;
    }
  }
}
