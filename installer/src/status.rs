//! Read-only install status used by `--status`, the Status screen and Repair.

use crate::discovery::GameInstall;
use crate::error::Result;
#[cfg(target_os = "linux")]
use crate::install::OVERRIDE_NAME;
use crate::manifest::{Manifest, safe_join};
#[cfg(target_os = "linux")]
use crate::precheck;
#[cfg(target_os = "linux")]
use crate::registry;
use crate::release::{Compatibility, LoadedRelease, version_cmp};

#[derive(Debug, Clone)]
pub struct Status {
    pub manifest: Option<Manifest>,
    pub installed_version: Option<String>,
    pub latest_version: Option<String>,
    pub update_available: bool,
    pub missing: Vec<String>,
    /// `None` when the question does not apply or the prefix is unavailable.
    pub override_set: Option<bool>,
    pub override_expected: bool,
    pub compatibility: Compatibility,
}

impl Status {
    pub fn installed(&self) -> bool {
        self.manifest.is_some()
    }

    pub fn needs_repair(&self) -> bool {
        self.installed() && !self.missing.is_empty()
    }

    pub fn compatibility_text(&self) -> &'static str {
        match self.compatibility.compatible {
            Some(true) => "compatible",
            Some(false) => "not compatible",
            None if self.compatibility.declared == "unrestricted" => "unknown (unrestricted)",
            None => "unverified",
        }
    }
}

pub fn status(game: &GameInstall, latest: Option<&LoadedRelease>) -> Result<Status> {
    let manifest = Manifest::load(&game.root)?;

    let mut missing = Vec::new();
    if let Some(manifest) = &manifest {
        for file in &manifest.files {
            let Ok(path) = safe_join(&game.root, &file.path) else {
                missing.push(file.path.clone());
                continue;
            };
            if !path.is_file() {
                missing.push(file.path.clone());
            }
        }
    }

    #[cfg(target_os = "linux")]
    let override_set = precheck::user_reg(game)
        .and_then(|path| registry::get_override(&path, OVERRIDE_NAME).ok())
        .map(|value| value.is_some());
    #[cfg(not(target_os = "linux"))]
    let override_set = None;

    let override_expected = manifest
        .as_ref()
        .is_some_and(|m| m.registry.is_some());

    let installed_version = manifest.as_ref().map(|m| m.loader_version.clone());
    let latest_version = latest.map(|l| l.release.version.clone());
    let update_available = match (&installed_version, &latest_version) {
        (Some(installed), Some(latest)) => {
            version_cmp(latest, installed) == std::cmp::Ordering::Greater
        }
        _ => false,
    };
    let compatibility = latest
        .map(|l| l.release.compatibility(game.build_id.as_deref()))
        .unwrap_or(Compatibility {
            compatible: None,
            declared: "unrestricted".to_owned(),
        });

    Ok(Status {
        manifest,
        installed_version,
        latest_version,
        update_available,
        missing,
        override_set,
        override_expected,
        compatibility,
    })
}
