import { describe, it } from "mocha";
import assert from "node:assert/strict";
import { primitiveSerializer, type ResponseStreamingMethod } from "skir-client";
import type { Json, MethodList } from "skir-codemirror-plugin";
import { RpcCode, RpcError, RpcServer } from "skir-rpc";
import {
  formatStreamingError,
  getMethodStreamingMode,
  invokeResponseStreamingMethod,
} from "./streaming_client.js";

describe("studio streaming_client", () => {
  it("classifies all 4 RPC streaming modes from ?list metadata", () => {
    assert.equal(getMethodStreamingMode({}), "unary");
    assert.equal(
      getMethodStreamingMode({ requestStream: false, responseStream: false }),
      "unary",
    );
    assert.equal(
      getMethodStreamingMode({ requestStream: false, responseStream: true }),
      "response-streaming",
    );
    assert.equal(
      getMethodStreamingMode({ requestStream: true, responseStream: false }),
      "request-streaming",
    );
    assert.equal(
      getMethodStreamingMode({ requestStream: true, responseStream: true }),
      "bidi-streaming",
    );
  });

  it("formats RpcError and generic Error messages cleanly", () => {
    const rpcErr = new RpcError(RpcCode.PERMISSION_DENIED, "missing token");
    assert.equal(
      formatStreamingError(rpcErr),
      "PERMISSION_DENIED: missing token",
    );
    assert.equal(formatStreamingError(new Error("boom")), "boom");
  });

  it("streams response messages in readable JSON, propagates auth headers, handles mid-stream errors, and cancels cleanly against RpcServer", async () => {
    const intSer = primitiveSerializer("int32");
    const strSer = primitiveSerializer("string");

    const Countdown: ResponseStreamingMethod<number, string> = {
      name: "Countdown",
      number: 7001,
      requestSerializer: intSer,
      responseSerializer: strSer,
      responseStream: true,
      doc: "Counts down from N",
    };

    const InfiniteTicks: ResponseStreamingMethod<number, number> = {
      name: "InfiniteTicks",
      number: 7002,
      requestSerializer: intSer,
      responseSerializer: intSer,
      responseStream: true,
      doc: "Ticks until cancelled",
    };

    let serverObservedAbort = false;
    let notifyServerAbort!: () => void;
    const serverAbortPromise = new Promise<void>((resolve) => {
      notifyServerAbort = resolve;
    });

    const server = new RpcServer<{ readonly token: string }>({
      basePath: "/studioapi",
      responseCompression: "gzip",
      minCompressionBytes: 8,
      authExtractor: (headers) => ({
        token: headers.get("authorization") ?? "",
      }),
    });

    server.addMethod(Countdown, async function* (start, ctx) {
      if (ctx.auth.token !== "Bearer studio-secret") {
        throw new RpcError(RpcCode.UNAUTHENTICATED, "bad auth");
      }
      for (let i = start; i >= 1; i--) {
        if (start === 99 && i === 97) {
          throw new RpcError(RpcCode.RESOURCE_EXHAUSTED, "stopped mid-stream");
        }
        yield `tick-${i}`;
      }
    });

    server.addMethod(InfiniteTicks, async function* (start, ctx) {
      ctx.signal.addEventListener(
        "abort",
        () => {
          serverObservedAbort = true;
          notifyServerAbort();
        },
        { once: true },
      );
      let cur = start;
      while (!ctx.signal.aborted) {
        yield cur++;
        await new Promise((r) => setTimeout(r, 10));
      }
    });

    const addr = await server.listen({ port: 0, host: "127.0.0.1" });
    try {
      // 1. Fetch `?list` just like RPC Studio does in the browser
      const listResp = await fetch(`${addr.url}?list`);
      assert.equal(listResp.status, 200);
      const methodList = (await listResp.json()) as MethodList;
      const countdownMeta = methodList.methods.find(
        (m) => m.method === "Countdown",
      );
      const infiniteMeta = methodList.methods.find(
        (m) => m.method === "InfiniteTicks",
      );
      assert.ok(countdownMeta);
      assert.ok(infiniteMeta);
      assert.equal(getMethodStreamingMode(countdownMeta), "response-streaming");

      // 2. Accumulate full response stream dynamically via reflected schema
      const received: Json[] = [];
      const stream = invokeResponseStreamingMethod({
        serviceUrl: addr.url,
        authorizationHeader: "Bearer studio-secret",
        method: countdownMeta,
        requestJson: 4,
      });
      for await (const msg of stream) {
        received.push(msg);
      }
      assert.deepEqual(received, ["tick-4", "tick-3", "tick-2", "tick-1"]);

      // 3. Mid-stream error preserves earlier messages before rejecting with RpcError
      const partial: Json[] = [];
      let caughtError: unknown;
      try {
        const errStream = invokeResponseStreamingMethod({
          serviceUrl: addr.url,
          authorizationHeader: "Bearer studio-secret",
          method: countdownMeta,
          requestJson: 99,
        });
        for await (const msg of errStream) {
          partial.push(msg);
        }
      } catch (err) {
        caughtError = err;
      }
      assert.deepEqual(partial, ["tick-99", "tick-98"]);
      assert.equal(
        formatStreamingError(caughtError),
        "RESOURCE_EXHAUSTED: stopped mid-stream",
      );

      // 4. Stopping an infinite stream from Studio cancels fetch and aborts server handler
      const infiniteCall = invokeResponseStreamingMethod({
        serviceUrl: addr.url,
        authorizationHeader: "Bearer studio-secret",
        method: infiniteMeta,
        requestJson: 10,
      });
      const ticks: Json[] = [];
      try {
        for await (const msg of infiniteCall) {
          ticks.push(msg);
          if (ticks.length >= 2) {
            infiniteCall.cancel("Stopped by user in RPC Studio");
            break;
          }
        }
      } catch {
        // Ignore post-cancel abort rejection
      }
      assert.deepEqual(ticks, [10, 11]);
      await serverAbortPromise;
      assert.equal(serverObservedAbort, true);
    } finally {
      await server.shutdown({ gracePeriodMs: 100 });
    }
  });
});
