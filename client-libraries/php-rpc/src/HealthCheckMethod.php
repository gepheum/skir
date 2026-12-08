<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\Method;

/**
 * Convenience holder for the built-in `skir.health.Check` (`-1`) unary method descriptor.
 */
final class HealthCheckMethod
{
    private function __construct() {}

    /**
     * @return Method<string, string>
     */
    public static function get(): Method
    {
        return Health::checkMethod();
    }
}
