namespace SkirClient;

/// <summary>
/// Canonical SkirRPC error codes, aligned 1:1 with gRPC status codes <c>1..16</c>
/// (wire <c>0</c> is reserved internally for <c>"ok"</c>).
/// </summary>
public enum RpcErrorCode
{
    /// <summary>The operation was cancelled, typically by the caller (wire <c>1</c>, HTTP <c>499</c>).</summary>
    Cancelled = 1,

    /// <summary>Unknown error (wire <c>2</c>, HTTP <c>500</c>).</summary>
    Unknown = 2,

    /// <summary>The client specified an invalid argument (wire <c>3</c>, HTTP <c>400</c>).</summary>
    InvalidArgument = 3,

    /// <summary>The deadline expired before the operation could complete (wire <c>4</c>, HTTP <c>504</c>).</summary>
    DeadlineExceeded = 4,

    /// <summary>Some requested entity was not found (wire <c>5</c>, HTTP <c>404</c>).</summary>
    NotFound = 5,

    /// <summary>The entity that a client attempted to create already exists (wire <c>6</c>, HTTP <c>409</c>).</summary>
    AlreadyExists = 6,

    /// <summary>The caller does not have permission to execute the specified operation (wire <c>7</c>, HTTP <c>403</c>).</summary>
    PermissionDenied = 7,

    /// <summary>Some resource has been exhausted (for example rate limits or message size limits) (wire <c>8</c>, HTTP <c>429</c>).</summary>
    ResourceExhausted = 8,

    /// <summary>The system is not in a state required for the operation's execution (wire <c>9</c>, HTTP <c>400</c>).</summary>
    FailedPrecondition = 9,

    /// <summary>The operation was aborted, typically due to a concurrency issue (wire <c>10</c>, HTTP <c>409</c>).</summary>
    Aborted = 10,

    /// <summary>The operation was attempted past the valid range (wire <c>11</c>, HTTP <c>400</c>).</summary>
    OutOfRange = 11,

    /// <summary>The operation is not implemented or is not supported/enabled in this service (wire <c>12</c>, HTTP <c>501</c>).</summary>
    Unimplemented = 12,

    /// <summary>Internal server error (wire <c>13</c>, HTTP <c>500</c>).</summary>
    Internal = 13,

    /// <summary>The service is currently unavailable (transient condition) (wire <c>14</c>, HTTP <c>503</c>).</summary>
    Unavailable = 14,

    /// <summary>Unrecoverable data loss or corruption (wire <c>15</c>, HTTP <c>500</c>).</summary>
    DataLoss = 15,

    /// <summary>The request does not have valid authentication credentials (wire <c>16</c>, HTTP <c>401</c>).</summary>
    Unauthenticated = 16,
}

/// <summary>
/// Conversion and parsing helpers for <see cref="RpcErrorCode"/>.
/// </summary>
public static class RpcErrorCodeExtensions
{
    /// <summary>Returns the compact canonical wire integer (<c>1..16</c>) for <paramref name="code"/>.</summary>
    public static int ToWireNumber(this RpcErrorCode code) =>
        code is >= RpcErrorCode.Cancelled and <= RpcErrorCode.Unauthenticated
            ? (int)code
            : (int)RpcErrorCode.Unknown;

    /// <summary>Returns the canonical snake_case string name (e.g. <c>"not_found"</c>) for <paramref name="code"/>.</summary>
    public static string ToCanonicalName(this RpcErrorCode code) =>
        code switch
        {
            RpcErrorCode.Cancelled => "cancelled",
            RpcErrorCode.Unknown => "unknown",
            RpcErrorCode.InvalidArgument => "invalid_argument",
            RpcErrorCode.DeadlineExceeded => "deadline_exceeded",
            RpcErrorCode.NotFound => "not_found",
            RpcErrorCode.AlreadyExists => "already_exists",
            RpcErrorCode.PermissionDenied => "permission_denied",
            RpcErrorCode.ResourceExhausted => "resource_exhausted",
            RpcErrorCode.FailedPrecondition => "failed_precondition",
            RpcErrorCode.Aborted => "aborted",
            RpcErrorCode.OutOfRange => "out_of_range",
            RpcErrorCode.Unimplemented => "unimplemented",
            RpcErrorCode.Internal => "internal",
            RpcErrorCode.Unavailable => "unavailable",
            RpcErrorCode.DataLoss => "data_loss",
            RpcErrorCode.Unauthenticated => "unauthenticated",
            _ => "unknown",
        };

    /// <summary>Maps an <see cref="RpcErrorCode"/> to its canonical HTTP status code.</summary>
    public static int ToHttpStatus(this RpcErrorCode code) =>
        code switch
        {
            RpcErrorCode.Cancelled => 499,
            RpcErrorCode.Unknown => 500,
            RpcErrorCode.InvalidArgument => 400,
            RpcErrorCode.DeadlineExceeded => 504,
            RpcErrorCode.NotFound => 404,
            RpcErrorCode.AlreadyExists => 409,
            RpcErrorCode.PermissionDenied => 403,
            RpcErrorCode.ResourceExhausted => 429,
            RpcErrorCode.FailedPrecondition => 400,
            RpcErrorCode.Aborted => 409,
            RpcErrorCode.OutOfRange => 400,
            RpcErrorCode.Unimplemented => 501,
            RpcErrorCode.Internal => 500,
            RpcErrorCode.Unavailable => 503,
            RpcErrorCode.DataLoss => 500,
            RpcErrorCode.Unauthenticated => 401,
            _ => 500,
        };

    /// <summary>Maps a non-200 HTTP status code to the corresponding <see cref="RpcErrorCode"/>.</summary>
    public static RpcErrorCode FromHttpStatus(int httpStatus) =>
        httpStatus switch
        {
            400 or 422 => RpcErrorCode.InvalidArgument,
            401 => RpcErrorCode.Unauthenticated,
            403 => RpcErrorCode.PermissionDenied,
            404 => RpcErrorCode.NotFound,
            408 or 504 => RpcErrorCode.DeadlineExceeded,
            409 => RpcErrorCode.AlreadyExists,
            412 => RpcErrorCode.FailedPrecondition,
            416 => RpcErrorCode.OutOfRange,
            429 => RpcErrorCode.ResourceExhausted,
            499 => RpcErrorCode.Cancelled,
            501 => RpcErrorCode.Unimplemented,
            502 or 503 => RpcErrorCode.Unavailable,
            >= 400 and < 500 => RpcErrorCode.FailedPrecondition,
            _ => RpcErrorCode.Internal,
        };

    /// <summary>Converts a wire number (<c>1..16</c>) to an <see cref="RpcErrorCode"/>, defaulting to <see cref="RpcErrorCode.Unknown"/>.</summary>
    public static RpcErrorCode FromWireNumber(int wireNumber) =>
        wireNumber is >= 1 and <= 16 ? (RpcErrorCode)wireNumber : RpcErrorCode.Unknown;

    /// <summary>
    /// Attempts to parse a wire number string (<c>"1".."16"</c>) or canonical name
    /// (case-insensitive, e.g. <c>"not_found"</c>) into an <see cref="RpcErrorCode"/>.
    /// </summary>
    public static bool TryParse(string? raw, out RpcErrorCode code)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            code = RpcErrorCode.Unknown;
            return false;
        }

        string trimmed = raw.Trim();
        if (int.TryParse(trimmed, out int num))
        {
            if (num is >= 1 and <= 16)
            {
                code = (RpcErrorCode)num;
                return true;
            }
            code = RpcErrorCode.Unknown;
            return false;
        }

        switch (trimmed.ToLowerInvariant())
        {
            case "cancelled": code = RpcErrorCode.Cancelled; return true;
            case "unknown": code = RpcErrorCode.Unknown; return true;
            case "invalid_argument": code = RpcErrorCode.InvalidArgument; return true;
            case "deadline_exceeded": code = RpcErrorCode.DeadlineExceeded; return true;
            case "not_found": code = RpcErrorCode.NotFound; return true;
            case "already_exists": code = RpcErrorCode.AlreadyExists; return true;
            case "permission_denied": code = RpcErrorCode.PermissionDenied; return true;
            case "resource_exhausted": code = RpcErrorCode.ResourceExhausted; return true;
            case "failed_precondition": code = RpcErrorCode.FailedPrecondition; return true;
            case "aborted": code = RpcErrorCode.Aborted; return true;
            case "out_of_range": code = RpcErrorCode.OutOfRange; return true;
            case "unimplemented": code = RpcErrorCode.Unimplemented; return true;
            case "internal": code = RpcErrorCode.Internal; return true;
            case "unavailable": code = RpcErrorCode.Unavailable; return true;
            case "data_loss": code = RpcErrorCode.DataLoss; return true;
            case "unauthenticated": code = RpcErrorCode.Unauthenticated; return true;
            default:
                code = RpcErrorCode.Unknown;
                return false;
        }
    }
}
