package skir_client

import (
	"net/http"
	"sort"
	"strings"
)

// HeaderEntry represents a single (key, value) pair in [Headers].
// Key is always normalized to lowercase.
type HeaderEntry struct {
	Key   string
	Value string
}

// Headers is a case-insensitive, multi-value HTTP/RPC header container.
//
// All keys are normalized to lowercase ASCII. The zero value of Headers is a
// valid empty header collection.
type Headers struct {
	values map[string][]string
}

// NewHeaders creates an empty [Headers] collection.
func NewHeaders() Headers {
	return Headers{}
}

// HeadersFromMap constructs [Headers] from a single-value map.
func HeadersFromMap(m map[string]string) Headers {
	if len(m) == 0 {
		return Headers{}
	}
	h := Headers{values: make(map[string][]string, len(m))}
	for k, v := range m {
		h.Set(k, v)
	}
	return h
}

// HeadersFromMultiMap constructs [Headers] from a multi-value map.
func HeadersFromMultiMap(m map[string][]string) Headers {
	if len(m) == 0 {
		return Headers{}
	}
	h := Headers{values: make(map[string][]string, len(m))}
	for k, vals := range m {
		for _, v := range vals {
			h.Append(k, v)
		}
	}
	return h
}

// HeadersFromHttpHeader constructs [Headers] from a standard library [http.Header].
func HeadersFromHttpHeader(hh http.Header) Headers {
	return HeadersFromMultiMap(hh)
}

func normalizeHeaderKey(key string) string {
	return strings.ToLower(strings.TrimSpace(key))
}

// Set replaces all existing values for key with a single value.
func (h *Headers) Set(key, value string) {
	k := normalizeHeaderKey(key)
	if k == "" {
		return
	}
	if h.values == nil {
		h.values = make(map[string][]string)
	}
	h.values[k] = []string{value}
}

// Append adds value to the list of values associated with key.
func (h *Headers) Append(key, value string) {
	k := normalizeHeaderKey(key)
	if k == "" {
		return
	}
	if h.values == nil {
		h.values = make(map[string][]string)
	}
	h.values[k] = append(h.values[k], value)
}

// Delete removes all values associated with key.
func (h *Headers) Delete(key string) {
	if h.values == nil {
		return
	}
	delete(h.values, normalizeHeaderKey(key))
}

// Get returns all values for key joined with ", ", or "" if key is absent.
// This matches the standard Web Fetch Headers.get() semantics.
func (h Headers) Get(key string) string {
	vals := h.values[normalizeHeaderKey(key)]
	if len(vals) == 0 {
		return ""
	}
	if len(vals) == 1 {
		return vals[0]
	}
	return strings.Join(vals, ", ")
}

// GetFirst returns the first value associated with key and true, or ("", false)
// if key is absent.
func (h Headers) GetFirst(key string) (string, bool) {
	vals := h.values[normalizeHeaderKey(key)]
	if len(vals) == 0 {
		return "", false
	}
	return vals[0], true
}

// GetAll returns a defensive copy of all values associated with key, or nil if
// key is absent.
func (h Headers) GetAll(key string) []string {
	vals := h.values[normalizeHeaderKey(key)]
	if len(vals) == 0 {
		return nil
	}
	out := make([]string, len(vals))
	copy(out, vals)
	return out
}

// Has reports whether key is present with at least one value.
func (h Headers) Has(key string) bool {
	return len(h.values[normalizeHeaderKey(key)]) > 0
}

// Empty reports whether h contains no headers.
func (h Headers) Empty() bool {
	return len(h.values) == 0
}

// Len returns the number of distinct header keys in h.
func (h Headers) Len() int {
	return len(h.values)
}

// Clone returns a deep copy of h.
func (h Headers) Clone() Headers {
	if len(h.values) == 0 {
		return Headers{}
	}
	out := make(map[string][]string, len(h.values))
	for k, vals := range h.values {
		cp := make([]string, len(vals))
		copy(cp, vals)
		out[k] = cp
	}
	return Headers{values: out}
}

// OverriddenWith returns a new [Headers] starting from h where every key
// present in other replaces any existing values for that key in h.
func (h Headers) OverriddenWith(other Headers) Headers {
	out := h.Clone()
	if len(other.values) == 0 {
		return out
	}
	if out.values == nil {
		out.values = make(map[string][]string, len(other.values))
	}
	for k, vals := range other.values {
		cp := make([]string, len(vals))
		copy(cp, vals)
		out.values[k] = cp
	}
	return out
}

// MergedWith returns a new [Headers] starting from h with every (key, value)
// entry from other appended.
func (h Headers) MergedWith(other Headers) Headers {
	out := h.Clone()
	if len(other.values) == 0 {
		return out
	}
	if out.values == nil {
		out.values = make(map[string][]string, len(other.values))
	}
	for k, vals := range other.values {
		out.values[k] = append(out.values[k], vals...)
	}
	return out
}

// Entries returns all (key, value) pairs sorted by lowercase key, preserving
// insertion order among multiple values for the same key.
func (h Headers) Entries() []HeaderEntry {
	if len(h.values) == 0 {
		return nil
	}
	keys := make([]string, 0, len(h.values))
	for k := range h.values {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var out []HeaderEntry
	for _, k := range keys {
		for _, v := range h.values[k] {
			out = append(out, HeaderEntry{Key: k, Value: v})
		}
	}
	return out
}

// ToMultiMap returns a defensive copy of h as a lowercase-keyed multi-value map.
func (h Headers) ToMultiMap() map[string][]string {
	out := make(map[string][]string, len(h.values))
	for k, vals := range h.values {
		cp := make([]string, len(vals))
		copy(cp, vals)
		out[k] = cp
	}
	return out
}

// ToHttpHeader converts h into a standard library [http.Header].
func (h Headers) ToHttpHeader() http.Header {
	out := make(http.Header, len(h.values))
	for k, vals := range h.values {
		for _, v := range vals {
			out.Add(k, v)
		}
	}
	return out
}
