import { describe, it } from "mocha";
import assert from "node:assert/strict";
import * as skir from "../src/skir-client.js";

const echo: skir.Method<string, string> = {
  name: "Echo",
  number: 7,
  requestSerializer: skir.primitiveSerializer("string"),
  responseSerializer: skir.primitiveSerializer("string"),
  doc: "",
};

describe("RPC module integration", () => {
  for (const httpMethod of ["GET", "POST"] as const) {
    it(`round trips ${httpMethod} requests through the client and service`, async () => {
      const service = new skir.Service<{ authorization: string }>();
      service.addMethod(echo, async (input, meta): Promise<string> => {
        assert.equal(meta.authorization, "Bearer test");
        return input + "!";
      });
      const originalFetch = globalThis.fetch;
      globalThis.fetch = async (input, init): Promise<Response> => {
        const url = new URL(String(input));
        if (init?.method === "GET") {
          // RFC 3986 forbids unescaped '[', ']', '{', '}', '"', '#', etc. in query strings.
          assert.doesNotMatch(url.search, /[[\]{}"#+ ]/);
        }
        const body =
          init?.method === "GET"
            ? decodeURIComponent(url.search.slice(1))
            : String(init?.body);
        const result = await service.handleRequest(body, {
          authorization: new Headers(init?.headers).get("Authorization")!,
        });
        return new Response(result.data, {
          status: result.statusCode,
          headers: { "Content-Type": result.contentType },
        });
      };
      try {
        const client = new skir.ServiceClient(
          "https://example.test/rpc",
          () => ({
            headers: { Authorization: "Bearer test" },
          }),
        );
        assert.equal(
          await client.invokeRemote(
            echo,
            '100% Alice+Bob [C++] {C#}? a=b&c="d"',
            httpMethod,
          ),
          '100% Alice+Bob [C++] {C#}? a=b&c="d"!',
        );
      } finally {
        globalThis.fetch = originalFetch;
      }
    });
  }

  it("returns explicit service errors and masks unexpected errors", async () => {
    const service = new skir.Service<undefined>({
      errorLogger: (): void => {},
    });
    service.addMethod(echo, async (input): Promise<string> => {
      if (input === "denied") {
        throw new skir.ServiceError({ statusCode: 403, desc: "Forbidden" });
      }
      if (input === "rpc-not-found") {
        throw new skir.RpcError("not_found", "item missing");
      }
      throw new Error("private information");
    });
    const denied = await service.handleRequest('Echo:7::"denied"', undefined);
    assert.equal(denied.statusCode, 403);
    assert.equal(denied.data, "Forbidden");
    const notFound = await service.handleRequest(
      'Echo:7::"rpc-not-found"',
      undefined,
    );
    assert.equal(notFound.statusCode, 404);
    assert.equal(notFound.data, "item missing");
    const unexpected = await service.handleRequest('Echo:7::"fail"', undefined);
    assert.equal(unexpected.statusCode, 500);
    assert.equal(unexpected.data, "server error");
  });

  it("includes numeric method number in list response", async () => {
    const service = new skir.Service<undefined>();
    service.addMethod(echo, async (input): Promise<string> => input);
    const listResp = await service.handleRequest("list", undefined);
    assert.equal(listResp.statusCode, 200);
    const parsed = JSON.parse(listResp.data) as {
      methods: Array<{ method: string; number: number }>;
    };
    assert.equal(parsed.methods.length, 1);
    assert.equal(parsed.methods[0]?.method, "Echo");
    assert.equal(parsed.methods[0]?.number, 7);
  });

  it("supports unary and streaming method descriptors", () => {
    assert.equal(Boolean(echo.requestStream), false);
    assert.equal(Boolean(echo.responseStream), false);
    const ss: skir.ResponseStreamingMethod<string, string> = {
      ...echo,
      responseStream: true,
    };
    const cs: skir.RequestStreamingMethod<string, string> = {
      ...echo,
      requestStream: true,
    };
    const bidi: skir.BidiStreamingMethod<string, string> = {
      ...echo,
      requestStream: true,
      responseStream: true,
    };
    const all: skir.AnyMethod<string, string>[] = [echo, ss, cs, bidi];
    assert.equal(all.length, 4);
  });

  it("supports SimpleRpcClient.invokeRemote with SimpleRpcClientOptions, SimpleCallOptions, Web Headers, and RpcError", async () => {
    const service = new skir.Service<{ token: string }>();
    service.addMethod(echo, async (input, meta): Promise<string> => {
      if (input === "forbidden") {
        throw new skir.RpcError("permission_denied", "no access");
      }
      return `${meta.token}:${input}`;
    });

    const mockedFetch: typeof globalThis.fetch = async (
      input,
      init,
    ): Promise<Response> => {
      if (init?.signal?.aborted) {
        throw init.signal.reason;
      }
      const url = new URL(String(input));
      const headers = new Headers(init?.headers);
      const body =
        init?.method === "GET"
          ? decodeURIComponent(url.search.slice(1))
          : String(init?.body);
      if (body.includes("slow")) {
        await new Promise<void>((resolve, reject) => {
          const timer = setTimeout(resolve, 200);
          init?.signal?.addEventListener(
            "abort",
            () => {
              clearTimeout(timer);
              reject(init.signal?.reason);
            },
            { once: true },
          );
        });
      }
      const result = await service.handleRequest(body, {
        token: headers.get("x-auth-token") ?? "",
      });
      return new Response(result.data, {
        status: result.statusCode,
        headers: {
          "Content-Type": result.contentType,
          "X-Reply-Header": "ok-header",
        },
      });
    };

    assert.equal(skir.ServiceClient, skir.SimpleRpcClient);

    const client = new skir.SimpleRpcClient("https://example.test/rpc", {
      headers: (): skir.HeadersInit => ({ "x-auth-token": "default-tok" }),
      fetch: mockedFetch,
    });

    let seenHeaders: Headers | undefined;
    const outDefault = await client.invokeRemote(echo, "hello", {
      httpMethod: "GET",
      onHeaders: (h): void => {
        seenHeaders = h;
      },
    });
    assert.equal(outDefault, "default-tok:hello");
    assert.equal(seenHeaders?.get("x-reply-header"), "ok-header");

    const outOverride = await client.invokeRemote(echo, "override", {
      headers: { "x-auth-token": "sec123" },
    });
    assert.equal(outOverride, "sec123:override");

    await assert.rejects(
      () => client.invokeRemote(echo, "forbidden"),
      (err: unknown) =>
        err instanceof skir.RpcError &&
        err.code === "permission_denied" &&
        err.headers.get("x-reply-header") === "ok-header",
    );

    await assert.rejects(
      () => client.invokeRemote(echo, "slow", { timeoutMs: 25 }),
      (err: unknown) =>
        err instanceof skir.RpcError && err.code === "deadline_exceeded",
    );

    const defaultErr = new skir.RpcError("not_found");
    assert.equal(defaultErr.detail, "");
    assert.equal(defaultErr.message, "not_found");

    const errWithDetail = new skir.RpcError("invalid_argument", "bad", {
      detail: '{"field":"user_id"}',
      headers: { "x-hint": "check-id" },
    });
    assert.equal(errWithDetail.headers.get("x-hint"), "check-id");
    assert.equal(errWithDetail.detail, '{"field":"user_id"}');

    await client.close();
  });

  it("supports exposeSchema option on Service (defaults to true, returns 404 when false)", async () => {
    const defaultService = new skir.Service<void>().addMethod(
      echo,
      async (req) => `echo:${req}`,
    );
    assert.equal(
      (await defaultService.handleRequest("list", undefined)).statusCode,
      200,
    );
    assert.equal(
      (await defaultService.handleRequest("studio", undefined)).statusCode,
      200,
    );
    assert.equal(
      (await defaultService.handleRequest("", undefined)).statusCode,
      200,
    );

    const hiddenService = new skir.Service<void>({
      exposeSchema: false,
    }).addMethod(echo, async (req) => `echo:${req}`);

    const listResp = await hiddenService.handleRequest("list", undefined);
    assert.equal(listResp.statusCode, 404);
    assert.equal(listResp.data, "not found");

    const studioResp = await hiddenService.handleRequest("studio", undefined);
    assert.equal(studioResp.statusCode, 404);
    assert.equal(studioResp.data, "not found");

    const emptyResp = await hiddenService.handleRequest("", undefined);
    assert.equal(emptyResp.statusCode, 404);
    assert.equal(emptyResp.data, "not found");

    // Normal RPC calls still succeed when exposeSchema is false.
    const rpcResp = await hiddenService.handleRequest(
      'Echo:7::"hello"',
      undefined,
    );
    assert.equal(rpcResp.statusCode, 200);
    assert.equal(rpcResp.data, '"echo:hello"');
  });
});
