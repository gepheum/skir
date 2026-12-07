import { expect, is } from "buckwheat";
import { describe, it } from "mocha";
import * as skir from "skir-client";
import { JsonValue } from "../skirout/enums.js";
import {
  MyMethod,
  MyProcedure,
  MyRequest,
  MyResponse,
  SyncInline,
  SyncInlineRequest,
  SyncInlineResponse,
  TransformPoints,
  UploadPoints,
  WatchPoints,
  WithExplicitNumber,
} from "../skirout/methods.js";
import { Point } from "../skirout/structs.js";

describe("methods", () => {
  describe("works", () => {
    it("#0", () => {
      const _: skir.Method<Point, JsonValue> = MyProcedure;
      expect(MyProcedure).toMatch({
        name: "MyProcedure",
        number: 674706602,
        requestSerializer: is(Point.serializer),
        responseSerializer: is(JsonValue.serializer),
      });
      expect(MyMethod).toMatch({
        name: "MyMethod",
        requestSerializer: is(MyRequest.serializer),
        responseSerializer: is(MyResponse.serializer),
      });
    });
    it("#1", () => {
      const _: skir.Method<
        ReadonlyArray<Point>,
        JsonValue | null
      > = WithExplicitNumber;
      expect(WithExplicitNumber).toMatch({
        name: "WithExplicitNumber",
        number: 3,
      });
    });
    it("streaming methods", () => {
      const watch: skir.ResponseStreamingMethod<string, Point> = WatchPoints;
      expect(watch).toMatch({
        name: "WatchPoints",
        number: 12346,
        responseStream: true,
        responseSerializer: is(Point.serializer),
        doc: "Streams points",
      });
      expect("requestStream" in WatchPoints).toBe(false);

      const upload: skir.RequestStreamingMethod<Point, JsonValue> =
        UploadPoints;
      expect(upload).toMatch({
        name: "UploadPoints",
        number: 12347,
        requestStream: true,
        requestSerializer: is(Point.serializer),
        responseSerializer: is(JsonValue.serializer),
        doc: "Summarizes a stream of points",
      });
      expect("responseStream" in UploadPoints).toBe(false);

      const transform: skir.BidiStreamingMethod<Point, JsonValue | null> =
        TransformPoints;
      expect(transform).toMatch({
        name: "TransformPoints",
        number: 12348,
        requestStream: true,
        responseStream: true,
        requestSerializer: is(Point.serializer),
        doc: "Bidirectional stream",
      });

      const syncInline: skir.BidiStreamingMethod<
        SyncInlineRequest,
        SyncInlineResponse
      > = SyncInline;
      expect(syncInline).toMatch({
        name: "SyncInline",
        number: 12349,
        requestStream: true,
        responseStream: true,
        requestSerializer: is(SyncInlineRequest.serializer),
        responseSerializer: is(SyncInlineResponse.serializer),
      });
    });
  });
});
