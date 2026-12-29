//! Black-box CLI regression tests for `pndm validate`, `pndm pack` and
//! `--inspect-json` on original inert manifest fixtures.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::Value;

fn temp_dir(label: &str) -> PathBuf {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let path = std::env::temp_dir().join(format!(
        "pndm-h56-{label}-{}-{stamp}",
        std::process::id()
    ));
    fs::create_dir_all(&path).unwrap();
    path
}

fn bin() -> &'static str {
    env!("CARGO_BIN_EXE_PandemoniumInstaller")
}

fn run(args: &[&str]) -> Output {
    Command::new(bin()).args(args).output().unwrap()
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = 0xffff_ffffu32;
    for &byte in data {
        crc ^= byte as u32;
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0xedb8_8320
            } else {
                crc >> 1
            };
        }
    }
    !crc
}

fn stored_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut central = Vec::new();
    for (name, data) in entries {
        let offset = out.len() as u32;
        let crc = crc32(data);
        let size = data.len() as u32;
        let name = name.as_bytes();
        let name_len = name.len() as u16;
        out.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        out.extend_from_slice(&20u16.to_le_bytes());
        out.extend_from_slice(&0x0800u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&33u16.to_le_bytes());
        out.extend_from_slice(&crc.to_le_bytes());
        out.extend_from_slice(&size.to_le_bytes());
        out.extend_from_slice(&size.to_le_bytes());
        out.extend_from_slice(&name_len.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(name);
        out.extend_from_slice(data);

        central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&0x0800u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&33u16.to_le_bytes());
        central.extend_from_slice(&crc.to_le_bytes());
        central.extend_from_slice(&size.to_le_bytes());
        central.extend_from_slice(&size.to_le_bytes());
        central.extend_from_slice(&name_len.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u32.to_le_bytes());
        central.extend_from_slice(&offset.to_le_bytes());
        central.extend_from_slice(name);
    }
    let cd_offset = out.len() as u32;
    let cd_size = central.len() as u32;
    out.extend_from_slice(&central);
    out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&cd_size.to_le_bytes());
    out.extend_from_slice(&cd_offset.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out
}

fn manifest(extra: &str) -> String {
    format!(
        r#"{{"format":1,"id":"MyMod","name":"My Mod","version":"1.0.0"{extra}}}"#
    )
}

fn write_mod(path: &Path, json: &str) {
    fs::create_dir_all(path).unwrap();
    fs::write(path.join("mod.json"), json).unwrap();
    fs::write(path.join("main.lua"), "Mod.log('inert fixture')\n").unwrap();
}

fn inspect_json(path: &Path) -> Value {
    let output = run(&["--inspect-json", path.to_str().unwrap()]);
    assert!(
        output.status.success(),
        "inspect failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

fn components(report: &Value) -> &Vec<Value> {
    report["components"].as_array().unwrap()
}

fn assert_invalid_manual(report: &Value, label: &str, expected: &str) {
    assert!(
        components(report).iter().all(|c| {
            c["kind"] != "native_mod" && c["decision"] != "native_as_is"
        }),
        "{label}: rejected fixture earned native_as_is: {report}"
    );
    let invalid = components(report)
        .iter()
        .find(|c| {
            c["kind"] == "invalid_manifest"
                && c["files"]
                    .as_array()
                    .is_some_and(|files| files.iter().any(|f| f.as_str().is_some_and(|f| f == "mod.json" || f.ends_with("/mod.json"))))
        })
        .unwrap_or_else(|| panic!("{label}: missing invalid_manifest component: {report}"));
    assert_eq!(invalid["decision"], "manual", "{label}");
    assert_eq!(invalid["counted"], false, "{label}");
    let requirements = invalid["requirements"].as_array().unwrap();
    assert!(
        requirements
            .iter()
            .filter_map(Value::as_str)
            .any(|r| r.contains(expected)),
        "{label}: expected '{expected}' in {requirements:?}"
    );
}

fn invalid_fixtures() -> Vec<(String, String, &'static str)> {
    let long_namespace = "a".repeat(65);
    vec![
        (
            "duplicate_dependencies".to_owned(),
            r#","dependencies":["B","B"]"#.to_owned(),
            "duplicate dependency",
        ),
        (
            "loadAfter_duplicate".to_owned(),
            r#","loadAfter":["B","B"]"#.to_owned(),
            "duplicate loadAfter",
        ),
        (
            "loadAfter_self".to_owned(),
            r#","loadAfter":["MyMod"]"#.to_owned(),
            "loadAfter itself",
        ),
        (
            "loadAfter_invalid_id".to_owned(),
            r#","loadAfter":["bad/id"]"#.to_owned(),
            "not a valid mod id",
        ),
        (
            "loadAfter_wrong_type".to_owned(),
            r#","loadAfter":"B""#.to_owned(),
            "array of mod ids",
        ),
        (
            "loadAfter_non_string".to_owned(),
            r#","loadAfter":["B",1]"#.to_owned(),
            "not a valid mod id",
        ),
        (
            "loadStage_late".to_owned(),
            r#","loadStage":"late""#.to_owned(),
            "loadStage",
        ),
        (
            "loadStage_number".to_owned(),
            r#","loadStage":123"#.to_owned(),
            "loadStage",
        ),
        (
            "saveNamespace_empty".to_owned(),
            r#","saveNamespace":"""#.to_owned(),
            "saveNamespace",
        ),
        (
            "saveNamespace_too_long".to_owned(),
            format!(r#","saveNamespace":"{long_namespace}""#),
            "saveNamespace",
        ),
        (
            "saveNamespace_dotdot".to_owned(),
            r#","saveNamespace":"..""#.to_owned(),
            "saveNamespace",
        ),
        (
            "saveNamespace_dot".to_owned(),
            r#","saveNamespace":".""#.to_owned(),
            "saveNamespace",
        ),
        (
            "saveNamespace_slash".to_owned(),
            r#","saveNamespace":"bad/name""#.to_owned(),
            "saveNamespace",
        ),
        (
            "saveNamespace_number".to_owned(),
            r#","saveNamespace":5"#.to_owned(),
            "saveNamespace",
        ),
        (
            "touchesSave_string".to_owned(),
            r#","touchesSave":"true""#.to_owned(),
            "touchesSave",
        ),
        (
            "touchesSave_number".to_owned(),
            r#","touchesSave":1"#.to_owned(),
            "touchesSave",
        ),
        (
            "permissions_string".to_owned(),
            r#","permissions":"network""#.to_owned(),
            "permissions",
        ),
        (
            "permissions_uppercase".to_owned(),
            r#","permissions":["Network"]"#.to_owned(),
            "lowercase name",
        ),
        (
            "permissions_space".to_owned(),
            r#","permissions":["file read"]"#.to_owned(),
            "lowercase name",
        ),
        (
            "permissions_empty".to_owned(),
            r#","permissions":[""]"#.to_owned(),
            "lowercase name",
        ),
        (
            "permissions_duplicate".to_owned(),
            r#","permissions":["network","network"]"#.to_owned(),
            "duplicate permission",
        ),
        (
            "permissions_non_string".to_owned(),
            r#","permissions":["network",1]"#.to_owned(),
            "lowercase name",
        ),
        (
            "settings_string_unicode_bytes".to_owned(),
            r#","settings":[{"key":"x","type":"string","maxLength":4,"default":"ééé"}]"#
                .to_owned(),
            "text is too long",
        ),
    ]
}

#[test]
fn cli_rejects_invalid_manifests_before_writes_and_preserves_outputs() {
    let root = temp_dir("reject");
    for (name, extra, expected) in invalid_fixtures() {
        let json = manifest(&extra);
        let case = root.join(&name);
        let mod_dir = case.join("MyMod");
        write_mod(&mod_dir, &json);

        let validate = run(&["pndm", "validate", mod_dir.to_str().unwrap()]);
        assert!(
            !validate.status.success(),
            "{name}: pndm validate unexpectedly succeeded: {}",
            String::from_utf8_lossy(&validate.stdout)
        );
        assert!(
            String::from_utf8_lossy(&validate.stderr).contains(expected),
            "{name}: validate stderr missing '{expected}': {}",
            String::from_utf8_lossy(&validate.stderr)
        );

        let out = case.join("existing-out");
        fs::create_dir_all(&out).unwrap();
        let zip_name = "MyMod-1.0.0.zip";
        let zip_sentinel = b"pre-existing zip bytes";
        let sums_sentinel = b"pre-existing sums bytes\n";
        fs::write(out.join(zip_name), zip_sentinel).unwrap();
        fs::write(out.join("SHA256SUMS"), sums_sentinel).unwrap();
        let pack = run(&[
            "pndm",
            "pack",
            mod_dir.to_str().unwrap(),
            "--out",
            out.to_str().unwrap(),
        ]);
        assert!(
            !pack.status.success(),
            "{name}: pndm pack unexpectedly succeeded: {}",
            String::from_utf8_lossy(&pack.stdout)
        );
        assert_eq!(fs::read(out.join(zip_name)).unwrap(), zip_sentinel, "{name}");
        assert_eq!(
            fs::read(out.join("SHA256SUMS")).unwrap(),
            sums_sentinel,
            "{name}"
        );
        let mut names: Vec<String> = fs::read_dir(&out)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        names.sort();
        assert_eq!(
            names,
            vec![zip_name.to_owned(), "SHA256SUMS".to_owned()],
            "{name}"
        );

        let fresh = case.join("fresh-out");
        let pack_fresh = run(&[
            "pndm",
            "pack",
            mod_dir.to_str().unwrap(),
            "--out",
            fresh.to_str().unwrap(),
        ]);
        assert!(!pack_fresh.status.success(), "{name}: fresh pack succeeded");
        assert!(!fresh.exists(), "{name}: rejection created fresh output dir");

        let folder_report = inspect_json(&mod_dir);
        assert_invalid_manual(&folder_report, &format!("{name}/folder"), expected);

        let zip = case.join("invalid.zip");
        fs::write(&zip, stored_zip(&[("mod.json", json.as_bytes())])).unwrap();
        let zip_report = inspect_json(&zip);
        assert_invalid_manual(&zip_report, &format!("{name}/zip"), expected);
    }
    fs::remove_dir_all(root).ok();
}

fn assert_native_control(report: &Value, label: &str, expected_api: &str, expected_name: &str) {
    let native = components(report)
        .iter()
        .find(|c| c["kind"] == "native_mod")
        .unwrap_or_else(|| panic!("{label}: missing native_mod: {report}"));
    assert_eq!(native["decision"], "native_as_is", "{label}");
    assert_eq!(native["counted"], true, "{label}");
    assert_eq!(native["owner"], "MyMod", "{label}");
    assert_eq!(native["name"], expected_name, "{label}");
    assert_eq!(native["version"], "1.0.0", "{label}");
    assert_eq!(native["api"], expected_api, "{label}");
    assert_eq!(native["stable_id"], "MyMod", "{label}");
    assert!(
        components(report).iter().all(|c| c["kind"] != "invalid_manifest"),
        "{label}: valid control contains invalid_manifest"
    );
}

#[test]
fn cli_valid_controls_pack_reinspect_and_preserve_identity() {
    let root = temp_dir("valid");
    let full = manifest(
        r#","api":"^1.4","apiVersion":"^1.4","dependencies":["Dep_A","Dep_B"],"loadAfter":["Opt_A","Opt_B"],"loadStage":"early","saveNamespace":"shared_ns-1.0","touchesSave":true,"permissions":["network","files.read","future.cap"],"settings":[{"key":"x","type":"string","maxLength":6,"default":"ééé"}]"#,
    );
    let mod_dir = root.join("MyMod");
    write_mod(&mod_dir, &full);
    let validate = run(&["pndm", "validate", mod_dir.to_str().unwrap()]);
    assert!(validate.status.success(), "{}", String::from_utf8_lossy(&validate.stderr));
    let stdout = String::from_utf8_lossy(&validate.stdout);
    assert!(stdout.contains("MyMod") && stdout.contains("1.0.0"), "{stdout}");

    let folder_report = inspect_json(&mod_dir);
    assert_native_control(&folder_report, "valid/folder", "^1.4", "My Mod");
    let folder_native = components(&folder_report)
        .iter()
        .find(|c| c["kind"] == "native_mod")
        .unwrap();
    assert_eq!(folder_native["dependencies"], serde_json::json!(["Dep_A", "Dep_B"]));
    assert_eq!(folder_native["load_after"], serde_json::json!(["Opt_A", "Opt_B"]));
    assert_eq!(folder_native["touches_save"], true);
    assert!(
        folder_native["targets"]
            .as_array()
            .unwrap()
            .iter()
            .any(|t| t == "Mods/MyMod/mod.json")
    );

    let out = root.join("existing-out");
    fs::create_dir_all(&out).unwrap();
    let zip_name = "MyMod-1.0.0.zip";
    fs::write(out.join(zip_name), b"old zip bytes").unwrap();
    fs::write(out.join("SHA256SUMS"), b"old sums\n").unwrap();
    let pack = run(&[
        "pndm",
        "pack",
        mod_dir.to_str().unwrap(),
        "--out",
        out.to_str().unwrap(),
    ]);
    assert!(pack.status.success(), "{}", String::from_utf8_lossy(&pack.stderr));
    let zip_path = out.join(zip_name);
    let zip_bytes = fs::read(&zip_path).unwrap();
    assert!(zip_bytes.starts_with(b"PK\x03\x04"));
    assert_ne!(zip_bytes, b"old zip bytes");
    let sums = fs::read_to_string(out.join("SHA256SUMS")).unwrap();
    let (digest, file) = sums.trim_end().split_once("  ").unwrap();
    assert_eq!(file, zip_name);
    assert_eq!(digest.len(), 64);
    assert!(digest.bytes().all(|b| b.is_ascii_hexdigit()));

    let packed_report = inspect_json(&zip_path);
    assert_native_control(&packed_report, "valid/packed-zip", "^1.4", "My Mod");
    let packed_native = components(&packed_report)
        .iter()
        .find(|c| c["kind"] == "native_mod")
        .unwrap();
    assert_eq!(packed_native["dependencies"], serde_json::json!(["Dep_A", "Dep_B"]));
    assert_eq!(packed_native["load_after"], serde_json::json!(["Opt_A", "Opt_B"]));
    assert_eq!(packed_native["touches_save"], true);
    assert!(
        packed_native["targets"]
            .as_array()
            .unwrap()
            .iter()
            .any(|t| t == "Mods/MyMod/mod.json")
    );

    let wrapped = root.join("wrapped.zip");
    fs::write(
        &wrapped,
        stored_zip(&[
            ("MyMod/mod.json", full.as_bytes()),
            ("MyMod/main.lua", b"Mod.log('inert')\n"),
        ]),
    )
    .unwrap();
    let wrapped_report = inspect_json(&wrapped);
    assert_native_control(&wrapped_report, "valid/wrapped-zip", "^1.4", "My Mod");
    let wrapped_native = components(&wrapped_report)
        .iter()
        .find(|c| c["kind"] == "native_mod")
        .unwrap();
    assert_eq!(wrapped_native["dependencies"], serde_json::json!(["Dep_A", "Dep_B"]));
    assert!(
        wrapped_native["targets"]
            .as_array()
            .unwrap()
            .iter()
            .any(|t| t == "Mods/MyMod/main.lua")
    );

    // Legitimate legacy manifest: unknown top-level field, duplicate authors,
    // decimal maxLength and an apiVersion-only effective range remain valid.
    let legacy = r#"{"format":1,"id":"MyMod","name":"Legacy Mod","version":"1.0.0","apiVersion":"^1.5","somethingNew":true,"affectsBalance":false,"authors":["Ada","Ada"],"loadStage":"ready","touchesSave":false,"settings":[{"key":"d","type":"string","maxLength":1.5,"default":"a"}]}"#;
    let legacy_dir = root.join("legacy").join("MyMod");
    write_mod(&legacy_dir, legacy);
    let validate = run(&["pndm", "validate", legacy_dir.to_str().unwrap()]);
    assert!(validate.status.success(), "{}", String::from_utf8_lossy(&validate.stderr));
    let legacy_report = inspect_json(&legacy_dir);
    assert_native_control(&legacy_report, "valid/legacy", "^1.5", "Legacy Mod");
    let legacy_native = components(&legacy_report)
        .iter()
        .find(|c| c["kind"] == "native_mod")
        .unwrap();
    assert_eq!(legacy_native["dependencies"], serde_json::json!([]));
    let legacy_out = root.join("legacy-out");
    let pack = run(&[
        "pndm",
        "pack",
        legacy_dir.to_str().unwrap(),
        "--out",
        legacy_out.to_str().unwrap(),
    ]);
    assert!(pack.status.success(), "{}", String::from_utf8_lossy(&pack.stderr));
    assert!(legacy_out.join("MyMod-1.0.0.zip").is_file());
    fs::remove_dir_all(root).ok();
}

#[test]
fn cli_api_alias_conflict_regression_stays_rejected() {
    let root = temp_dir("alias");
    let cases = [
        (
            "FieldOnly",
            r#"{"format":1,"id":"MyMod","name":"Field Only","version":"1.0.0","apiVersion":"^1.5"}"#,
            true,
            "^1.5",
        ),
        (
            "Both",
            r#"{"format":1,"id":"MyMod","name":"Both","version":"1.0.0","api":"^1.4","apiVersion":"^1.4"}"#,
            true,
            "^1.4",
        ),
        (
            "Conflict",
            r#"{"format":1,"id":"MyMod","name":"Conflict","version":"1.0.0","api":"^1.4","apiVersion":"^1.5"}"#,
            false,
            "cannot disagree",
        ),
        (
            "BadAlias",
            r#"{"format":1,"id":"MyMod","name":"Bad Alias","version":"1.0.0","apiVersion":"not-a-range"}"#,
            false,
            "apiVersion",
        ),
    ];
    for (name, json, valid, expected) in cases {
        let case = root.join(name);
        let mod_dir = case.join("MyMod");
        write_mod(&mod_dir, json);
        let validate = run(&["pndm", "validate", mod_dir.to_str().unwrap()]);
        if valid {
            assert!(
                validate.status.success(),
                "{name}: {}",
                String::from_utf8_lossy(&validate.stderr)
            );
            let report = inspect_json(&mod_dir);
            let display_name = if name == "Both" { "Both" } else { "Field Only" };
            assert_native_control(&report, name, expected, display_name);
        } else {
            assert!(!validate.status.success(), "{name}: conflict/bad alias accepted");
            assert!(
                String::from_utf8_lossy(&validate.stderr).contains(expected),
                "{name}: stderr missing '{expected}': {}",
                String::from_utf8_lossy(&validate.stderr)
            );
            let out = case.join("out");
            fs::create_dir_all(&out).unwrap();
            fs::write(out.join("MyMod-1.0.0.zip"), b"old zip").unwrap();
            fs::write(out.join("SHA256SUMS"), b"old sums\n").unwrap();
            let pack = run(&[
                "pndm",
                "pack",
                mod_dir.to_str().unwrap(),
                "--out",
                out.to_str().unwrap(),
            ]);
            assert!(!pack.status.success(), "{name}: pack accepted");
            assert_eq!(fs::read(out.join("MyMod-1.0.0.zip")).unwrap(), b"old zip");
            assert_eq!(fs::read(out.join("SHA256SUMS")).unwrap(), b"old sums\n");
            let report = inspect_json(&mod_dir);
            assert_invalid_manual(&report, name, expected);
            let zip = case.join("alias.zip");
            fs::write(&zip, stored_zip(&[("mod.json", json.as_bytes())])).unwrap();
            let zip_report = inspect_json(&zip);
            assert_invalid_manual(&zip_report, &format!("{name}/zip"), expected);
        }
    }
    fs::remove_dir_all(root).ok();
}
