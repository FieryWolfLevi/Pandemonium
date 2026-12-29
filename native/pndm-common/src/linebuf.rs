//! Fixed-capacity, UTF-8-safe line formatting with newline integrity.
//!
//! The exception handler formats crash text into stack buffers without
//! allocation. A too-long line is deliberately truncated on a UTF-8 character
//! boundary, reserving one byte for the terminating newline, instead of
//! silently splitting a character or returning a partial line without a newline.

use std::fmt;

/// Fixed-capacity line writer whose content is bounded to `N - 1` bytes so the
/// terminating newline always fits. `fmt::Write::write_str` never fails on
/// capacity; it truncates at a UTF-8 boundary and records that fact.
pub struct BoundedLine<const N: usize> {
    bytes: [u8; N],
    len: usize,
    truncated: bool,
}

impl<const N: usize> BoundedLine<N> {
    pub fn new() -> Self {
        Self {
            bytes: [0u8; N],
            len: 0,
            truncated: false,
        }
    }

    /// Content written so far (without the final newline).
    pub fn as_bytes(&self) -> &[u8] {
        &self.bytes[..self.len]
    }

    /// Whether capacity dropped any part of an attempted write.
    pub fn is_truncated(&self) -> bool {
        self.truncated
    }

    /// Append as much of `text` as fits before the reserved newline slot,
    /// stopping only at a complete UTF-8 character boundary.
    pub fn push_str(&mut self, text: &str) {
        if N == 0 {
            self.truncated |= !text.is_empty();
            return;
        }
        let limit = N - 1;
        for ch in text.chars() {
            let size = ch.len_utf8();
            if self.len + size > limit {
                self.truncated = true;
                break;
            }
            let mut encoded = [0u8; 4];
            let encoded = ch.encode_utf8(&mut encoded);
            self.bytes[self.len..self.len + size].copy_from_slice(encoded.as_bytes());
            self.len += size;
        }
    }

    /// Ensure exactly one terminating newline (if capacity is non-zero) and
    /// return the complete line. Calling this again is idempotent.
    pub fn finish_line(&mut self) -> &[u8] {
        if N == 0 {
            return &self.bytes[..0];
        }
        if (self.len == 0 || self.bytes[self.len - 1] != b'\n') && self.len < N {
            self.bytes[self.len] = b'\n';
            self.len += 1;
        }
        &self.bytes[..self.len]
    }
}

impl<const N: usize> Default for BoundedLine<N> {
    fn default() -> Self {
        Self::new()
    }
}

impl<const N: usize> fmt::Write for BoundedLine<N> {
    fn write_str(&mut self, text: &str) -> fmt::Result {
        self.push_str(text);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::BoundedLine;
    use std::fmt::Write as _;

    #[test]
    fn linebuf_reserves_newline_and_truncates_on_utf8_boundaries() {
        let mut line = BoundedLine::<8>::new();
        line.write_str("1234567").unwrap();
        assert!(!line.is_truncated());
        assert_eq!(line.finish_line(), b"1234567\n");

        let mut line = BoundedLine::<8>::new();
        line.write_str("12345678").unwrap();
        assert!(line.is_truncated());
        assert_eq!(line.finish_line(), b"1234567\n");

        // Capacity 4 reserves one byte: three content bytes. A two-byte
        // character may start but the next character cannot be split.
        let mut line = BoundedLine::<4>::new();
        write!(line, "aéx").unwrap();
        assert!(line.is_truncated());
        assert_eq!(line.finish_line(), "aé\n".as_bytes());

        let mut line = BoundedLine::<3>::new();
        line.write_str("éé").unwrap();
        assert!(line.is_truncated());
        assert_eq!(line.finish_line(), "é\n".as_bytes());

        let mut line = BoundedLine::<1>::new();
        line.write_str("abc").unwrap();
        assert!(line.is_truncated());
        assert_eq!(line.finish_line(), b"\n");

        let mut line = BoundedLine::<0>::new();
        line.write_str("abc").unwrap();
        assert!(line.is_truncated());
        assert_eq!(line.finish_line(), b"");
    }

    #[test]
    fn linebuf_handles_multi_chunk_oversized_text_and_idempotent_finish() {
        let mut line = BoundedLine::<32>::new();
        write!(line, "[PandemoniumLoader] crash: call {}", "x".repeat(200)).unwrap();
        assert!(line.is_truncated());
        let first = line.finish_line().to_vec();
        let second = line.finish_line().to_vec();
        assert_eq!(first, second);
        assert!(first.len() <= 32);
        assert!(first.ends_with(b"\n"));
        assert_eq!(first.iter().filter(|byte| **byte == b'\n').count(), 1);
        assert!(core::str::from_utf8(&first).is_ok());
        assert!(first.starts_with(b"[PandemoniumLoader] crash:"));

        // Newline-containing content still yields one final newline and never
        // leaves an unterminated truncated buffer.
        let mut line = BoundedLine::<16>::new();
        write!(line, "header\n{}\n", "y".repeat(40)).unwrap();
        let bytes = line.finish_line().to_vec();
        assert!(bytes.ends_with(b"\n"));
        assert_eq!(*bytes.last().unwrap(), b'\n');
        assert!(bytes.len() <= 16);
    }
}
