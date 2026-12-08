<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

use SkirRpc\CompressionCodec;
use SkirRpc\DeflateCodec;
use SkirRpc\GzipCodec;
use SkirRpc\IdentityCodec;

/**
 * Registry of named {@see CompressionCodec} implementations.
 *
 * @internal
 */
final class CompressionRegistry
{
    /** @var array<string, CompressionCodec> */
    private array $codecs = [];

    private readonly IdentityCodec $identity;

    /**
     * @param list<CompressionCodec> $customCodecs
     */
    public function __construct(array $customCodecs = [])
    {
        $this->identity = new IdentityCodec();
        $this->register($this->identity);
        $this->register(new GzipCodec());
        $this->register(new DeflateCodec());
        foreach ($customCodecs as $codec) {
            $this->register($codec);
        }
    }

    public function register(CompressionCodec $codec): void
    {
        $key = \strtolower(\trim($codec->name()));
        if ($key !== '') {
            $this->codecs[$key] = $codec;
        }
    }

    public function identity(): IdentityCodec
    {
        return $this->identity;
    }

    public function get(string $name): ?CompressionCodec
    {
        return $this->codecs[\strtolower(\trim($name))] ?? null;
    }

    /**
     * Returns comma-separated `skir-accept-encoding` header value (excluding `'identity'`).
     */
    public function acceptEncodingHeader(): string
    {
        $names = [];
        foreach (\array_keys($this->codecs) as $name) {
            if ($name !== 'identity') {
                $names[] = $name;
            }
        }
        return \implode(', ', $names);
    }

    /**
     * Negotiates the best response codec from client `skir-accept-encoding` and server preferred encoding.
     */
    public function negotiateResponseCodec(?string $preferredEncoding, ?string $acceptEncodingHeader): CompressionCodec
    {
        if ($preferredEncoding !== null && \strtolower(\trim($preferredEncoding)) === 'identity') {
            return $this->identity;
        }
        if ($acceptEncodingHeader === null || \trim($acceptEncodingHeader) === '') {
            return $this->identity;
        }
        $accepted = [];
        $orderedAccepted = [];
        foreach (\explode(',', $acceptEncodingHeader) as $token) {
            $base = \strtolower(\trim(\explode(';', $token, 2)[0]));
            if ($base !== '') {
                $accepted[$base] = true;
                $orderedAccepted[] = $base;
            }
        }
        if ($preferredEncoding === null || \trim($preferredEncoding) === '') {
            foreach ($orderedAccepted as $candidate) {
                if ($candidate !== 'identity' && isset($this->codecs[$candidate])) {
                    return $this->codecs[$candidate];
                }
            }
            return $this->identity;
        }
        $pref = \strtolower(\trim($preferredEncoding));
        if ((isset($accepted[$pref]) || isset($accepted['*'])) && isset($this->codecs[$pref])) {
            return $this->codecs[$pref];
        }
        return $this->identity;
    }
}
