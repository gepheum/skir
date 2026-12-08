<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Serialized typed Skir error detail attached to an {@see RpcError}.
 */
final readonly class PackedErrorDetail
{
    /**
     * @param string $typeId Deterministic Skir type identifier, e.g. `"record:errors.skir:QuotaFailure"` or `"primitive:string"`.
     * @param string $payload Raw encoded bytes of the detail value (UTF-8 dense JSON or Skir binary).
     */
    public function __construct(
        public string $typeId,
        public string $payload,
    ) {}
}
