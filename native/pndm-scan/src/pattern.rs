//! Wildcard signature patterns, e.g. `"48 8B ?? E8"`.
//!
//! Patterns are byte sequences where `??` (or `?`) matches any byte and a
//! single nibble can be masked (`4?`, `?A`).  They are deliberately simple:
//! resolvers combine a signature with structural checks instead of trusting a
//! single byte pattern.

use crate::image::Image;
use crate::pe::Section;
use memchr::memmem;
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PatternByte {
    value: u8,
    mask: u8,
}

impl PatternByte {
    fn wildcard() -> Self {
        Self { value: 0, mask: 0 }
    }

    fn from_pair(hi: char, lo: char) -> Result<Self, PatternError> {
        let value = (nibble(hi, true)? << 4) | nibble(lo, true)?;
        let mask = (if hi == '?' { 0 } else { 0xf0 }) | (if lo == '?' { 0 } else { 0x0f });
        Ok(Self { value, mask })
    }

    #[inline]
    fn matches(self, byte: u8) -> bool {
        byte & self.mask == self.value & self.mask
    }

    pub fn is_exact(self) -> bool {
        self.mask == 0xff
    }
}

fn nibble(c: char, wildcard: bool) -> Result<u8, PatternError> {
    if wildcard && c == '?' {
        return Ok(0);
    }
    c.to_digit(16)
        .map(|v| v as u8)
        .ok_or_else(|| PatternError(format!("invalid pattern character {c:?}")))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PatternError(pub String);

impl fmt::Display for PatternError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for PatternError {}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pattern {
    bytes: Vec<PatternByte>,
    anchor_offset: Option<usize>,
    anchor: Vec<u8>,
}

impl Pattern {
    pub fn parse(text: &str) -> Result<Self, PatternError> {
        let mut bytes = Vec::new();
        for token in text.split_whitespace() {
            let token = token.strip_prefix("0x").unwrap_or(token);
            if token.is_empty() {
                continue;
            }
            if token == "?" || token == "??" {
                bytes.push(PatternByte::wildcard());
                continue;
            }
            let chars: Vec<char> = token.chars().collect();
            if !chars.len().is_multiple_of(2) {
                return Err(PatternError(format!(
                    "pattern token {token:?} has an odd number of hex digits"
                )));
            }
            for pair in chars.as_chunks::<2>().0 {
                bytes.push(PatternByte::from_pair(pair[0], pair[1])?);
            }
        }
        if bytes.is_empty() {
            return Err(PatternError("empty pattern".into()));
        }

        // Pick the longest fully-specified run as a SIMD-friendly anchor.
        let mut best_start = 0usize;
        let mut best_len = 0usize;
        let mut i = 0usize;
        while i < bytes.len() {
            if !bytes[i].is_exact() {
                i += 1;
                continue;
            }
            let start = i;
            while i < bytes.len() && bytes[i].is_exact() {
                i += 1;
            }
            if i - start > best_len {
                best_start = start;
                best_len = i - start;
            }
        }
        let (anchor_offset, anchor) = if best_len >= 1 {
            (
                Some(best_start),
                bytes[best_start..best_start + best_len]
                    .iter()
                    .map(|b| b.value)
                    .collect(),
            )
        } else {
            (None, Vec::new())
        };

        Ok(Self {
            bytes,
            anchor_offset,
            anchor,
        })
    }

    pub fn len(&self) -> usize {
        self.bytes.len()
    }

    pub fn is_empty(&self) -> bool {
        self.bytes.is_empty()
    }

    #[inline]
    pub fn matches_at(&self, haystack: &[u8], start: usize) -> bool {
        let end = match start.checked_add(self.bytes.len()) {
            Some(end) => end,
            None => return false,
        };
        if end > haystack.len() {
            return false;
        }
        self.bytes
            .iter()
            .zip(&haystack[start..end])
            .all(|(pat, &byte)| pat.matches(byte))
    }

    /// Return the RVA of every match in `haystack`, which starts at `base_rva`.
    pub fn find_all(&self, haystack: &[u8], base_rva: u32) -> Vec<u32> {
        let mut out = Vec::new();
        if self.bytes.len() > haystack.len() {
            return out;
        }

        if let Some(anchor_offset) = self.anchor_offset {
            let finder = memmem::Finder::new(&self.anchor);
            for pos in finder.find_iter(haystack) {
                if pos < anchor_offset {
                    continue;
                }
                let start = pos - anchor_offset;
                if self.matches_at(haystack, start) {
                    out.push(base_rva.saturating_add(start as u32));
                }
            }
        } else {
            for start in 0..=haystack.len() - self.bytes.len() {
                if self.matches_at(haystack, start) {
                    out.push(base_rva.saturating_add(start as u32));
                }
            }
        }

        out.sort_unstable();
        out.dedup();
        out
    }

    pub fn find_all_in(&self, image: &dyn Image, section: &Section) -> Vec<u32> {
        match image.section_bytes(section) {
            Some(bytes) => self.find_all(bytes, section.rva),
            None => Vec::new(),
        }
    }

    pub fn find_first(&self, haystack: &[u8], base_rva: u32) -> Option<u32> {
        self.find_all(haystack, base_rva).into_iter().next()
    }

    pub fn count(&self, haystack: &[u8]) -> usize {
        self.find_all(haystack, 0).len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_spaced_and_compact_patterns() {
        let p = Pattern::parse("48 8B ?? E8").unwrap();
        assert_eq!(p.len(), 4);
        assert!(p.matches_at(&[0x48, 0x8b, 0xaa, 0xe8], 0));
        assert!(!p.matches_at(&[0x48, 0x8b, 0xaa, 0xe9], 0));

        let q = Pattern::parse("488B??E8").unwrap();
        assert_eq!(p, q);
    }

    #[test]
    fn nibble_wildcards() {
        let p = Pattern::parse("4? ?A").unwrap();
        assert!(p.matches_at(&[0x48, 0xfa], 0));
        assert!(p.matches_at(&[0x4f, 0x1a], 0));
        assert!(!p.matches_at(&[0x58, 0xfa], 0));
        assert!(!p.matches_at(&[0x48, 0xfb], 0));
    }

    #[test]
    fn finds_all_offsets() {
        let p = Pattern::parse("48 8B ?? E8").unwrap();
        let hay = [0u8, 0x48, 0x8b, 1, 0xe8, 0x48, 0x8b, 2, 0xe8, 0];
        let hits = p.find_all(&hay, 0x1000);
        assert_eq!(hits, vec![0x1001, 0x1005]);
    }

    #[test]
    fn rejects_bad_patterns() {
        assert!(Pattern::parse("").is_err());
        assert!(Pattern::parse("4").is_err());
        assert!(Pattern::parse("zz").is_err());
    }
}
