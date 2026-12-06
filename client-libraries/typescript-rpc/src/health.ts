import {
  primitiveSerializer,
  type Method,
  type ResponseStreamingMethod,
} from "skir-client";
import { AsyncPushQueue } from "./framing.js";
import { RpcCode, RpcError } from "./status.js";

/** Health status values aligned with `grpc.health.v1.HealthCheckResponse.ServingStatus`. */
export type ServingStatus =
  "UNKNOWN" | "SERVING" | "NOT_SERVING" | "SERVICE_UNKNOWN";

/**
 * Built-in Health Check unary method (`serviceName: string -> ServingStatus`).
 * Method number `-1` is reserved for SkirRPC health checks.
 */
export const HealthCheckMethod: Method<string, string> = {
  name: "skir.health.Check",
  number: -1,
  requestSerializer: primitiveSerializer("string"),
  responseSerializer: primitiveSerializer("string"),
  doc: "Checks the serving health status of a named service (or '' for the overall server).",
};

/**
 * Built-in Health Watch server-streaming method (`serviceName: string -> stream ServingStatus`).
 * Immediately emits the current status and streams updates whenever health changes.
 */
export const HealthWatchMethod: ResponseStreamingMethod<string, string> = {
  name: "skir.health.Watch",
  number: -2,
  requestSerializer: primitiveSerializer("string"),
  responseSerializer: primitiveSerializer("string"),
  responseStream: true,
  doc: "Streams serving health status updates for a named service (or '' for the overall server).",
};

/** Manages per-service health state and notifies active `HealthWatch` streams. */
export class HealthRegistry {
  private readonly statuses = new Map<string, ServingStatus>([["", "SERVING"]]);
  private readonly watchers = new Map<
    string,
    Set<(status: ServingStatus) => void>
  >();

  setStatus(service: string, status: ServingStatus): void {
    this.statuses.set(service, status);
    const listeners = this.watchers.get(service);
    if (listeners) {
      for (const fn of listeners) {
        fn(status);
      }
    }
  }

  getStatus(service: string): ServingStatus | undefined {
    return this.statuses.get(service);
  }

  handleCheck(service: string): string {
    const status = this.statuses.get(service);
    if (status === undefined) {
      throw new RpcError(
        RpcCode.NOT_FOUND,
        `Unknown health service '${service}'`,
      );
    }
    return status;
  }

  async *handleWatch(
    service: string,
    ctx: { readonly signal: AbortSignal },
  ): AsyncIterable<string> {
    const queue = new AsyncPushQueue<ServingStatus>();
    const initial: ServingStatus =
      this.statuses.get(service) ?? "SERVICE_UNKNOWN";
    queue.push(initial);

    let lastSent = initial;
    const listener = (next: ServingStatus): void => {
      if (next !== lastSent) {
        lastSent = next;
        queue.push(next);
      }
    };

    if (ctx.signal.aborted) {
      return;
    }

    let set = this.watchers.get(service);
    if (!set) {
      set = new Set();
      this.watchers.set(service, set);
    }
    set.add(listener);

    const onAbort = (): void => {
      set?.delete(listener);
      queue.close();
    };
    ctx.signal.addEventListener("abort", onAbort, { once: true });

    try {
      for await (const status of queue) {
        yield status;
      }
    } finally {
      set.delete(listener);
      ctx.signal.removeEventListener("abort", onAbort);
    }
  }
}
