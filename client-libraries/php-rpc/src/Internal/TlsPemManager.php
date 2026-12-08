<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

/**
 * Materializes inline PEM certificate/key strings to secure `0600` temporary files
 * for PHP's `ext-openssl` stream context (`local_cert`, `local_pk`, `cafile`).
 *
 * @internal
 */
final class TlsPemManager
{
    /** @var list<string> */
    private array $tempFiles = [];

    public function resolvePathOrPem(string $pathOrPem): string
    {
        if (!\str_contains($pathOrPem, '-----BEGIN ')) {
            return $pathOrPem;
        }
        $tmp = \tempnam(\sys_get_temp_dir(), 'skir_pem_');
        if ($tmp === false) {
            throw new \RuntimeException('Failed to create temporary PEM file');
        }
        @\chmod($tmp, 0600);
        if (\file_put_contents($tmp, $pathOrPem) === false) {
            @\unlink($tmp);
            throw new \RuntimeException('Failed to write temporary PEM file');
        }
        $this->tempFiles[] = $tmp;
        return $tmp;
    }

    public function cleanup(): void
    {
        foreach ($this->tempFiles as $file) {
            @\unlink($file);
        }
        $this->tempFiles = [];
    }

    public function __destruct()
    {
        $this->cleanup();
    }
}
