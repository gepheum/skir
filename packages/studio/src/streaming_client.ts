import {
  ByteString,
  parseTypeDescriptorFromJson,
  type JsonFlavor,
  type ResponseStreamingMethod,
  type Serializer,
  type Json as SkirJson,
} from "skir-client";
import type { Json, Method, TypeDefinition } from "skir-codemirror-plugin";
import {
  RpcError,
  WebStreamingRpcClient,
  type ServerStreamingCall,
} from "skir-rpc/web";

export type MethodStreamingMode =
  "unary" | "response-streaming" | "request-streaming" | "bidi-streaming";

/** Classifies a reflected `?list` method into one of the 4 RPC cardinalities. */
export function getMethodStreamingMode(
  method: Pick<Method, "requestStream" | "responseStream">,
): MethodStreamingMode {
  const reqStream = Boolean(method.requestStream);
  const resStream = Boolean(method.responseStream);
  if (reqStream && resStream) {
    return "bidi-streaming";
  }
  if (reqStream) {
    return "request-streaming";
  }
  if (resStream) {
    return "response-streaming";
  }
  return "unary";
}

/**
 * Invokes a response-streaming SkirRPC method dynamically using its reflected
 * `TypeDefinition` schemas from `?list`, yielding each streamed message in
 * readable JSON format.
 */
export function invokeResponseStreamingMethod(params: {
  readonly serviceUrl: string;
  readonly authorizationHeader: string;
  readonly method: Method;
  readonly requestJson: Json;
  readonly fetchImpl?: typeof globalThis.fetch;
}): ServerStreamingCall<Json> {
  const { serviceUrl, authorizationHeader, method, requestJson, fetchImpl } =
    params;
  const methodNumber =
    typeof method.number === "number" ? method.number : Number(method.number);
  if (!Number.isFinite(methodNumber)) {
    throw new Error(
      `Streaming method '${method.method}' is missing a numeric method number`,
    );
  }

  const rpcMethod: ResponseStreamingMethod<Json, Json> = {
    name: method.method,
    number: methodNumber,
    requestSerializer: createDynamicReadableJsonSerializer(method.request),
    responseSerializer: createDynamicReadableJsonSerializer(method.response),
    responseStream: true,
    doc: method.doc ?? "",
  };

  const headers: Record<string, string> = {};
  if (authorizationHeader.trim() !== "") {
    headers["Authorization"] = authorizationHeader;
  }

  const client = new WebStreamingRpcClient(serviceUrl, {
    headers,
    ...(fetchImpl ? { fetch: fetchImpl } : {}),
  });

  return client.invokeRemote(rpcMethod, requestJson);
}

/** Formats an RPC or transport error for display in the Studio response panel. */
export function formatStreamingError(error: unknown): string {
  if (error instanceof RpcError) {
    return `${error.codeName}: ${error.message}`;
  }
  if (error instanceof Error) {
    return error.message;
  }
  return "Unknown error";
}

function createDynamicReadableJsonSerializer(
  typeDef: TypeDefinition,
): Serializer<Json> {
  const typeDesc = parseTypeDescriptorFromJson(typeDef as unknown as SkirJson);
  return {
    fromJson(json: SkirJson): Json {
      return typeDesc.transform(json, "readable") as Json;
    },
    fromJsonCode(code: string): Json {
      return typeDesc.transform(
        JSON.parse(code) as SkirJson,
        "readable",
      ) as Json;
    },
    fromBytes(bytes: ArrayBuffer): Json {
      return typeDesc.transform(bytes, "readable") as Json;
    },
    toJson(input: Json, flavor: JsonFlavor = "dense"): SkirJson {
      return typeDesc.transform(input as SkirJson, flavor);
    },
    toJsonCode(input: Json, flavor: JsonFlavor = "dense"): string {
      const indent = flavor === "readable" ? "  " : undefined;
      return JSON.stringify(
        typeDesc.transform(input as SkirJson, flavor),
        undefined,
        indent,
      );
    },
    toBytes(input: Json): ByteString {
      return ByteString.sliceOf(typeDesc.transform(input as SkirJson, "bytes"));
    },
    typeDescriptor: typeDesc as unknown as Serializer<Json>["typeDescriptor"],
  };
}
