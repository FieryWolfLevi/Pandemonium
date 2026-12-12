//! Wayland shells resolve the window's app ID via the XDG applications directory.
//! Keep the portable installer out of application menus and respect packaged entries.
use std::{
    env, fs,
    io::{self, Write},
    path::Path,
};

pub fn register() -> io::Result<()> {
    let data = env::var_os("XDG_DATA_HOME")
        .map(std::path::PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| env::home_dir().map(|home| home.join(".local/share")));
    if let Some(data) = data {
        write_entry(&data, &env::current_exe()?)?;
    }
    Ok(())
}

fn write_entry(data: &Path, exe: &Path) -> io::Result<()> {
    let apps = data.join("applications");
    let entry = apps.join("PandemoniumInstaller.desktop");
    if entry.try_exists()? {
        return Ok(());
    }
    let Some(path) = exe.to_str() else {
        return Ok(());
    };
    if path.chars().any(char::is_control) {
        return Ok(());
    }
    // Exec quoting is parsed after desktop file string escapes.
    let mut command = String::new();
    for c in path.chars() {
        match c {
            '"' | '$' | '`' | '\\' => command.push_str("\\\\"),
            '%' => command.push('%'),
            _ => {}
        }
        if c == '\\' {
            command.push('\\');
        }
        command.push(c);
    }
    let icons = data.join("icons/hicolor/256x256/apps");
    fs::create_dir_all(&icons)?;
    fs::create_dir_all(&apps)?;
    let icon = icons.join("PandemoniumInstaller.png");
    if !icon.try_exists()? {
        fs::File::create_new(icon)?.write_all(super::ICON)?;
    }
    let contents = format!(
        "[Desktop Entry]\nType=Application\nName=Pandemonium Installer\nNoDisplay=true\nTerminal=false\nIcon=PandemoniumInstaller\nExec=\"{command}\"\n"
    );
    fs::File::create_new(entry)?.write_all(contents.as_bytes())
}

#[test]
fn wayland_entry_matches_icon_and_preserves_existing_entry() {
    let root = env::temp_dir().join(format!("pand-desktop-{}", std::process::id()));
    fs::create_dir(&root).unwrap();
    write_entry(&root, Path::new("/test dir/100%")).unwrap();
    write_entry(&root, Path::new("/other")).unwrap();
    let entry = fs::read_to_string(root.join("applications/PandemoniumInstaller.desktop")).unwrap();
    assert!(entry.contains("Exec=\"/test dir/100%%\""));
    assert_eq!(
        fs::read(root.join("icons/hicolor/256x256/apps/PandemoniumInstaller.png")).unwrap(),
        super::ICON
    );
    fs::remove_dir_all(root).unwrap();
}
