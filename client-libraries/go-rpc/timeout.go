package skirrpc

import (
	"fmt"
	"math"
	"strconv"
	"strings"
	"time"
)

// FormatTimeoutHeader formats a timeout duration into the compact skir-timeout
// wire header grammar (up to 8 ASCII digits followed by n, u, m, S, M, or H).
func FormatTimeoutHeader(d time.Duration) string {
	ms := int64(math.Ceil(float64(d) / float64(time.Millisecond)))
	if ms < 1 {
		ms = 1
	}
	if ms < 100_000_000 {
		return fmt.Sprintf("%dm", ms)
	}
	sec := (ms + 999) / 1000
	if sec < 100_000_000 {
		return fmt.Sprintf("%dS", sec)
	}
	min := (sec + 59) / 60
	if min < 100_000_000 {
		return fmt.Sprintf("%dM", min)
	}
	hr := (min + 59) / 60
	if hr > 99_999_999 {
		hr = 99_999_999
	}
	return fmt.Sprintf("%dH", hr)
}

// ParseTimeoutHeader parses a skir-timeout (or grpc-timeout) wire header into
// a time.Duration, returning (0, false) if absent or invalid.
func ParseTimeoutHeader(raw string) (time.Duration, bool) {
	s := strings.TrimSpace(raw)
	if len(s) < 2 || len(s) > 9 {
		return 0, false
	}
	unit := s[len(s)-1]
	digits := s[:len(s)-1]
	for i := 0; i < len(digits); i++ {
		if digits[i] < '0' || digits[i] > '9' {
			return 0, false
		}
	}
	val, err := strconv.ParseInt(digits, 10, 64)
	if err != nil || val < 0 {
		return 0, false
	}
	switch unit {
	case 'H':
		return time.Duration(val) * time.Hour, true
	case 'M':
		return time.Duration(val) * time.Minute, true
	case 'S':
		return time.Duration(val) * time.Second, true
	case 'm':
		return time.Duration(val) * time.Millisecond, true
	case 'u':
		d := time.Duration(val) * time.Microsecond
		if d < time.Millisecond && val > 0 {
			return time.Millisecond, true
		}
		return d, true
	case 'n':
		d := time.Duration(val) * time.Nanosecond
		if d < time.Millisecond && val > 0 {
			return time.Millisecond, true
		}
		return d, true
	default:
		return 0, false
	}
}
