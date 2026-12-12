//! Minimal HTTPS client with an explicit GitHub host allowlist.
//!
//! Redirects are followed manually (max five) so a response can never send us
//! to an unapproved host.  Downloads are only allowed
//! from `github.com` / `objects.githubusercontent.com` over rustls.

use std::io::Read;
use std::time::Duration;

use crate::error::{Error, Result};

const MAX_REDIRECTS: usize = 5;
const MAX_RESPONSE_BYTES: usize = 32 * 1024 * 1024;

/// Hosts an update check or download may touch.
const ALLOWED_HOSTS: &[&str] = &[
    "github.com",
    "api.github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Fetched {
    Ok { body: Vec<u8>, etag: Option<String> },
    NotModified,
}

pub(crate) trait Http {
    /// GET `url`, optionally with an `If-None-Match` header.
    fn get(&self, url: &str, etag: Option<&str>) -> Result<Fetched>;
}

pub(crate) struct HttpClient {
    agent: ureq::Agent,
}

impl HttpClient {
    pub fn new() -> Self {
        let agent = ureq::AgentBuilder::new()
            // Follow redirects ourselves so every hop is host-checked.
            .redirects(0)
            .timeout_connect(Duration::from_secs(15))
            .timeout_read(Duration::from_secs(60))
            .timeout_write(Duration::from_secs(60))
            .user_agent(&format!("PandemoniumLoader/{}", pndm_common::loader_version()))
            .build();
        Self { agent }
    }

    pub fn get_bytes(&self, url: &str) -> Result<Vec<u8>> {
        match self.get(url, None)? {
            Fetched::Ok { body, .. } => Ok(body),
            Fetched::NotModified => Err(Error::new(format!("unexpected 304 for {url}"))),
        }
    }
}

impl Http for HttpClient {
    fn get(&self, url: &str, etag: Option<&str>) -> Result<Fetched> {
        let mut url = url.to_string();
        for _ in 0..=MAX_REDIRECTS {
            validate_url(&url)?;

            let mut request = self
                .agent
                .get(&url)
                .set("Accept", "application/vnd.github+json, application/json");
            if let Some(etag) = etag {
                request = request.set("If-None-Match", etag);
            }

            let response = match request.call() {
                Ok(response) => response,
                Err(ureq::Error::Status(304, _)) => return Ok(Fetched::NotModified),
                Err(ureq::Error::Status(code, response)) => {
                    if is_redirect(code) {
                        url = redirect_target(&url, &response)?;
                        continue;
                    }
                    return Err(Error::new(format!("GET {url}: HTTP {code}")));
                }
                Err(error) => return Err(Error::new(format!("GET {url}: {error}"))),
            };

            let status = response.status();
            if status == 304 {
                return Ok(Fetched::NotModified);
            }
            if is_redirect(status) {
                url = redirect_target(&url, &response)?;
                continue;
            }
            if status != 200 {
                return Err(Error::new(format!("GET {url}: HTTP {status}")));
            }

            let etag = response.header("ETag").map(str::to_owned);
            let mut body = Vec::new();
            response
                .into_reader()
                .take((MAX_RESPONSE_BYTES + 1) as u64)
                .read_to_end(&mut body)
                .map_err(|error| Error::new(format!("reading {url}: {error}")))?;
            if body.len() > MAX_RESPONSE_BYTES {
                return Err(Error::new(format!(
                    "GET {url}: response larger than {} bytes",
                    MAX_RESPONSE_BYTES
                )));
            }
            return Ok(Fetched::Ok { body, etag });
        }
        Err(Error::new(format!("too many redirects for {url}")))
    }
}

fn is_redirect(status: u16) -> bool {
    matches!(status, 301 | 302 | 303 | 307 | 308)
}

fn redirect_target(base: &str, response: &ureq::Response) -> Result<String> {
    let location = response
        .header("Location")
        .ok_or_else(|| Error::new(format!("redirect without Location from {base}")))?;
    resolve_location(base, location)
}

/// Check the scheme and host of an absolute URL.
pub(crate) fn validate_url(url: &str) -> Result<()> {
    // Browsers/URL parsers may treat `\` as `/`, and whitespace/control
    // characters can make the authority we inspect differ from the one the
    // HTTP client uses.  Reject all of them before parsing.
    if url
        .chars()
        .any(|ch| ch == '\\' || ch.is_whitespace() || ch.is_control())
    {
        return Err(Error::new(format!("invalid character in URL {url}")));
    }
    let host = url_host(url).ok_or_else(|| Error::new(format!("invalid URL {url}")))?;
    if !ALLOWED_HOSTS.contains(&host.as_str()) {
        return Err(Error::new(format!(
            "refusing to contact unapproved host {host:?}"
        )));
    }
    Ok(())
}

/// Lower-cased host of an `https://` URL, without a port or userinfo.
pub(crate) fn url_host(url: &str) -> Option<String> {
    let rest = url.strip_prefix("https://")?;
    let authority = rest.split(['/', '?', '#']).next()?;
    let authority = authority.rsplit('@').next()?;
    let host = authority.split(':').next()?.trim();
    if host.is_empty() || host.starts_with('.') {
        return None;
    }
    if !host
        .bytes()
        .all(|byte| byte.is_ascii_alphanumeric() || byte == b'.' || byte == b'-')
    {
        return None;
    }
    Some(host.to_ascii_lowercase())
}

/// Resolve an HTTP `Location` value, which GitHub usually sends as absolute.
pub(crate) fn resolve_location(base: &str, location: &str) -> Result<String> {
    let location = location.trim();
    if location.starts_with("https://") {
        validate_url(location)?;
        return Ok(location.to_string());
    }
    if location.starts_with("http://") {
        return Err(Error::new(format!(
            "refusing plain-HTTP redirect to {location}"
        )));
    }
    if let Some(scheme_relative) = location.strip_prefix("//") {
        let full = format!("https://{scheme_relative}");
        validate_url(&full)?;
        return Ok(full);
    }

    let base_no_fragment = base.split('#').next().unwrap_or(base);
    let base_origin = origin(base_no_fragment)
        .ok_or_else(|| Error::new(format!("invalid redirect base {base}")))?;
    if location.starts_with('/') {
        let full = format!("{base_origin}{location}");
        validate_url(&full)?;
        return Ok(full);
    }
    let base_dir = base_no_fragment
        .rsplit_once('/')
        .map(|(prefix, _)| prefix)
        .unwrap_or(base_no_fragment);
    let full = format!("{base_dir}/{location}");
    validate_url(&full)?;
    Ok(full)
}

fn origin(url: &str) -> Option<String> {
    let rest = url.strip_prefix("https://")?;
    let authority = rest.split(['/', '?', '#']).next()?;
    Some(format!("https://{authority}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_https_and_github_hosts() {
        assert!(validate_url("https://github.com/a/b").is_ok());
        assert!(validate_url("https://api.github.com/repos/x/y").is_ok());
        assert!(validate_url("https://objects.githubusercontent.com/x").is_ok());
        assert!(validate_url("http://github.com/a").is_err());
        assert!(validate_url("https://evil.example/x").is_err());
        assert!(validate_url("https://github.com.evil.example/x").is_err());
        assert!(validate_url("https://user@evil.example/x").is_err());
        // A backslash or whitespace/control character can be normalised to a
        // different authority by the URL parser.
        assert!(validate_url("https://github.com\\@evil.example/x").is_err());
        assert!(validate_url("https://github.com\\evil.example/x").is_err());
        assert!(validate_url("https://github.com\n/x").is_err());
        assert!(validate_url("https://github.com /x").is_err());
        assert!(validate_url("https://github.com\t/x").is_err());
    }

    #[test]
    fn resolves_redirect_forms() {
        assert_eq!(
            resolve_location(
                "https://github.com/a/b/release.json",
                "https://objects.githubusercontent.com/asset"
            )
            .unwrap(),
            "https://objects.githubusercontent.com/asset"
        );
        assert_eq!(
            resolve_location("https://github.com/a/b/c", "/d/e").unwrap(),
            "https://github.com/d/e"
        );
        assert_eq!(
            resolve_location("https://github.com/a/b/c", "d/e").unwrap(),
            "https://github.com/a/b/d/e"
        );
        assert!(resolve_location("https://github.com/a/b", "http://evil.example").is_err());
        assert!(resolve_location("https://github.com/a/b", "https://evil.example").is_err());
    }

    #[test]
    fn port_and_userinfo_are_ignored_for_host_checks() {
        assert_eq!(
            url_host("https://github.com:443/x").as_deref(),
            Some("github.com")
        );
        assert_eq!(
            url_host("https://token@github.com/x").as_deref(),
            Some("github.com")
        );
    }
}
