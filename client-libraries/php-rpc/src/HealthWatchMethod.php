<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\ResponseStreamingMethod;

/**
 * Convenience holder for the built-in `skir.health.Watch` (`-2`) response-streaming method descriptor.
 */
final class HealthWatchMethod
{
    private function __construct() {}

    /**
     * @return ResponseStreamingMethod<string, string>
     */
    public static function get(): ResponseStreamingMethod
    {
        return Health::watchMethod();
    }
}
