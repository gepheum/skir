import type { RecordKey, RecordLocation, ResolvedType } from "skir-internal";
import { ClassName, Namer } from "./naming.js";

export type TypeFlavor =
  "initializer" | "frozen" | "boxed" | "maybe-mutable" | "mutable" | "kind";

/**
 * Transforms a type found in a `.skir` file into a Scala type.
 *
 * The flavors are:
 *   · initializer:
 *       The value can be passed by parameter to the constructor / apply / copy
 *       method of a frozen class.
 *   · frozen:
 *       The type is deeply immutable. All the fields of a frozen class are also
 *       frozen.
 *   · boxed:
 *       Like `frozen`, except primitive types use their `java.lang.*` boxed
 *       counterparts for Java generic interop (`java.util.List`, `java.util.Optional`,
 *       `build.skir.Serializer`, `build.skir.KeyedList`).
 *   · maybe-mutable:
 *       Supertype of the frozen type and the mutable type. All the fields of a
 *       mutable class are maybe-mutable.
 *   · mutable:
 *       A mutable value. Not all types found in `.skir` files support this, e.g.
 *       strings and numbers are always immutable.
 */
export class TypeSpeller {
  constructor(
    readonly recordMap: ReadonlyMap<RecordKey, RecordLocation>,
    private readonly namer: Namer,
  ) {}

  needsConversionToFrozen(
    type: ResolvedType,
    allRecordsFrozen?: boolean,
  ): boolean {
    switch (type.kind) {
      case "primitive":
        return false;
      case "record":
        return !allRecordsFrozen && type.recordType === "struct";
      case "optional":
        return this.needsConversionToFrozen(type.other, allRecordsFrozen);
      case "array":
        return true;
    }
  }

  getScalaType(
    type: ResolvedType,
    flavor: "initializer" | "frozen" | "boxed" | "mutable",
    allRecordsFrozen?: undefined,
    inGeneric?: boolean,
  ): string;

  getScalaType(
    type: ResolvedType,
    flavor: TypeFlavor,
    // Only matters if flavor is "maybe-mutable"
    allRecordsFrozen: boolean | undefined,
    inGeneric?: boolean,
  ): string;

  getScalaType(
    type: ResolvedType,
    flavor: TypeFlavor,
    // Only matters if flavor is "maybe-mutable"
    allRecordsFrozen: boolean | undefined,
    inGeneric = false,
  ): string {
    switch (type.kind) {
      case "record": {
        const recordLocation = this.recordMap.get(type.key)!;
        const record = recordLocation.record;
        const className = this.namer.getClassName(recordLocation).qualifiedName;
        if (record.recordType === "struct") {
          if (flavor === "frozen" || flavor === "boxed" || allRecordsFrozen) {
            return className;
          } else if (flavor === "maybe-mutable" || flavor === "initializer") {
            return allRecordsFrozen ? className : `${className}_OrMutable`;
          } else if (flavor === "mutable") {
            return `${className}.Mutable`;
          } else {
            const _: "kind" = flavor;
            throw TypeError();
          }
        }
        // An enum.
        const _: "enum" = record.recordType;
        if (
          flavor === "initializer" ||
          flavor === "frozen" ||
          flavor === "boxed" ||
          flavor === "maybe-mutable" ||
          flavor === "mutable"
        ) {
          return className;
        } else if (flavor === "kind") {
          return `${className}.Kind`;
        } else {
          const _: never = flavor;
          throw TypeError();
        }
      }
      case "array": {
        if (flavor === "initializer") {
          const itemType = this.getScalaType(
            type.item,
            "initializer",
            allRecordsFrozen,
          );
          return `_root_.scala.collection.Iterable[${itemType}]`;
        } else if (flavor === "frozen" || flavor === "boxed") {
          const itemType = this.getScalaType(
            type.item,
            "frozen",
            allRecordsFrozen,
          );
          if (type.key) {
            const { keyType } = type.key;
            let scalaKeyType = this.getScalaType(keyType, "frozen", undefined);
            if (keyType.kind === "record") {
              scalaKeyType += ".Kind";
            }
            return `_root_.build.skir.scala.KeyedSeq[${itemType}, ${scalaKeyType}]`;
          } else {
            return `_root_.scala.collection.immutable.Seq[${itemType}]`;
          }
        } else if (flavor === "maybe-mutable") {
          if (!this.needsConversionToFrozen(type.item, allRecordsFrozen)) {
            const itemType = this.getScalaType(
              type.item,
              "frozen",
              allRecordsFrozen,
            );
            return `_root_.scala.collection.Seq[${itemType}]`;
          }
          const itemType = this.getScalaType(
            type.item,
            "maybe-mutable",
            allRecordsFrozen,
          );
          return `_root_.scala.collection.Seq[${itemType}]`;
        } else if (flavor === "mutable") {
          const itemType = this.getScalaType(
            type.item,
            "maybe-mutable",
            allRecordsFrozen,
          );
          return `_root_.scala.collection.mutable.Buffer[${itemType}]`;
        } else {
          const _: "kind" = flavor;
          throw TypeError();
        }
      }
      case "optional": {
        if (
          flavor === "frozen" ||
          flavor === "boxed" ||
          (flavor === "maybe-mutable" && allRecordsFrozen) ||
          !this.needsConversionToFrozen(type.other, allRecordsFrozen)
        ) {
          const otherType = this.getScalaType(
            type.other,
            "frozen",
            allRecordsFrozen,
          );
          return `_root_.scala.Option[${otherType}]`;
        } else {
          const innerFlavor =
            flavor === "initializer" ? "initializer" : "maybe-mutable";
          const otherType = this.getScalaType(
            type.other,
            innerFlavor,
            allRecordsFrozen,
          );
          return `_root_.scala.Option[${otherType}]`;
        }
      }
      case "primitive": {
        const { primitive } = type;
        switch (primitive) {
          case "bool":
            return "_root_.scala.Boolean";
          case "int32":
            return "_root_.scala.Int";
          case "int64":
          case "hash64":
            return "_root_.scala.Long";
          case "float32":
            return "_root_.scala.Float";
          case "float64":
            return "_root_.scala.Double";
          case "timestamp":
            return "_root_.java.time.Instant";
          case "string":
            return "_root_.java.lang.String";
          case "bytes":
            return "_root_.okio.ByteString";
        }
      }
    }
  }

  getClassName(recordKey: RecordKey): ClassName {
    const record = this.recordMap.get(recordKey)!;
    return this.namer.getClassName(record);
  }

  getSerializerExpression(
    type: ResolvedType,
    registryModulePath: string | null,
  ): string {
    switch (type.kind) {
      case "primitive": {
        switch (type.primitive) {
          case "bool":
            return "_root_.build.skir.Serializers.bool().asInstanceOf[_root_.build.skir.Serializer[_root_.scala.Boolean]]";
          case "int32":
            return "_root_.build.skir.Serializers.int32().asInstanceOf[_root_.build.skir.Serializer[_root_.scala.Int]]";
          case "int64":
            return "_root_.build.skir.Serializers.int64().asInstanceOf[_root_.build.skir.Serializer[_root_.scala.Long]]";
          case "hash64":
            return "_root_.build.skir.Serializers.javaHash64().asInstanceOf[_root_.build.skir.Serializer[_root_.scala.Long]]";
          case "float32":
            return "_root_.build.skir.Serializers.float32().asInstanceOf[_root_.build.skir.Serializer[_root_.scala.Float]]";
          case "float64":
            return "_root_.build.skir.Serializers.float64().asInstanceOf[_root_.build.skir.Serializer[_root_.scala.Double]]";
          case "timestamp":
            return "_root_.build.skir.Serializers.timestamp()";
          case "string":
            return "_root_.build.skir.Serializers.string()";
          case "bytes":
            return "_root_.build.skir.Serializers.bytes()";
        }
        const _: never = type.primitive;
        throw TypeError();
      }
      case "array": {
        if (type.key) {
          const keyChain = type.key.path.map((f) => f.name.text).join(".");
          const path = type.key.path
            .map((f) => this.namer.structFieldToScalaName(f.name.text))
            .join(".");
          const itemType = this.getScalaType(type.item, "frozen");
          const { keyType } = type.key;
          let scalaKeyType = this.getScalaType(keyType, "frozen");
          if (keyType.kind === "record") {
            scalaKeyType += ".Kind";
          }
          return (
            `_root_.build.skir.internal.ScalaCollectionsKt.keyedSeqSerializer[${itemType}, ${scalaKeyType}](\n` +
            this.getSerializerExpression(type.item, registryModulePath) +
            `,\n"${keyChain}",\n(_it: ${itemType}) => (_it.${path} : ${scalaKeyType}),\n)`
          );
        } else {
          return (
            `_root_.build.skir.scala.ScalaSerializers.seq[${this.getScalaType(type.item, "frozen")}](\n` +
            this.getSerializerExpression(type.item, registryModulePath) +
            ",\n)"
          );
        }
      }
      case "optional": {
        return (
          `_root_.build.skir.scala.ScalaSerializers.option[${this.getScalaType(type.other, "frozen")}](\n` +
          this.getSerializerExpression(type.other, registryModulePath) +
          `,\n)`
        );
      }
      case "record": {
        const record = this.recordMap.get(type.key)!;
        if (record.modulePath === registryModulePath) {
          return `_SerializerRegistry.${this.getRegistrySerializerName(record)}`;
        }
        return this.getClassName(type.key).qualifiedName + ".serializer";
      }
    }
  }

  getRegistrySerializerName(record: RecordLocation): string {
    return (
      this.namer
        .getClassName(record)
        .qualifiedName.split(".")
        .slice(-record.recordAncestors.length)
        .join("_") + "Serializer"
    );
  }
}
