<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Sentinel object representing "keep the current field value" in replace(...) calls.
 */
final class Keep
{
    private static ?self $instance = null;

    public function __construct() {}

    public static function instance(): self
    {
        return self::$instance ??= new self();
    }
}
