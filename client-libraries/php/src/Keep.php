<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Sentinel representing "keep the current field value" in replace(...) calls.
 */
enum Keep
{
    case Instance;
}
