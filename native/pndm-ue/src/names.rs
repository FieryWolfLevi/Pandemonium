//! `FName` to `String` caching.
//!
//! [`NameSource`] is the only engine-facing part: given a `ComparisonIndex` it
//! returns the base name (what `FName::ToString` produces for `Number == 0`).
//! The production implementation lives in [`crate::engine`]; tests use a mock.
//!
//! Names are cached by `(ComparisonIndex, Number)`.  UE renders a non-zero
//! number as `Name_{Number-1}` (`Number == 1` is `Name_0`), which is applied
//! here so the engine call itself always sees `Number == 0`.

use std::collections::HashMap;

/// Raw identity of the reserved `None`/empty `FName`.
///
/// The engine's `FName` constructor reports `None` as `(0, 0)` and treats it as
/// a miss for `FNAME_Find`.  Lua values read from a real `NameProperty` render
/// it as `"None"`, so converting that string back to an `FName` must accept the
/// reserved entry instead of rejecting index `0`.
pub fn reserved_name_key(name: &str) -> Option<(u32, u32)> {
    (name.is_empty() || name.eq_ignore_ascii_case("None")).then_some((0, 0))
}

/// Resolve the base name of an `FName` entry.
///
/// Implementations must never panic and must return `None` on any failure.
pub trait NameSource {
    /// Base name for `comparison_index` (the `Number == 0` rendering).
    fn base_name(&self, comparison_index: u32) -> Option<String>;

    /// Reverse lookup: raw `(ComparisonIndex, Number)` for `name`.
    ///
    /// Implementations backed by the engine's `FName` constructor return the
    /// integer pair without rendering anything.  The default reports "not
    /// supported", which keeps read-only test sources simple.
    fn find_name(&self, _name: &str) -> Option<(u32, u32)> {
        None
    }

    /// Is `comparison_index` inside the caller's known name-pool range?
    ///
    /// Readers that scan an unvalidated array (notably `UEnum::Names`) call
    /// this before handing an index to the engine.  Implementations without a
    /// pool bound keep the permissive default.
    fn index_is_valid(&self, _comparison_index: u32) -> bool {
        true
    }
}

/// `(ComparisonIndex, Number)` cache in front of a [`NameSource`].
pub struct NameCache<S: NameSource> {
    source: S,
    bases: HashMap<u32, String>,
    names: HashMap<(u32, u32), String>,
}

impl<S: NameSource> NameCache<S> {
    pub fn new(source: S) -> Self {
        Self {
            source,
            bases: HashMap::new(),
            names: HashMap::new(),
        }
    }

    pub fn source(&self) -> &S {
        &self.source
    }

    pub fn source_mut(&mut self) -> &mut S {
        &mut self.source
    }

    /// Number of cached `(ComparisonIndex, Number)` entries.
    pub fn len(&self) -> usize {
        self.names.len()
    }

    pub fn is_empty(&self) -> bool {
        self.names.is_empty()
    }

    pub fn clear(&mut self) {
        self.bases.clear();
        self.names.clear();
    }

    /// Resolve `(comparison_index, number)` to a display string.
    ///
    /// The base name is fetched at most once per `ComparisonIndex`; each
    /// `(ComparisonIndex, Number)` result is cached too.
    pub fn name(&mut self, comparison_index: u32, number: u32) -> Option<String> {
        let key = (comparison_index, number);
        if let Some(cached) = self.names.get(&key) {
            return Some(cached.clone());
        }

        let base = self.base_name(comparison_index)?.to_owned();
        let full = if number == 0 {
            base
        } else {
            format!("{base}_{}", number - 1)
        };
        self.names.insert(key, full.clone());
        Some(full)
    }

    fn base_name(&mut self, comparison_index: u32) -> Option<&str> {
        if !self.bases.contains_key(&comparison_index) {
            let base = self.source.base_name(comparison_index)?;
            self.bases.insert(comparison_index, base);
        }
        self.bases.get(&comparison_index).map(String::as_str)
    }
}

#[cfg(test)]
mod tests {
    use super::reserved_name_key;

    #[test]
    fn none_and_empty_map_to_the_reserved_fname() {
        assert_eq!(reserved_name_key("None"), Some((0, 0)));
        assert_eq!(reserved_name_key("none"), Some((0, 0)));
        assert_eq!(reserved_name_key(""), Some((0, 0)));
        assert_eq!(reserved_name_key("MaybeNone"), None);
        assert_eq!(reserved_name_key("WidgetTree"), None);
    }
}
