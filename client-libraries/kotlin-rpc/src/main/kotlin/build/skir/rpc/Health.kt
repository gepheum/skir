package build.skir.rpc

import build.skir.Serializers
import build.skir.service.Method
import build.skir.service.ResponseStreamingMethod
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.Flow
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet

/**
 * Health serving status reported by built-in `skir.health.Check` and `skir.health.Watch` RPCs.
 */
enum class ServingStatus(val wireName: String) {
    SERVING("SERVING"),
    NOT_SERVING("NOT_SERVING"),
    UNKNOWN("UNKNOWN"),
    SERVICE_UNKNOWN("SERVICE_UNKNOWN"),
    ;

    companion object {
        fun fromWireName(raw: String): ServingStatus =
            entries.firstOrNull { it.wireName.equals(raw.trim(), ignoreCase = true) } ?: UNKNOWN
    }
}

/**
 * Built-in Health Check unary method (`serviceName: String -> ServingStatus`).
 * Method number `-1` is reserved for SkirRPC health checks.
 */
val HealthCheckMethod: Method<String, String> =
    Method(
        name = "skir.health.Check",
        number = -1L,
        requestSerializer = Serializers.string,
        responseSerializer = Serializers.string,
        doc = "Checks the serving health status of a named service (or '' for the overall server).",
    )

/**
 * Built-in Health Watch server-streaming method (`serviceName: String -> stream ServingStatus`).
 * Method number `-2` is reserved for SkirRPC health watches. Immediately emits
 * the current status and streams updates whenever health changes.
 */
val HealthWatchMethod: ResponseStreamingMethod<String, String> =
    ResponseStreamingMethod(
        name = "skir.health.Watch",
        number = -2L,
        requestSerializer = Serializers.string,
        responseSerializer = Serializers.string,
        doc = "Streams serving health status updates for a named service (or '' for the overall server).",
    )

internal class HealthRegistry {
    private val statuses = ConcurrentHashMap<String, ServingStatus>().apply { put("", ServingStatus.SERVING) }
    private val watchers = ConcurrentHashMap<String, CopyOnWriteArraySet<(ServingStatus) -> Unit>>()

    fun setStatus(
        service: String,
        status: ServingStatus,
    ) {
        statuses[service] = status
        watchers[service]?.forEach { listener -> listener(status) }
    }

    fun getStatus(service: String): ServingStatus? = statuses[service]

    fun handleCheck(service: String): String {
        val status =
            statuses[service]
                ?: throw RpcException(RpcErrorCode.NOT_FOUND, "Unknown health service '$service'")
        return status.wireName
    }

    fun handleWatch(
        service: String,
        cancelJob: Job,
    ): Flow<String> {
        val queue = AsyncPushQueue<String>()
        if (cancelJob.isCompleted) {
            queue.close()
            return queue.asFlow()
        }
        val initial = statuses[service] ?: ServingStatus.SERVICE_UNKNOWN
        queue.push(initial.wireName)
        var lastSent = initial

        val listener: (ServingStatus) -> Unit = { next ->
            synchronized(queue) {
                if (next != lastSent) {
                    lastSent = next
                    queue.push(next.wireName)
                }
            }
        }
        val bucket = watchers.computeIfAbsent(service) { CopyOnWriteArraySet() }
        bucket.add(listener)

        val handle =
            cancelJob.invokeOnCompletion {
                bucket.remove(listener)
                queue.close()
            }

        return queue.asFlow(onCollectorExit = {
            bucket.remove(listener)
            handle.dispose()
            queue.close()
        })
    }
}
