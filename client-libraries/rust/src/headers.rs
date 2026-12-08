use std::collections::HashMap;

/// Case-insensitive, multi-value HTTP / SkirRPC headers container.
///
/// Header names are normalized to trimmed ASCII lowercase on write and lookup,
/// while preserving value ordering for each key. Modeled after the standard Web
/// `Headers` API used across SkirRPC client and server libraries.
///
/// # Example
///
/// ```
/// use skir_client::Headers;
///
/// let mut headers = Headers::new();
/// headers.set("Authorization", "Bearer token-123");
/// headers.append("X-Tag", "blue");
/// headers.append("x-tag", "green");
///
/// assert_eq!(headers.get_first("authorization"), Some("Bearer token-123"));
/// assert_eq!(headers.get("X-TAG").as_deref(), Some("blue, green"));
/// assert_eq!(headers.get_all("x-tag"), &["blue".to_owned(), "green".to_owned()]);
/// ```
#[derive(Debug, Clone, Default)]
pub struct Headers {
    entries: Vec<(String, Vec<String>)>,
}

impl Headers {
    /// Creates an empty [`Headers`] container.
    pub fn new() -> Self {
        Self {
            entries: Vec::new(),
        }
    }

    /// Creates an empty [`Headers`] container.
    pub fn empty() -> Self {
        Self::new()
    }

    /// Constructs [`Headers`] by appending each `(name, value)` pair in `pairs`.
    pub fn from_pairs<I, K, V>(pairs: I) -> Self
    where
        I: IntoIterator<Item = (K, V)>,
        K: Into<String>,
        V: Into<String>,
    {
        let mut out = Self::new();
        for (k, v) in pairs {
            out.append(k, v);
        }
        out
    }

    /// Constructs [`Headers`] from a multi-value map (`name -> Vec<value>`).
    pub fn from_multi_map<I, K, V>(map: I) -> Self
    where
        I: IntoIterator<Item = (K, Vec<V>)>,
        K: Into<String>,
        V: Into<String>,
    {
        let mut out = Self::new();
        for (k, vals) in map {
            let key = normalize_name(&k.into());
            if key.is_empty() {
                continue;
            }
            for v in vals {
                out.append_normalized(&key, v.into());
            }
        }
        out
    }

    /// Returns all values associated with `name`, joined by `", "` (matching
    /// the standard Web `Headers.get()` behavior), or `None` if not present.
    pub fn get(&self, name: &str) -> Option<String> {
        let vals = self.find_values(name)?;
        if vals.is_empty() {
            None
        } else if vals.len() == 1 {
            Some(vals[0].clone())
        } else {
            Some(vals.join(", "))
        }
    }

    /// Returns the first value associated with `name`, or `None` if absent.
    pub fn get_first(&self, name: &str) -> Option<&str> {
        self.find_values(name)
            .and_then(|vals| vals.first().map(String::as_str))
    }

    /// Returns the slice of all values associated with `name` (empty slice if absent).
    pub fn get_all(&self, name: &str) -> &[String] {
        self.find_values(name).unwrap_or(&[])
    }

    /// Returns `true` if `name` has at least one value in this container.
    pub fn has(&self, name: &str) -> bool {
        self.find_values(name)
            .map(|vals| !vals.is_empty())
            .unwrap_or(false)
    }

    /// Sets `name` to a single `value`, replacing any existing values for `name`.
    pub fn set(&mut self, name: impl Into<String>, value: impl Into<String>) {
        let key = normalize_name(&name.into());
        if key.is_empty() {
            return;
        }
        let val = value.into();
        if let Some((_, vals)) = self.entries.iter_mut().find(|(k, _)| k == &key) {
            vals.clear();
            vals.push(val);
        } else {
            self.entries.push((key, vec![val]));
        }
    }

    /// Alias for [`Self::set`], replacing any existing values for `name`.
    pub fn insert(&mut self, name: impl Into<String>, value: impl Into<String>) {
        self.set(name, value);
    }

    /// Appends `value` to the list of values for `name` without removing
    /// existing values.
    pub fn append(&mut self, name: impl Into<String>, value: impl Into<String>) {
        let key = normalize_name(&name.into());
        if key.is_empty() {
            return;
        }
        self.append_normalized(&key, value.into());
    }

    /// Deletes all values associated with `name`. Returns `true` if `name` was present.
    pub fn delete(&mut self, name: &str) -> bool {
        let key = normalize_name(name);
        if let Some(pos) = self.entries.iter().position(|(k, _)| k == &key) {
            self.entries.remove(pos);
            true
        } else {
            false
        }
    }

    /// Removes all entries from this container.
    pub fn clear(&mut self) {
        self.entries.clear();
    }

    /// Returns `true` if there are no header values stored.
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Returns the total number of `(name, value)` header pairs stored.
    pub fn len(&self) -> usize {
        self.entries.iter().map(|(_, vals)| vals.len()).sum()
    }

    /// Returns an iterator over distinct lowercase header names.
    pub fn keys(&self) -> impl Iterator<Item = &str> {
        self.entries.iter().map(|(k, _)| k.as_str())
    }

    /// Returns all `(name, value)` pairs as a `Vec` in insertion order.
    pub fn entries(&self) -> Vec<(&str, &str)> {
        self.iter().collect()
    }

    /// Returns an iterator over all `(name, value)` pairs in insertion order.
    pub fn iter(&self) -> impl Iterator<Item = (&str, &str)> {
        self.entries
            .iter()
            .flat_map(|(k, vals)| vals.iter().map(move |v| (k.as_str(), v.as_str())))
    }

    /// Converts these headers into a lowercase multi-value `HashMap<String, Vec<String>>`.
    pub fn to_multi_map(&self) -> HashMap<String, Vec<String>> {
        self.entries
            .iter()
            .map(|(k, vals)| (k.clone(), vals.clone()))
            .collect()
    }

    /// Returns a new [`Headers`] containing `self`'s headers, except that any
    /// header key present in `other` completely replaces `self`'s values for
    /// that key.
    pub fn overridden_with(&self, other: &Headers) -> Headers {
        let mut out = self.clone();
        for (k, _) in &other.entries {
            out.delete(k);
        }
        for (k, v) in other.iter() {
            out.append(k, v);
        }
        out
    }

    /// Returns a new [`Headers`] containing all `(name, value)` pairs from
    /// `self` followed by all `(name, value)` pairs from `other`.
    pub fn merged_with(&self, other: &Headers) -> Headers {
        let mut out = self.clone();
        for (k, v) in other.iter() {
            out.append(k, v);
        }
        out
    }

    fn find_values(&self, name: &str) -> Option<&[String]> {
        let key = normalize_name(name);
        self.entries
            .iter()
            .find(|(k, _)| k == &key)
            .map(|(_, vals)| vals.as_slice())
    }

    fn append_normalized(&mut self, key: &str, val: String) {
        if let Some((_, vals)) = self.entries.iter_mut().find(|(k, _)| k == key) {
            vals.push(val);
        } else {
            self.entries.push((key.to_owned(), vec![val]));
        }
    }
}

impl PartialEq for Headers {
    fn eq(&self, other: &Self) -> bool {
        if self.entries.len() != other.entries.len() {
            return false;
        }
        self.entries
            .iter()
            .all(|(k, vals)| other.get_all(k) == vals.as_slice())
    }
}

impl Eq for Headers {}

impl From<&Headers> for Headers {
    fn from(h: &Headers) -> Self {
        h.clone()
    }
}

impl From<&[(&str, &str)]> for Headers {
    fn from(pairs: &[(&str, &str)]) -> Self {
        Self::from_pairs(pairs.iter().copied())
    }
}

impl<const N: usize> From<[(&str, &str); N]> for Headers {
    fn from(pairs: [(&str, &str); N]) -> Self {
        Self::from_pairs(pairs)
    }
}

impl From<Vec<(&str, &str)>> for Headers {
    fn from(pairs: Vec<(&str, &str)>) -> Self {
        Self::from_pairs(pairs)
    }
}

impl From<&[(String, String)]> for Headers {
    fn from(pairs: &[(String, String)]) -> Self {
        Self::from_pairs(pairs.iter().map(|(k, v)| (k.as_str(), v.as_str())))
    }
}

impl From<Vec<(String, String)>> for Headers {
    fn from(pairs: Vec<(String, String)>) -> Self {
        Self::from_pairs(pairs)
    }
}

impl From<HashMap<String, String>> for Headers {
    fn from(map: HashMap<String, String>) -> Self {
        let mut out = Self::new();
        for (k, v) in map {
            out.set(k, v);
        }
        out
    }
}

impl From<HashMap<&str, &str>> for Headers {
    fn from(map: HashMap<&str, &str>) -> Self {
        let mut out = Self::new();
        for (k, v) in map {
            out.set(k, v);
        }
        out
    }
}

impl From<HashMap<String, Vec<String>>> for Headers {
    fn from(map: HashMap<String, Vec<String>>) -> Self {
        Self::from_multi_map(map)
    }
}

impl<K: Into<String>, V: Into<String>> FromIterator<(K, V)> for Headers {
    fn from_iter<T: IntoIterator<Item = (K, V)>>(iter: T) -> Self {
        Self::from_pairs(iter)
    }
}

impl<'a> IntoIterator for &'a Headers {
    type Item = (&'a str, &'a str);
    type IntoIter = std::vec::IntoIter<(&'a str, &'a str)>;

    fn into_iter(self) -> Self::IntoIter {
        self.entries().into_iter()
    }
}

impl IntoIterator for Headers {
    type Item = (String, String);
    type IntoIter = std::vec::IntoIter<(String, String)>;

    fn into_iter(self) -> Self::IntoIter {
        let owned: Vec<(String, String)> = self
            .entries
            .into_iter()
            .flat_map(|(k, vals)| vals.into_iter().map(move |v| (k.clone(), v)))
            .collect();
        owned.into_iter()
    }
}

fn normalize_name(name: &str) -> String {
    name.trim().to_ascii_lowercase()
}
