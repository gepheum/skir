package skirrpc

import skir "github.com/gepheum/skir-go-client"

// ServingStatus represents the health status of a service reported by
// [HealthCheckMethod], [HealthWatchMethod], and GET /healthz.
type ServingStatus string

const (
	ServingStatusUnknown        ServingStatus = "UNKNOWN"
	ServingStatusServing        ServingStatus = "SERVING"
	ServingStatusNotServing     ServingStatus = "NOT_SERVING"
	ServingStatusServiceUnknown ServingStatus = "SERVICE_UNKNOWN"
)

// HealthCheckMethod is the built-in unary health check method (number -1).
// Request is the service name ("" for overall server health); response is a
// [ServingStatus] string.
var HealthCheckMethod = skir.NewMethod(
	"skir.health.Check",
	-1,
	skir.StringSerializer(),
	skir.StringSerializer(),
	"Checks the serving status of a service (empty string for overall server health).",
)

// HealthWatchMethod is the built-in response-streaming health watch method
// (number -2). Request is the service name; server immediately emits the
// current [ServingStatus] (or "SERVICE_UNKNOWN" if unregistered) and streams
// deduplicated status changes until cancelled.
var HealthWatchMethod = skir.NewResponseStreamingMethod(
	"skir.health.Watch",
	-2,
	skir.StringSerializer(),
	skir.StringSerializer(),
	"Watches the serving status of a service, streaming changes until cancelled.",
)
