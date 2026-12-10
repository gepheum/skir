import { expect } from "buckwheat";
import { describe, it } from "mocha";
import assert from "node:assert/strict";
import {
  expectBinaryDepthWithinLimit,
  expectJsonDepthWithinLimit,
} from "../src/depth-utils.js";
import * as skir from "../src/skir-client.js";

const TEXT_ENCODER = new TextEncoder();

function utf8Buffer(s: string): ArrayBuffer {
  const bytes = TEXT_ENCODER.encode(s);
  return bytes.buffer.slice(
    bytes.byteOffset,
    bytes.byteOffset + bytes.byteLength,
  );
}

function bytesOf(...values: number[]): ArrayBuffer {
  return new Uint8Array(values).buffer;
}

describe("depth utils", () => {
  it("JSON depth counts containers rather than scalar values", () => {
    for (const json of ["0", "true", "null", '"text"']) {
      expectJsonDepthWithinLimit(json, 0);
    }
    for (const json of ["[]", "{}", "[0]", '{"key":0}', "[0,1,2]"]) {
      expectJsonDepthWithinLimit(json, 1);
      assert.throws(() => expectJsonDepthWithinLimit(json, 0));
    }
    for (const json of ["[[0]]", '{"key":[]}', "[{},[]]"]) {
      expectJsonDepthWithinLimit(json, 2);
      assert.throws(() => expectJsonDepthWithinLimit(json, 1));
    }
  });

  it("JSON strings ignore delimiters and handle escaped quotes and backslashes", () => {
    const value = '[{]}"\\"\\\\';
    const strSerializer = skir.primitiveSerializer("string");
    const listStrSerializer = skir.arraySerializer(strSerializer);
    expectJsonDepthWithinLimit(strSerializer.toJsonCode(value), 0);
    expectJsonDepthWithinLimit(listStrSerializer.toJsonCode([value]), 1);
    expectJsonDepthWithinLimit('{"[\\"{" : 0}', 1);
    assert.throws(() =>
      expectJsonDepthWithinLimit(`[${strSerializer.toJsonCode(value)},[]]`, 1),
    );
  });

  it("JSON rejects unmatched closing delimiters and unterminated inputs", () => {
    assert.throws(() => expectJsonDepthWithinLimit("]", 1));
    assert.throws(() => expectJsonDepthWithinLimit("}", 1));
    assert.throws(() => expectJsonDepthWithinLimit("[", 1));
    assert.throws(() => expectJsonDepthWithinLimit('"', 1));
  });

  it("binary buffer starts at the value and remains unchanged", () => {
    const buffer = bytesOf(247, 0);
    const original = Array.from(new Uint8Array(buffer));
    expectBinaryDepthWithinLimit(buffer, 0, 1);
    assert.throws(() => expectBinaryDepthWithinLimit(buffer, 0, 0));
    expect(Array.from(new Uint8Array(buffer))).toMatch(original);
  });

  it("binary depth counts arrays including empty arrays", () => {
    const int32 = skir.primitiveSerializer("int32");
    const listInt32 = skir.arraySerializer(int32);
    const scalar = int32.toBytes(42).toBuffer();
    expectBinaryDepthWithinLimit(scalar, 4, 0);
    for (const values of [[], [0], [0, 1], [0, 1, 2], [0, 1, 2, 3]]) {
      const buffer = listInt32.toBytes(values).toBuffer();
      const original = Array.from(new Uint8Array(buffer));
      expectBinaryDepthWithinLimit(buffer, 4, 1);
      assert.throws(() => expectBinaryDepthWithinLimit(buffer, 4, 0));
      expect(Array.from(new Uint8Array(buffer))).toMatch(original);
    }
    const nested = skir.arraySerializer(listInt32);
    for (const values of [[[]], [[0]]]) {
      const buffer = nested.toBytes(values).toBuffer();
      expectBinaryDepthWithinLimit(buffer, 4, 2);
      assert.throws(() => expectBinaryDepthWithinLimit(buffer, 4, 1));
    }
  });

  it("binary skips scalar payloads rather than interpreting them as nesting", () => {
    const payloads: ArrayBuffer[] = [
      skir.primitiveSerializer("int32").toBytes(-1).toBuffer(),
      skir.primitiveSerializer("int32").toBytes(-1000).toBuffer(),
      skir.primitiveSerializer("int32").toBytes(-2147483648).toBuffer(),
      skir.primitiveSerializer("int32").toBytes(1000).toBuffer(),
      skir.primitiveSerializer("int32").toBytes(2147483647).toBuffer(),
      skir
        .primitiveSerializer("int64")
        .toBytes(BigInt("-9223372036854775808"))
        .toBuffer(),
      skir
        .primitiveSerializer("hash64")
        .toBytes(BigInt("18446744073709551615"))
        .toBuffer(),
      skir.primitiveSerializer("float32").toBytes(1.5).toBuffer(),
      skir.primitiveSerializer("float64").toBytes(1.5).toBuffer(),
      skir.primitiveSerializer("string").toBytes("[[[{").toBuffer(),
      skir
        .primitiveSerializer("bytes")
        .toBytes(skir.ByteString.sliceOf(bytesOf(247, 250)))
        .toBuffer(),
    ];
    for (const payload of payloads) {
      expectBinaryDepthWithinLimit(payload, 4, 0);
    }
  });

  it("binary enum wrappers add nesting levels", () => {
    for (const wire of [251, 252, 253, 254]) {
      const buffer = bytesOf(wire, 247, 0);
      expectBinaryDepthWithinLimit(buffer, 0, 2);
      assert.throws(() => expectBinaryDepthWithinLimit(buffer, 0, 1));
    }
  });

  it("depth checks are iterative for deeply nested inputs", () => {
    const depth = 10000;
    const json = "[".repeat(depth) + "0" + "]".repeat(depth);
    expectJsonDepthWithinLimit(json, depth);
    assert.throws(() => expectJsonDepthWithinLimit(json, depth - 1));
    const binary = new Uint8Array(depth + 1);
    binary.fill(247, 0, depth);
    binary[depth] = 0;
    expectBinaryDepthWithinLimit(binary.buffer, 0, depth);
    assert.throws(() =>
      expectBinaryDepthWithinLimit(binary.buffer, 0, depth - 1),
    );
  });

  it("negative depth limits are rejected", () => {
    assert.throws(() => expectJsonDepthWithinLimit("0", -1));
    assert.throws(() => expectBinaryDepthWithinLimit(bytesOf(0), 0, -1));
  });

  it("trailing binary bytes are rejected", () => {
    assert.throws(() => expectBinaryDepthWithinLimit(bytesOf(0, 0), 0, 0));
  });
});

describe("serializer maxNestingDepth", () => {
  it("enforces depth limits in JSON and binary formats", () => {
    const serializer = skir.arraySerializer(
      skir.arraySerializer(skir.primitiveSerializer("int32")),
    );
    const value = [[42]];
    const json = serializer.toJsonCode(value);
    const binary = serializer.toBytes(value).toBuffer();
    const policies: Array<undefined | "keep-unrecognized-values"> = [
      undefined,
      "keep-unrecognized-values",
    ];
    for (const policy of policies) {
      expect(serializer.fromJsonCode(json, policy, 2)).toMatch(value);
      assert.throws(() => serializer.fromJsonCode(json, policy, 1));
      for (const bytes of [binary, utf8Buffer(json)]) {
        expect(serializer.fromBytes(bytes, policy, 2)).toMatch(value);
        assert.throws(() => serializer.fromBytes(bytes, policy, 1));
      }
    }
  });

  it("negative depth limits disable checks", () => {
    const serializer = skir.arraySerializer(skir.primitiveSerializer("int32"));
    const value = [42];
    const json = serializer.toJsonCode(value);
    const binary = serializer.toBytes(value).toBuffer();
    for (const maxNestingDepth of [-1, -2]) {
      expect(serializer.fromJsonCode(json, undefined, maxNestingDepth)).toMatch(
        value,
      );
      for (const bytes of [binary, utf8Buffer(json)]) {
        expect(serializer.fromBytes(bytes, undefined, maxNestingDepth)).toMatch(
          value,
        );
      }
    }
  });

  it("zero depth allows scalars but rejects containers", () => {
    const int32 = skir.primitiveSerializer("int32");
    expect(int32.fromJsonCode("42", undefined, 0)).toBe(42);
    for (const bytes of [int32.toBytes(42).toBuffer(), utf8Buffer("42")]) {
      expect(int32.fromBytes(bytes, undefined, 0)).toBe(42);
    }
    const listInt32 = skir.arraySerializer(int32);
    assert.throws(() => listInt32.fromJsonCode("[]", undefined, 0));
    for (const bytes of [listInt32.toBytes([]).toBuffer(), utf8Buffer("[]")]) {
      assert.throws(() => listInt32.fromBytes(bytes, undefined, 0));
    }
  });

  it("Service enforces maxNestingDepth on colon and JSON request bodies", async () => {
    const nested = skir.arraySerializer(
      skir.arraySerializer(skir.primitiveSerializer("int32")),
    );
    const echoNested: skir.Method<
      readonly (readonly number[])[],
      readonly (readonly number[])[]
    > = {
      name: "EchoNested",
      number: 9901,
      requestSerializer: nested,
      responseSerializer: nested,
      doc: "",
    };

    const service = new skir.Service<unknown>({ maxNestingDepth: 2 });
    service.addMethod(echoNested, async (req) => req);

    // Depth 2 passes for both colon-separated and JSON object formats.
    const okColon = await service.handleRequest("EchoNested:9901::[[42]]", {});
    expect(okColon.statusCode).toBe(200);
    expect(okColon.data).toBe("[[42]]");

    const okJson = await service.handleRequest(
      JSON.stringify({ method: "EchoNested", request: [[42]] }),
      {},
    );
    expect(okJson.statusCode).toBe(200);

    // Depth 3 is rejected with HTTP 400 before parsing.
    const badColon = await service.handleRequest(
      "EchoNested:9901::[[[42]]]",
      {},
    );
    expect(badColon.statusCode).toBe(400);

    const badJson = await service.handleRequest(
      JSON.stringify({ method: "EchoNested", request: [[[42]]] }),
      {},
    );
    expect(badJson.statusCode).toBe(400);

    // Deeply nested malicious payload is rejected iteratively without stack overflow.
    const deep = "[".repeat(10000) + "0" + "]".repeat(10000);
    const deepColon = await service.handleRequest(
      `EchoNested:9901::${deep}`,
      {},
    );
    expect(deepColon.statusCode).toBe(400);
    const deepJson = await service.handleRequest(
      `{"method":"EchoNested","request":${deep}}`,
      {},
    );
    expect(deepJson.statusCode).toBe(400);
  });
});
