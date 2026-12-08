<?php

declare(strict_types=1);

namespace SkirRpc;

/**
 * Serving status values reported by SkirRPC's built-in health service (`skir.health.Check`,
 * `skir.health.Watch`, and `GET /healthz`).
 */
enum ServingStatus: string
{
    case Serving = 'SERVING';
    case NotServing = 'NOT_SERVING';
    case Unknown = 'UNKNOWN';
    case ServiceUnknown = 'SERVICE_UNKNOWN';
}
