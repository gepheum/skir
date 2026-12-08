use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// Formats a [`Duration`] into the compact wire format used by `skir-timeout`
/// (up to 8 ASCII digits followed by `n`, `u`, `m`, `S`, `M`, or `H`).
pub fn format_timeout_header(duration: Duration) -> String {
    let nanos = duration.as_nanos();
    if nanos == 0 {
        return "1m".to_owned();
    }
    if nanos < 1_000 {
        return format!("{nanos}n");
    }
    let micros = nanos.div_ceil(1_000);
    if micros < 1_000 {
        return format!("{micros}u");
    }
    let millis = duration.as_millis().max(1);
    if millis < 100_000_000 {
        return format!("{millis}m");
    }
    let seconds = millis.div_ceil(1_000);
    if seconds < 100_000_000 {
        return format!("{seconds}S");
    }
    let minutes = seconds.div_ceil(60);
    if minutes < 100_000_000 {
        return format!("{minutes}M");
    }
    let hours = minutes.div_ceil(60).min(99_999_999);
    format!("{hours}H")
}

/// Parses a `skir-timeout` (or `grpc-timeout`) wire header value into a
/// [`Duration`], or returns `None` if absent or invalid.
pub fn parse_timeout_header(raw: &str) -> Option<Duration> {
    let trimmed = raw.trim();
    let bytes = trimmed.as_bytes();
    if bytes.len() < 2 || bytes.len() > 9 {
        return None;
    }
    let unit = *bytes.last()?;
    let digits = &trimmed[..trimmed.len() - 1];
    if digits.is_empty() || digits.len() > 8 || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let val: u64 = digits.parse().ok()?;
    match unit {
        b'H' => Some(Duration::from_secs(val.saturating_mul(3_600))),
        b'M' => Some(Duration::from_secs(val.saturating_mul(60))),
        b'S' => Some(Duration::from_secs(val)),
        b'm' => Some(Duration::from_millis(val)),
        b'u' => Some(Duration::from_micros(val)),
        b'n' => Some(Duration::from_nanos(val)),
        _ => None,
    }
}

/// Returns the current Unix epoch timestamp in milliseconds.
pub fn now_epoch_ms() -> i64 {
    system_time_to_epoch_ms(SystemTime::now())
}

/// Converts a [`SystemTime`] into Unix epoch milliseconds.
pub fn system_time_to_epoch_ms(time: SystemTime) -> i64 {
    match time.duration_since(UNIX_EPOCH) {
        Ok(d) => d.as_millis().min(i64::MAX as u128) as i64,
        Err(e) => -(e.duration().as_millis().min(i64::MAX as u128) as i64),
    }
}

/// Converts Unix epoch milliseconds back into a [`SystemTime`].
pub fn epoch_ms_to_system_time(epoch_ms: i64) -> SystemTime {
    if epoch_ms >= 0 {
        UNIX_EPOCH + Duration::from_millis(epoch_ms as u64)
    } else {
        UNIX_EPOCH - Duration::from_millis(epoch_ms.unsigned_abs())
    }
}

/// Resolves the effective Unix epoch-millisecond deadline from relative timeout,
/// absolute deadline, and optional parent call context deadline.
pub fn resolve_effective_deadline_epoch_ms(
    timeout: Option<Duration>,
    deadline: Option<SystemTime>,
    parent_deadline_epoch_ms: Option<i64>,
) -> Option<i64> {
    let mut result = parent_deadline_epoch_ms;
    if let Some(dl) = deadline {
        let d = system_time_to_epoch_ms(dl);
        result = Some(result.map_or(d, |cur| cur.min(d)));
    }
    if let Some(dur) = timeout {
        let now = now_epoch_ms();
        let add_ms = dur.as_millis().min(i64::MAX as u128) as i64;
        let d = now.saturating_add(add_ms);
        result = Some(result.map_or(d, |cur| cur.min(d)));
    }
    result
}
