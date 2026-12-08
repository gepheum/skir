<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

/**
 * Thrown when an RFC 7541 HPACK header block is malformed (`COMPRESSION_ERROR`).
 *
 * @internal
 */
final class HpackException extends \RuntimeException {}
