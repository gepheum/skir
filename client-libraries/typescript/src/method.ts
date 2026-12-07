import type { Serializer } from "./serializers/base.js";

/**
 * Identifies a non-streaming procedure on both the client side and the server side.
 */
export interface Method<Request, Response> extends MethodBase<
  Request,
  Response
> {
  readonly requestStream?: false;
  readonly responseStream?: false;
}

/**
 * Identifies a response-streaming procedure (`Request -> stream Response`).
 * Supported by SkirRPC (`skir-rpc`).
 */
export interface ResponseStreamingMethod<Request, Response> extends MethodBase<
  Request,
  Response
> {
  readonly requestStream?: false;
  readonly responseStream: true;
}

/**
 * Identifies a request-streaming procedure (`stream Request -> Response`).
 * Supported by SkirRPC (`skir-rpc`).
 */
export interface RequestStreamingMethod<Request, Response> extends MethodBase<
  Request,
  Response
> {
  readonly requestStream: true;
  readonly responseStream?: false;
}

/**
 * Identifies a bidirectional-streaming procedure (`stream Request -> stream Response`).
 * Supported by SkirRPC (`skir-rpc`).
 */
export interface BidiStreamingMethod<Request, Response> extends MethodBase<
  Request,
  Response
> {
  readonly requestStream: true;
  readonly responseStream: true;
}

/** Union of unary and streaming RPC procedure descriptors. */
export type AnyMethod<Request = unknown, Response = unknown> =
  | Method<Request, Response>
  | ResponseStreamingMethod<Request, Response>
  | RequestStreamingMethod<Request, Response>
  | BidiStreamingMethod<Request, Response>;

/**
 * Common metadata shared by unary and streaming RPC procedure descriptors.
 */
interface MethodBase<Request, Response> {
  /** Name of the procedure as specified in the '.skir' file. */
  readonly name: string;
  /**
   * A number which uniquely identifies this procedure.
   * When it is not specified in the '.skir' file, it is obtained by hashing the
   * procedure name.
   */
  readonly number: number;
  /** Serializer of request objects (or individual request stream items). */
  readonly requestSerializer: Serializer<Request>;
  /** Serializer of response objects (or individual response stream items). */
  readonly responseSerializer: Serializer<Response>;
  /**
   * Documentation for this procedure, specified as doc comments in the '.skir'
   * file. May be empty.
   */
  readonly doc: string;
}
