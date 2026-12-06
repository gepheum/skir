import type { ServerResponse } from "node:http";
import type { ClientHttp2Stream, ServerHttp2Stream } from "node:http2";
import { RpcCode, RpcError } from "./status.js";

export type WritableRpcStream =
  ClientHttp2Stream | ServerHttp2Stream | ServerResponse;

/**
 * Writes an encoded frame to a Node HTTP/2 stream or HTTP/1.1 response,
 * honoring window/socket backpressure (`'drain'`) and cooperative cancellation (`AbortSignal`).
 */
export async function writeFrameWithBackpressure(
  stream: WritableRpcStream,
  frame: Uint8Array,
  signal?: AbortSignal,
): Promise<void> {
  if (signal?.aborted) {
    throw signal.reason instanceof RpcError
      ? signal.reason
      : new RpcError(RpcCode.CANCELLED, "Call cancelled");
  }
  if (stream.destroyed || stream.closed || stream.writableEnded) {
    throw new RpcError(RpcCode.CANCELLED, "Stream already closed");
  }
  const canContinue = stream.write(frame);
  if (canContinue) {
    return;
  }
  await new Promise<void>((resolve, reject) => {
    const onDrain = (): void => {
      cleanup();
      resolve();
    };
    const onClose = (): void => {
      cleanup();
      reject(
        new RpcError(RpcCode.CANCELLED, "Stream closed while awaiting drain"),
      );
    };
    const onError = (err: Error): void => {
      cleanup();
      reject(
        new RpcError(
          RpcCode.UNAVAILABLE,
          `Stream write error: ${err.message}`,
          {
            cause: err,
          },
        ),
      );
    };
    const onAbort = (): void => {
      cleanup();
      reject(
        signal?.reason instanceof RpcError
          ? signal.reason
          : new RpcError(RpcCode.CANCELLED, "Call cancelled"),
      );
    };
    const cleanup = (): void => {
      stream.off("drain", onDrain);
      stream.off("close", onClose);
      stream.off("error", onError);
      signal?.removeEventListener("abort", onAbort);
    };
    stream.once("drain", onDrain);
    stream.once("close", onClose);
    stream.once("error", onError);
    signal?.addEventListener("abort", onAbort, { once: true });
  });
}
