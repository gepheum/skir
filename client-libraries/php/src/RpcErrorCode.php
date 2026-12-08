<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Canonical error status codes for SkirRPC, aligned 1:1 with the 16 non-OK
 * gRPC status codes (`1` through `16`).
 */
enum RpcErrorCode: string
{
    case Cancelled = 'cancelled';
    case Unknown = 'unknown';
    case InvalidArgument = 'invalid_argument';
    case DeadlineExceeded = 'deadline_exceeded';
    case NotFound = 'not_found';
    case AlreadyExists = 'already_exists';
    case PermissionDenied = 'permission_denied';
    case ResourceExhausted = 'resource_exhausted';
    case FailedPrecondition = 'failed_precondition';
    case Aborted = 'aborted';
    case OutOfRange = 'out_of_range';
    case Unimplemented = 'unimplemented';
    case Internal = 'internal';
    case Unavailable = 'unavailable';
    case DataLoss = 'data_loss';
    case Unauthenticated = 'unauthenticated';

    /**
     * Maps this error code to its canonical SkirRPC wire integer (`1`..`16`).
     */
    public function wireNumber(): int
    {
        return match ($this) {
            self::Cancelled => 1,
            self::Unknown => 2,
            self::InvalidArgument => 3,
            self::DeadlineExceeded => 4,
            self::NotFound => 5,
            self::AlreadyExists => 6,
            self::PermissionDenied => 7,
            self::ResourceExhausted => 8,
            self::FailedPrecondition => 9,
            self::Aborted => 10,
            self::OutOfRange => 11,
            self::Unimplemented => 12,
            self::Internal => 13,
            self::Unavailable => 14,
            self::DataLoss => 15,
            self::Unauthenticated => 16,
        };
    }

    /**
     * Maps this error code to its closest HTTP status code (used for HTTP/1.1 unary responses).
     */
    public function httpStatus(): int
    {
        return match ($this) {
            self::Cancelled => 499,
            self::Unknown => 500,
            self::InvalidArgument => 400,
            self::DeadlineExceeded => 504,
            self::NotFound => 404,
            self::AlreadyExists => 409,
            self::PermissionDenied => 403,
            self::ResourceExhausted => 429,
            self::FailedPrecondition => 400,
            self::Aborted => 409,
            self::OutOfRange => 400,
            self::Unimplemented => 501,
            self::Internal => 500,
            self::Unavailable => 503,
            self::DataLoss => 500,
            self::Unauthenticated => 401,
        };
    }

    /**
     * Looks up an {@see RpcErrorCode} from its canonical wire number (`1`..`16`), or `null` if out of range.
     */
    public static function fromWireNumber(int $n): ?self
    {
        return match ($n) {
            1 => self::Cancelled,
            2 => self::Unknown,
            3 => self::InvalidArgument,
            4 => self::DeadlineExceeded,
            5 => self::NotFound,
            6 => self::AlreadyExists,
            7 => self::PermissionDenied,
            8 => self::ResourceExhausted,
            9 => self::FailedPrecondition,
            10 => self::Aborted,
            11 => self::OutOfRange,
            12 => self::Unimplemented,
            13 => self::Internal,
            14 => self::Unavailable,
            15 => self::DataLoss,
            16 => self::Unauthenticated,
            default => null,
        };
    }

    /**
     * Looks up an {@see RpcErrorCode} from its canonical string name (case-insensitive), or `null` if unknown.
     */
    public static function fromCode(?string $s): ?self
    {
        if ($s === null) {
            return null;
        }
        $normalized = \strtolower(\trim($s));
        if ($normalized === '') {
            return null;
        }
        return self::tryFrom($normalized);
    }

    /**
     * Maps a non-200 HTTP status code (e.g. from a {@see ServiceError} or proxy) to {@see RpcErrorCode}.
     */
    public static function fromHttpStatus(int $status): self
    {
        return match ($status) {
            400, 422 => self::InvalidArgument,
            401 => self::Unauthenticated,
            403 => self::PermissionDenied,
            404 => self::NotFound,
            408, 504 => self::DeadlineExceeded,
            409 => self::AlreadyExists,
            412 => self::FailedPrecondition,
            416 => self::OutOfRange,
            429 => self::ResourceExhausted,
            499 => self::Cancelled,
            501 => self::Unimplemented,
            502, 503 => self::Unavailable,
            default => ($status >= 400 && $status < 500) ? self::FailedPrecondition : self::Internal,
        };
    }
}
