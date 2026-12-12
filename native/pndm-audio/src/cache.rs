//! Size-bounded LRU cache for fully decoded audio.

use std::collections::{HashMap, VecDeque};
use std::sync::Arc;

use crate::decode::DecodedAudio;

/// Default decoded-audio memory cap: 256 MiB.
pub const DEFAULT_CACHE_LIMIT: usize = 256 * 1024 * 1024;

struct Entry {
    key: String,
    audio: Arc<DecodedAudio>,
}

/// A small LRU keyed by caller-provided strings (the engine uses path + mtime).
///
/// The cache counts the decoded sample bytes only; bookkeeping overhead is
/// negligible compared to PCM.  A single file larger than the cap is rejected
/// instead of silently bypassing the limit.
pub struct AudioCache {
    limit: usize,
    entries: HashMap<u64, Entry>,
    by_key: HashMap<String, u64>,
    order: VecDeque<u64>,
    bytes: usize,
    next_id: u64,
}

impl AudioCache {
    pub fn new(limit: usize) -> Self {
        Self {
            limit: limit.max(1),
            entries: HashMap::new(),
            by_key: HashMap::new(),
            order: VecDeque::new(),
            bytes: 0,
            next_id: 1,
        }
    }

    /// Look up a key and mark it as most-recently used.
    pub fn get(&mut self, key: &str) -> Option<u64> {
        let id = *self.by_key.get(key)?;
        self.touch(id);
        Some(id)
    }

    /// The decoded audio for an id, if still cached.
    pub fn get_audio(&self, id: u64) -> Option<Arc<DecodedAudio>> {
        self.entries.get(&id).map(|entry| entry.audio.clone())
    }

    /// Insert `audio`, returning its id.  An existing key is not replaced: the
    /// already-cached id is returned instead (the duplicate buffer is dropped).
    pub fn insert(&mut self, key: String, audio: Arc<DecodedAudio>) -> Result<u64, String> {
        if let Some(id) = self.by_key.get(&key).copied() {
            self.touch(id);
            return Ok(id);
        }
        let bytes = audio.bytes();
        if bytes > self.limit {
            return Err(format!(
                "decoded audio needs {} MiB, above the {} MiB cache limit",
                bytes / (1024 * 1024),
                self.limit / (1024 * 1024)
            ));
        }

        let id = self.next_id;
        self.next_id = self.next_id.saturating_add(1);
        self.bytes = self.bytes.saturating_add(bytes);
        self.by_key.insert(key.clone(), id);
        self.entries.insert(id, Entry { key, audio });
        self.order.push_back(id);
        self.evict();
        Ok(id)
    }

    /// Maximum decoded sample bytes this cache can hold.
    pub fn limit(&self) -> usize {
        self.limit
    }

    /// Number of cached entries.
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Approximate decoded sample bytes currently held.
    pub fn bytes(&self) -> usize {
        self.bytes
    }

    fn touch(&mut self, id: u64) {
        if let Some(position) = self.order.iter().position(|candidate| *candidate == id) {
            self.order.remove(position);
        }
        self.order.push_back(id);
    }

    fn evict(&mut self) {
        while self.bytes > self.limit {
            let Some(oldest) = self.order.pop_front() else {
                break;
            };
            if let Some(entry) = self.entries.remove(&oldest) {
                self.bytes = self.bytes.saturating_sub(entry.audio.bytes());
                self.by_key.remove(&entry.key);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn audio(frames: usize) -> Arc<DecodedAudio> {
        Arc::new(
            DecodedAudio::from_interleaved(vec![0.0; frames], 1, 1_000).expect("synthetic audio"),
        )
    }

    #[test]
    fn same_key_returns_the_same_id_without_duplicating_memory() {
        let mut cache = AudioCache::new(1024 * 1024);
        let first = cache.insert("a".into(), audio(10)).unwrap();
        let second = cache.insert("a".into(), audio(10)).unwrap();
        assert_eq!(first, second);
        assert_eq!(cache.len(), 1);
        assert_eq!(cache.get("a"), Some(first));
    }

    #[test]
    fn least_recently_used_entry_is_evicted() {
        // Three 1 KiB entries, cap 2 KiB.
        let mut cache = AudioCache::new(2 * 1024);
        let a = cache.insert("a".into(), audio(256)).unwrap();
        let b = cache.insert("b".into(), audio(256)).unwrap();
        // Touch `a`, making `b` the least recently used.
        assert_eq!(cache.get("a"), Some(a));
        let c = cache.insert("c".into(), audio(256)).unwrap();

        assert_eq!(cache.len(), 2);
        assert!(cache.get_audio(a).is_some());
        assert!(cache.get_audio(b).is_none(), "b should have been evicted");
        assert!(cache.get_audio(c).is_some());
        assert_eq!(cache.bytes(), 2 * 1024);
    }

    #[test]
    fn an_oversized_file_is_rejected_instead_of_breaking_the_cap() {
        let mut cache = AudioCache::new(1024);
        assert!(cache.insert("big".into(), audio(1024)).is_err());
        assert!(cache.is_empty());
        assert_eq!(cache.bytes(), 0);
    }
}
