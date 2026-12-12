//! `TSoftObjectPtr` / `TSoftClassPtr` / `FSoftObjectPath` marshalling.
//!
//! The on-disk/live layout is 40 bytes on x64:
//!
//! ```text
//! +0x00 FWeakObjectPtr { int32 ObjectIndex, int32 ObjectSerialNumber }
//! +0x08 FSoftObjectPath {
//!          FTopLevelAssetPath { FName PackageName, FName AssetName }
//!          FString SubPathString { TCHAR* Data, int32 Num, int32 Max }
//!       }
//! ```
//!
//! [`parse`] accepts `"/Game/Dir/Asset[.Asset][:SubPath]"` and returns the
//! `(PackageName, AssetName, SubPath)` triple the engine stores.  Reading
//! renders the same spelling back; a `SubPathString` is preserved on read but
//! intentionally not written (the engine's `LoadAsset_Blocking` milestones only
//! ever need the top-level asset path), matching `call.rs`.
//!
//! Writes zero the weak-pointer cache and the `SubPathString` before storing the
//! two `FName`s.  The previous `SubPathString` buffer, if any, is engine-owned
//! and is deliberately not freed for the same reason as `write.rs`: this layer
//! never releases memory it did not allocate.

use pndm_scan::layout::{read_u32, Memory};

/// `sizeof(TSoftObjectPtr)` / `sizeof(FSoftObjectPath)` on x64.
pub const SOFT_OBJECT_SIZE: usize = 40;
const PACKAGE_OFFSET: usize = 8;
const ASSET_OFFSET: usize = 16;
const SUB_PATH_OFFSET: usize = 24;

/// Split `"/Game/Dir/Asset[.Asset][:Sub]"` into
/// `(PackageName, AssetName, SubPath)`.
///
/// Dot-less paths default the asset name to the last `/` segment.  The package
/// name keeps its full `/Game/...` spelling because that is what
/// `FTopLevelAssetPath::PackageName` stores.  A `:` suffix is the asset
/// sub-path (`FSoftObjectPath::SubPathString`).
pub fn parse(path: &str) -> Result<(String, String, String), String> {
    let trimmed = path.trim();
    if trimmed.is_empty() {
        return Err("soft object path is empty".to_string());
    }
    let (core, sub_path) = match trimmed.split_once(':') {
        Some((core, sub)) => (core, sub),
        None => (trimmed, ""),
    };
    if core.is_empty() {
        return Err(format!("soft object path {path:?} has no package name"));
    }
    let leaf_start = core.rfind('/').map(|index| index + 1).unwrap_or(0);
    let leaf = &core[leaf_start..];
    if leaf.is_empty() {
        return Err(format!("soft object path {path:?} has no asset name"));
    }
    let (package, asset) = match leaf.rfind('.') {
        Some(dot) if dot > 0 && dot + 1 < leaf.len() => (
            core[..leaf_start + dot].to_string(),
            leaf[dot + 1..].to_string(),
        ),
        Some(_) => {
            return Err(format!(
                "soft object path {path:?} has an empty package or asset name"
            ))
        }
        None => (core.to_string(), leaf.to_string()),
    };
    Ok((package, asset, sub_path.to_string()))
}

/// Render `PackageName` / `AssetName` / `SubPathString` as
/// `"/Game/Dir/Asset.Asset[:Sub]"`.
///
/// `None` (`FName` index 0) and the reserved `"None"` spelling both mean "not
/// set" and are skipped.
pub fn format(package: &str, asset: &str, sub_path: &str) -> String {
    let package = package.trim_end_matches('.');
    let package = if package.is_empty() || package == "None" {
        ""
    } else {
        package
    };
    let asset = if asset.is_empty() || asset == "None" {
        ""
    } else {
        asset
    };
    let mut out = String::with_capacity(package.len() + asset.len() + sub_path.len() + 2);
    out.push_str(package);
    if !asset.is_empty() {
        if !out.is_empty() {
            out.push('.');
        }
        out.push_str(asset);
    }
    if !sub_path.is_empty() {
        out.push(':');
        out.push_str(sub_path);
    }
    out
}

/// Read a 40-byte soft object path at `base`.
///
/// `name` renders an `FName`; an unresolvable name is treated as "not set" so a
/// stale pointer in a half-initialized property degrades to an empty path
/// instead of an error.
pub fn read(
    memory: &dyn Memory,
    base: usize,
    mut name: impl FnMut(u32, u32) -> Option<String>,
) -> Option<String> {
    let package_index = read_u32(memory, base.checked_add(PACKAGE_OFFSET)?)?;
    let package_number = read_u32(memory, base.checked_add(PACKAGE_OFFSET + 4)?)?;
    let asset_index = read_u32(memory, base.checked_add(ASSET_OFFSET)?)?;
    let asset_number = read_u32(memory, base.checked_add(ASSET_OFFSET + 4)?)?;
    let package = name(package_index, package_number).unwrap_or_default();
    let asset = name(asset_index, asset_number).unwrap_or_default();
    let sub_path = read_fstring(memory, base.checked_add(SUB_PATH_OFFSET)?).unwrap_or_default();
    Some(format(&package, &asset, &sub_path))
}

/// Write a soft object path at `base`.
///
/// `find` interns an `FName`.  Both names are resolved before the first byte is
/// written, so a bad path leaves the property untouched.
pub fn write(
    memory: &dyn Memory,
    base: usize,
    path: &str,
    mut find: impl FnMut(&str) -> Option<(u32, u32)>,
) -> Result<(), String> {
    if path.trim().is_empty() {
        // Clearing a soft reference: zero the weak cache, both names and the
        // sub-path header.  The old sub-path buffer is engine-owned and is not
        // freed here.
        let block = [0u8; SOFT_OBJECT_SIZE];
        return if memory.write_into(base, &block) {
            Ok(())
        } else {
            Err(format!(
                "cannot clear {SOFT_OBJECT_SIZE} soft object bytes at {base:#x}"
            ))
        };
    }
    let (package, asset, _sub_path) = parse(path)?;
    let (package_index, package_number) =
        find(&package).ok_or_else(|| format!("FName constructor failed for {package:?}"))?;
    let (asset_index, asset_number) =
        find(&asset).ok_or_else(|| format!("FName constructor failed for {asset:?}"))?;
    let mut block = [0u8; SOFT_OBJECT_SIZE];
    block[PACKAGE_OFFSET..PACKAGE_OFFSET + 4].copy_from_slice(&package_index.to_le_bytes());
    block[PACKAGE_OFFSET + 4..PACKAGE_OFFSET + 8].copy_from_slice(&package_number.to_le_bytes());
    block[ASSET_OFFSET..ASSET_OFFSET + 4].copy_from_slice(&asset_index.to_le_bytes());
    block[ASSET_OFFSET + 4..ASSET_OFFSET + 8].copy_from_slice(&asset_number.to_le_bytes());
    if !memory.write_into(base, &block) {
        return Err(format!(
            "cannot write {SOFT_OBJECT_SIZE} soft object bytes at {base:#x}"
        ));
    }
    Ok(())
}

/// Read a 16-byte `FString` header plus its UTF-16 payload from process memory.
fn read_fstring(memory: &dyn Memory, base: usize) -> Option<String> {
    let data = pndm_scan::layout::read_ptr(memory, base)?;
    let num = read_u32(memory, base.checked_add(8)?)? as i32;
    if data == 0 || num <= 0 {
        return Some(String::new());
    }
    let units = (num as usize).checked_sub(1)?;
    if units > 1_000_000 {
        return None;
    }
    let mut bytes = vec![0u8; units.checked_mul(2)?];
    if !memory.read_into(data, &mut bytes) {
        return None;
    }
    let wide = bytes
        .as_chunks::<2>().0.iter()
        .map(|pair| u16::from_le_bytes([pair[0], pair[1]]))
        .take_while(|unit| *unit != 0)
        .collect::<Vec<_>>();
    Some(String::from_utf16_lossy(&wide))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_forms() {
        assert_eq!(
            parse("/Game/Dir/Asset.Asset").unwrap(),
            (
                "/Game/Dir/Asset".to_string(),
                "Asset".to_string(),
                String::new()
            )
        );
        assert_eq!(
            parse("/Game/Dir/Asset").unwrap(),
            (
                "/Game/Dir/Asset".to_string(),
                "Asset".to_string(),
                String::new()
            )
        );
        assert_eq!(
            parse("/Game/Dir/Asset.Asset:Sub").unwrap(),
            (
                "/Game/Dir/Asset".to_string(),
                "Asset".to_string(),
                "Sub".to_string()
            )
        );
        assert!(parse("").is_err());
        assert!(parse("/Game/Dir/").is_err());
        assert!(parse("/Game/Dir/Asset.").is_err());
    }

    #[test]
    fn format_round_trips() {
        assert_eq!(
            format("/Game/Dir/Asset", "Asset", ""),
            "/Game/Dir/Asset.Asset"
        );
        assert_eq!(
            format("/Game/Dir/Asset", "Asset", "Sub"),
            "/Game/Dir/Asset.Asset:Sub"
        );
        assert_eq!(format("None", "None", ""), "");
        assert_eq!(format("", "", ""), "");
    }
}
