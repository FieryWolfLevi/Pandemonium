//! A small, dependency-free parser for Valve's KeyValues text format
//! (`libraryfolders.vdf`, `appmanifest_4150720.acf`).
//!
//! The parser handles quoted and bare tokens, escaped characters, nested
//! tables, `//` comments and a UTF-8 BOM. It deliberately keeps duplicate keys
//! in order; lookups return the last occurrence, which matches how Steam reads
//! these files.

use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Table {
    entries: Vec<(String, Value)>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Value {
    Str(String),
    Table(Table),
}

impl Table {
    pub fn get(&self, key: &str) -> Option<&Value> {
        self.entries
            .iter()
            .rev()
            .find(|(k, _)| k.eq_ignore_ascii_case(key))
            .map(|(_, v)| v)
    }

    pub fn get_str(&self, key: &str) -> Option<&str> {
        match self.get(key)? {
            Value::Str(s) => Some(s),
            Value::Table(_) => None,
        }
    }

    pub fn get_table(&self, key: &str) -> Option<&Table> {
        match self.get(key)? {
            Value::Table(t) => Some(t),
            Value::Str(_) => None,
        }
    }

    pub fn iter(&self) -> impl Iterator<Item = (&str, &Value)> {
        self.entries.iter().map(|(k, v)| (k.as_str(), v))
    }

    #[allow(dead_code)]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    #[allow(dead_code)]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    fn push(&mut self, key: String, value: Value) {
        self.entries.push((key, value));
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VdfError {
    pub line: usize,
    pub message: String,
}

impl fmt::Display for VdfError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "line {}: {}", self.line, self.message)
    }
}

impl std::error::Error for VdfError {}

pub fn parse(input: &str) -> Result<Table, VdfError> {
    let mut parser = Parser {
        bytes: input.as_bytes(),
        pos: 0,
        line: 1,
    };
    parser.skip_bom();
    parser.skip_space();
    let table = if parser.peek() == Some(b'{') {
        parser.pos += 1;
        parser.parse_table(true)?
    } else {
        parser.parse_table(false)?
    };
    parser.skip_space();
    if parser.pos < parser.bytes.len() {
        return Err(parser.error("unexpected trailing data"));
    }
    Ok(table)
}

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
    line: usize,
}

impl<'a> Parser<'a> {
    fn skip_bom(&mut self) {
        if self.bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
            self.pos = 3;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn bump(&mut self) -> Option<u8> {
        let b = self.peek()?;
        self.pos += 1;
        if b == b'\n' {
            self.line += 1;
        }
        Some(b)
    }

    fn skip_space(&mut self) {
        loop {
            match self.peek() {
                Some(b' ' | b'\t' | b'\r' | b'\n') => {
                    self.bump();
                }
                Some(b'/') if self.bytes.get(self.pos + 1) == Some(&b'/') => {
                    while let Some(b) = self.bump() {
                        if b == b'\n' {
                            break;
                        }
                    }
                }
                _ => break,
            }
        }
    }

    fn parse_table(&mut self, close: bool) -> Result<Table, VdfError> {
        let mut table = Table::default();
        loop {
            self.skip_space();
            match self.peek() {
                None => {
                    if close {
                        return Err(self.error("unexpected end of file, expected '}'"));
                    }
                    return Ok(table);
                }
                Some(b'}') => {
                    if !close {
                        return Err(self.error("unexpected '}'"));
                    }
                    self.pos += 1;
                    return Ok(table);
                }
                _ => {}
            }

            let key = self.parse_token()?;
            if key.is_empty() {
                return Err(self.error("empty key"));
            }
            self.skip_space();
            let value = match self.peek() {
                Some(b'{') => {
                    self.pos += 1;
                    Value::Table(self.parse_table(true)?)
                }
                Some(b'}') => {
                    return Err(self.error(format!("missing value for key \"{key}\"")));
                }
                None => return Err(self.error(format!("missing value for key \"{key}\""))),
                _ => Value::Str(self.parse_token()?),
            };
            table.push(key, value);

            if !close {
                // At the top level, keep going until EOF.
                continue;
            }
        }
    }

    fn parse_token(&mut self) -> Result<String, VdfError> {
        self.skip_space();
        if self.peek() == Some(b'"') {
            self.pos += 1;
            let mut out = String::new();
            loop {
                let Some(b) = self.bump() else {
                    return Err(self.error("unterminated quoted string"));
                };
                match b {
                    b'"' => return Ok(out),
                    b'\\' => {
                        let Some(escaped) = self.bump() else {
                            return Err(self.error("unterminated escape sequence"));
                        };
                        match escaped {
                            b'\\' => out.push('\\'),
                            b'"' => out.push('"'),
                            b'n' => out.push('\n'),
                            b't' => out.push('\t'),
                            b'r' => out.push('\r'),
                            // Valve only defines \\ and \"; keep unknown escapes
                            // as the literal character so paths are not mangled.
                            other => out.push(other as char),
                        }
                    }
                    other => {
                        if other < 0x80 {
                            out.push(other as char);
                        } else {
                            // Re-decode UTF-8 from the source so non-ASCII paths
                            // survive byte-by-byte parsing.
                            self.pos -= 1;
                            let rest = std::str::from_utf8(&self.bytes[self.pos..])
                                .map_err(|_| self.error("invalid UTF-8"))?;
                            let ch = rest
                                .chars()
                                .next()
                                .ok_or_else(|| self.error("invalid UTF-8"))?;
                            self.pos += ch.len_utf8();
                            out.push(ch);
                        }
                    }
                }
            }
        }

        let mut out = Vec::new();
        while let Some(b) = self.peek() {
            if b.is_ascii_whitespace() || b == b'{' || b == b'}' {
                break;
            }
            if b == b'/' && self.bytes.get(self.pos + 1) == Some(&b'/') {
                break;
            }
            out.push(b);
            self.bump();
        }
        String::from_utf8(out).map_err(|_| self.error("invalid UTF-8 in token"))
    }

    fn error(&self, message: impl Into<String>) -> VdfError {
        VdfError {
            line: self.line,
            message: message.into(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LIBRARY_FOLDERS: &str = r#"
"libraryfolders"
{
    "contentstatsid"    "1234567890123456789"
    "0"
    {
        "path"      "/home/user/.local/share/Steam"
        "label"     ""
        "apps"
        {
            "4150720"   "123456"
        }
    }
    "1"
    {
        "path"      "/mnt/Games/SteamLibrary"
        "apps" { "4150720" "123456" }
    }
    "2"
    {
        "path"      "D:\\Steam Library"
    }
}
"#;

    #[test]
    fn parses_library_folders() {
        let root = parse(LIBRARY_FOLDERS).expect("parse");
        let folders = root.get_table("libraryfolders").expect("table");
        assert_eq!(folders.len(), 4);
        let lib1 = folders.get_table("1").expect("lib 1");
        assert_eq!(lib1.get_str("path"), Some("/mnt/Games/SteamLibrary"));
        assert_eq!(
            folders
                .get_table("0")
                .unwrap()
                .get_table("apps")
                .unwrap()
                .get_str("4150720"),
            Some("123456")
        );
        let lib2 = folders.get_table("2").unwrap();
        assert_eq!(lib2.get_str("path"), Some("D:\\Steam Library"));
    }

    #[test]
    fn parses_app_manifest() {
        let acf = r#"
"AppState"
{
    "appid"      "4150720"
    "name"       "PUKEY GODDESS SHOT TRICK"
    "StateFlags" "4"
    "installdir" "PUKEY GODDESS SHOT TRICK"
    "buildid"    "17750441"
    "UserConfig" { "language" "english" }
}
"#;
        let root = parse(acf).expect("parse");
        let app = root.get_table("AppState").expect("AppState");
        assert_eq!(app.get_str("appid"), Some("4150720"));
        assert_eq!(app.get_str("installdir"), Some("PUKEY GODDESS SHOT TRICK"));
        assert_eq!(app.get_str("buildid"), Some("17750441"));
        assert_eq!(
            app.get_table("UserConfig").unwrap().get_str("language"),
            Some("english")
        );
    }

    #[test]
    fn handles_comments_escapes_and_bom() {
        let text = "\u{feff}// leading comment\n\"root\" {\n  \"quoted\" \"a \\\"b\\\" c\" // tail\n  \"bare\" value\n}\n";
        let root = parse(text).expect("parse");
        let inner = root.get_table("root").expect("root");
        assert_eq!(inner.get_str("quoted"), Some("a \"b\" c"));
        assert_eq!(inner.get_str("bare"), Some("value"));
    }

    #[test]
    fn reports_line_on_error() {
        let err = parse("\"root\"\n{\n  \"key\"\n}\n").expect_err("must fail");
        assert_eq!(err.line, 4);
        assert!(err.message.contains("missing value"));
    }

    #[test]
    fn supports_old_flat_library_format() {
        let text = r#""libraryfolders" { "1" "/games/steam" "2" "/more/games" }"#;
        let root = parse(text).expect("parse");
        let folders = root.get_table("libraryfolders").unwrap();
        assert_eq!(folders.get_str("1"), Some("/games/steam"));
        assert_eq!(folders.get_str("2"), Some("/more/games"));
    }
}
