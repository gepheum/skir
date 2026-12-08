use std::collections::HashMap;
use std::pin::Pin;
use std::sync::{LazyLock, Mutex};
use std::task::{Context, Poll};

use futures_core::Stream;
use skir_client::{Method, ResponseStreamingMethod, RpcError, RpcErrorCode, Serializer};
use tokio::sync::mpsc;

/// Serving status values reported by SkirRPC's built-in health checking service
/// (`skir.health.Check`, `skir.health.Watch`, and `GET /healthz`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ServingStatus {
    /// The service is healthy and accepting traffic (`"SERVING"`).
    Serving,
    /// The service is not accepting traffic (`"NOT_SERVING"`).
    NotServing,
    /// Health status is unknown (`"UNKNOWN"`).
    Unknown,
    /// Used by `skir.health.Watch` when the requested service name has not been
    /// registered (`"SERVICE_UNKNOWN"`).
    ServiceUnknown,
}

impl ServingStatus {
    /// Canonical uppercase wire string (`"SERVING"`, `"NOT_SERVING"`,
    /// `"UNKNOWN"`, or `"SERVICE_UNKNOWN"`).
    pub const fn as_str(&self) -> &'static str {
        match self {
            ServingStatus::Serving => "SERVING",
            ServingStatus::NotServing => "NOT_SERVING",
            ServingStatus::Unknown => "UNKNOWN",
            ServingStatus::ServiceUnknown => "SERVICE_UNKNOWN",
        }
    }

    /// Parses a wire string into a [`ServingStatus`], or `None` if unrecognized.
    pub fn from_wire_str(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_uppercase().as_str() {
            "SERVING" => Some(ServingStatus::Serving),
            "NOT_SERVING" => Some(ServingStatus::NotServing),
            "UNKNOWN" => Some(ServingStatus::Unknown),
            "SERVICE_UNKNOWN" => Some(ServingStatus::ServiceUnknown),
            _ => None,
        }
    }
}

impl std::fmt::Display for ServingStatus {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Built-in Health Check unary method (`"skir.health.Check"`, method number `-1`).
///
/// Accepts a service name (`""` for overall server health) and returns the wire
/// string of its [`ServingStatus`].
pub fn health_check_method() -> &'static Method<String, String> {
    static METHOD: LazyLock<Method<String, String>> = LazyLock::new(|| {
        Method::new(
            "skir.health.Check",
            -1,
            Serializer::string(),
            Serializer::string(),
            "Checks the serving health status of a named service (or '' for the overall server).",
        )
    });
    &METHOD
}

/// Built-in Health Watch server-streaming method (`"skir.health.Watch"`, method
/// number `-2`).
///
/// Immediately emits the current [`ServingStatus`] (or `"SERVICE_UNKNOWN"` if
/// unregistered) and streams deduplicated status changes until cancelled.
pub fn health_watch_method() -> &'static ResponseStreamingMethod<String, String> {
    static METHOD: LazyLock<ResponseStreamingMethod<String, String>> = LazyLock::new(|| {
        ResponseStreamingMethod::new(
            "skir.health.Watch",
            -2,
            Serializer::string(),
            Serializer::string(),
            "Streams serving health status updates for a named service (or '' for the overall server).",
        )
    });
    &METHOD
}

#[derive(Default)]
struct HealthState {
    statuses: HashMap<String, ServingStatus>,
    watchers: HashMap<String, Vec<mpsc::UnboundedSender<ServingStatus>>>,
}

/// Thread-safe health status registry used internally by [`RpcServer`][crate::RpcServer].
pub(crate) struct HealthRegistry {
    state: Mutex<HealthState>,
}

impl Default for HealthRegistry {
    fn default() -> Self {
        Self::new()
    }
}

impl HealthRegistry {
    pub(crate) fn new() -> Self {
        let mut statuses = HashMap::new();
        statuses.insert(String::new(), ServingStatus::Serving);
        Self {
            state: Mutex::new(HealthState {
                statuses,
                watchers: HashMap::new(),
            }),
        }
    }

    pub(crate) fn set_status(&self, service: &str, status: ServingStatus) {
        let mut guard = self.state.lock().unwrap();
        guard.statuses.insert(service.to_owned(), status);
        if let Some(list) = guard.watchers.get_mut(service) {
            list.retain(|tx| tx.send(status).is_ok());
        }
    }

    pub(crate) fn get_status(&self, service: &str) -> Option<ServingStatus> {
        let guard = self.state.lock().unwrap();
        guard.statuses.get(service).copied()
    }

    pub(crate) fn handle_check(&self, service: &str) -> Result<String, RpcError> {
        match self.get_status(service) {
            Some(status) => Ok(status.as_str().to_owned()),
            None => Err(RpcError::new(
                RpcErrorCode::NotFound,
                format!("Unknown health service '{service}'"),
            )),
        }
    }

    pub(crate) fn watch_stream(&self, service: &str) -> HealthWatchStream {
        let (tx, rx) = mpsc::unbounded_channel();
        let mut guard = self.state.lock().unwrap();
        let initial = guard
            .statuses
            .get(service)
            .copied()
            .unwrap_or(ServingStatus::ServiceUnknown);
        let _ = tx.send(initial);
        guard
            .watchers
            .entry(service.to_owned())
            .or_default()
            .push(tx);
        HealthWatchStream {
            rx,
            last_sent: None,
        }
    }
}

pub(crate) struct HealthWatchStream {
    rx: mpsc::UnboundedReceiver<ServingStatus>,
    last_sent: Option<ServingStatus>,
}

impl Stream for HealthWatchStream {
    type Item = Result<String, RpcError>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        loop {
            match self.rx.poll_recv(cx) {
                Poll::Ready(Some(next)) => {
                    if self.last_sent != Some(next) {
                        self.last_sent = Some(next);
                        return Poll::Ready(Some(Ok(next.as_str().to_owned())));
                    }
                }
                Poll::Ready(None) => return Poll::Ready(None),
                Poll::Pending => return Poll::Pending,
            }
        }
    }
}
