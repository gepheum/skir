<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\Method;
use SkirClient\ResponseStreamingMethod;
use SkirClient\Serializers;

/**
 * Built-in SkirRPC Health Checking method descriptors (`skir.health.Check` `-1` and `skir.health.Watch` `-2`).
 */
final class Health
{
    private function __construct() {}

    /**
     * Built-in Health Check unary method (`serviceName: string -> ServingStatus`).
     * Method number `-1` is reserved for SkirRPC health checks.
     *
     * @return Method<string, string>
     */
    public static function checkMethod(): Method
    {
        /** @var ?Method<string, string> $inst */
        static $inst = null;
        return $inst ??= new Method(
            name: 'skir.health.Check',
            number: -1,
            requestSerializer: Serializers::string(),
            responseSerializer: Serializers::string(),
            doc: "Checks the serving health status of a named service (or '' for the overall server).",
        );
    }

    /**
     * Built-in Health Watch response-streaming method (`serviceName: string -> stream ServingStatus`).
     * Method number `-2` is reserved for SkirRPC streaming health watches.
     *
     * @return ResponseStreamingMethod<string, string>
     */
    public static function watchMethod(): ResponseStreamingMethod
    {
        /** @var ?ResponseStreamingMethod<string, string> $inst */
        static $inst = null;
        return $inst ??= new ResponseStreamingMethod(
            name: 'skir.health.Watch',
            number: -2,
            requestSerializer: Serializers::string(),
            responseSerializer: Serializers::string(),
            doc: "Streams serving health status updates for a named service (or '' for the overall server).",
        );
    }
}
