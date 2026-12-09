using System.Runtime.CompilerServices;
using System.Threading.Channels;
using SkirClient;

namespace SkirRpc;

/// <summary>Serving status values reported by SkirRPC's built-in health service.</summary>
public enum ServingStatus
{
    /// <summary>The service is healthy and serving requests (<c>"SERVING"</c>).</summary>
    Serving,

    /// <summary>The service is unhealthy or draining (<c>"NOT_SERVING"</c>).</summary>
    NotServing,

    /// <summary>The service health status is unknown (<c>"UNKNOWN"</c>).</summary>
    Unknown,

    /// <summary>The requested service name is not registered (<c>"SERVICE_UNKNOWN"</c>).</summary>
    ServiceUnknown,
}

/// <summary>Conversion helpers for <see cref="ServingStatus"/>.</summary>
public static class ServingStatusExtensions
{
    /// <summary>Converts a <see cref="ServingStatus"/> to its canonical wire string.</summary>
    public static string ToWireString(this ServingStatus status) =>
        status switch
        {
            ServingStatus.Serving => "SERVING",
            ServingStatus.NotServing => "NOT_SERVING",
            ServingStatus.Unknown => "UNKNOWN",
            ServingStatus.ServiceUnknown => "SERVICE_UNKNOWN",
            _ => "UNKNOWN",
        };

    /// <summary>Parses a wire string into a <see cref="ServingStatus"/>.</summary>
    public static ServingStatus Parse(string? raw) =>
        raw?.Trim().ToUpperInvariant() switch
        {
            "SERVING" => ServingStatus.Serving,
            "NOT_SERVING" => ServingStatus.NotServing,
            "SERVICE_UNKNOWN" => ServingStatus.ServiceUnknown,
            _ => ServingStatus.Unknown,
        };
}

/// <summary>Built-in SkirRPC health service method descriptors.</summary>
public static class HealthMethods
{
    /// <summary>
    /// Built-in Health Check unary method (<c>serviceName: string -&gt; ServingStatus</c>).
    /// Method number <c>-1</c> is reserved for SkirRPC health checks.
    /// </summary>
    public static Method<string, string> HealthCheckMethod { get; } = new(
        "skir.health.Check",
        -1,
        "Checks the serving health status of a named service (or '' for the overall server).",
        Serializers.String,
        Serializers.String);

    /// <summary>
    /// Built-in Health Watch server-streaming method (<c>serviceName: string -&gt; stream ServingStatus</c>).
    /// Method number <c>-2</c> is reserved for SkirRPC health watches.
    /// </summary>
    public static ResponseStreamingMethod<string, string> HealthWatchMethod { get; } = new(
        "skir.health.Watch",
        -2,
        "Streams serving health status updates for a named service (or '' for the overall server).",
        Serializers.String,
        Serializers.String);
}

/// <summary>Thread-safe registry managing per-service health status and active watch streams.</summary>
internal sealed class HealthRegistry
{
    private readonly Lock _lock = new();
    private readonly Dictionary<string, ServingStatus> _statuses = new(StringComparer.Ordinal)
    {
        [""] = ServingStatus.Serving,
    };
    private readonly Dictionary<string, HashSet<Action<ServingStatus>>> _watchers = new(StringComparer.Ordinal);

    public void SetStatus(string service, ServingStatus status)
    {
        Action<ServingStatus>[]? snapshot = null;
        lock (_lock)
        {
            _statuses[service] = status;
            if (_watchers.TryGetValue(service, out var set) && set.Count > 0)
                snapshot = [.. set];
        }

        if (snapshot is not null)
        {
            foreach (var listener in snapshot)
                listener(status);
        }
    }

    public ServingStatus? GetStatus(string service)
    {
        lock (_lock)
        {
            return _statuses.TryGetValue(service, out var status) ? status : null;
        }
    }

    public string HandleCheck(string service)
    {
        ServingStatus? status = GetStatus(service);
        if (!status.HasValue)
            throw new RpcException(RpcErrorCode.NotFound, $"Unknown health service '{service}'");
        return status.Value.ToWireString();
    }

    public async IAsyncEnumerable<string> HandleWatchAsync(
        string service,
        [EnumeratorCancellation] CancellationToken cancellationToken)
    {
        var channel = Channel.CreateUnbounded<ServingStatus>(
            new UnboundedChannelOptions { SingleReader = true, SingleWriter = false });

        ServingStatus initial;
        ServingStatus lastSent;
        Action<ServingStatus> listener;

        lock (_lock)
        {
            initial = _statuses.TryGetValue(service, out var current)
                ? current
                : ServingStatus.ServiceUnknown;
            lastSent = initial;
            channel.Writer.TryWrite(initial);

            listener = next =>
            {
                if (next != lastSent)
                {
                    lastSent = next;
                    channel.Writer.TryWrite(next);
                }
            };

            if (!cancellationToken.IsCancellationRequested)
            {
                if (!_watchers.TryGetValue(service, out var set))
                {
                    set = [];
                    _watchers[service] = set;
                }
                set.Add(listener);
            }
        }

        if (cancellationToken.IsCancellationRequested)
        {
            channel.Writer.TryComplete();
            yield break;
        }

        using var reg = cancellationToken.Register(() => channel.Writer.TryComplete());

        try
        {
            await foreach (var status in channel.Reader.ReadAllAsync(CancellationToken.None).ConfigureAwait(false))
            {
                yield return status.ToWireString();
            }
        }
        finally
        {
            lock (_lock)
            {
                if (_watchers.TryGetValue(service, out var set))
                {
                    set.Remove(listener);
                    if (set.Count == 0)
                        _watchers.Remove(service);
                }
            }
        }
    }
}
