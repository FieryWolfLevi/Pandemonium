//! Keybinds with standard Unreal scripting key names and exact modifier matching.
//!
//! Every tick [`pump`] checks whether the foreground window belongs to this
//! process.  Only while focused does it poll `GetAsyncKeyState` for the keys
//! that actually have a bind, edge-detects presses and runs matching callbacks
//! on the game thread.  Polling only registered keys keeps the cost bounded
//! and avoids interfering with the game's own input.
//!
//! Modifier matching is *exact*: a bind registered without
//! modifiers fires only when no Shift/Ctrl/Alt is held, and `Ctrl+F9` fires only
//! while Ctrl is held (Shift/Alt must be up).
//!
//! The key name table mirrors the standard Unreal scripting `Key` table so
//! existing mods and settings keep working.  `ModifierKey` names are `SHIFT`,
//! `CONTROL` and `ALT`.

use std::collections::BTreeMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

/// Identifies a key bind.
pub type BindId = u64;

/// Callback run on the game thread when a bind fires.
pub type KeyCallback = Arc<dyn Fn() + Send + Sync + 'static>;

/// A set of held modifiers.
#[derive(Clone, Copy, PartialEq, Eq, Default, Debug, Hash)]
pub struct Modifiers(u8);

impl Modifiers {
    pub const NONE: Self = Self(0);
    pub const SHIFT: Self = Self(1);
    pub const CONTROL: Self = Self(2);
    pub const ALT: Self = Self(4);
    pub const ALL: Self = Self(7);

    pub const fn from_bits(bits: u8) -> Self {
        Self(bits & Self::ALL.0)
    }

    pub const fn bits(self) -> u8 {
        self.0
    }

    pub const fn contains(self, other: Self) -> bool {
        self.0 & other.0 == other.0
    }

    /// Build a set from the three Booleans a tick poll produces.
    pub const fn from_state(shift: bool, control: bool, alt: bool) -> Self {
        let mut bits = 0;
        if shift {
            bits |= Self::SHIFT.0;
        }
        if control {
            bits |= Self::CONTROL.0;
        }
        if alt {
            bits |= Self::ALT.0;
        }
        Self(bits)
    }

    /// Parse standard `ModifierKey` names (`SHIFT`, `CONTROL`, `ALT`).
    pub fn from_names(names: &[&str]) -> Result<Self, String> {
        let mut modifiers = Self::NONE;
        for name in names {
            modifiers |= match *name {
                "SHIFT" => Self::SHIFT,
                "CONTROL" => Self::CONTROL,
                "ALT" => Self::ALT,
                other => return Err(format!("unknown modifier {other:?}")),
            };
        }
        Ok(modifiers)
    }
}

impl std::ops::BitOr for Modifiers {
    type Output = Self;

    fn bitor(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }
}

impl std::ops::BitOrAssign for Modifiers {
    fn bitor_assign(&mut self, other: Self) {
        self.0 |= other.0;
    }
}

/// Exact-match predicate: a bind fires only when the held modifier set is
/// exactly the registered one.
pub fn modifiers_match(bind: Modifiers, held: Modifiers) -> bool {
    bind == held
}

// ---------------------------------------------------------------------------
// Standard scripting key name table
// ---------------------------------------------------------------------------

/// The complete standard `Key` name table (Microsoft virtual-key codes).
///
/// Aliases exist in the Windows API (`IME_KANA`/`IME_HANGUEL`/`IME_HANGUL` and
/// `IME_HANJA`/`IME_KANJI` share a code); [`key_name`] returns the first entry.
pub static KEY_NAMES: &[(&str, u8)] = &[
    ("LEFT_MOUSE_BUTTON", 0x01),
    ("RIGHT_MOUSE_BUTTON", 0x02),
    ("CANCEL", 0x03),
    ("MIDDLE_MOUSE_BUTTON", 0x04),
    ("XBUTTON_ONE", 0x05),
    ("XBUTTON_TWO", 0x06),
    ("BACKSPACE", 0x08),
    ("TAB", 0x09),
    ("CLEAR", 0x0C),
    ("RETURN", 0x0D),
    ("PAUSE", 0x13),
    ("CAPS_LOCK", 0x14),
    ("IME_KANA", 0x15),
    ("IME_HANGUEL", 0x15),
    ("IME_HANGUL", 0x15),
    ("IME_ON", 0x16),
    ("IME_JUNJA", 0x17),
    ("IME_FINAL", 0x18),
    ("IME_HANJA", 0x19),
    ("IME_KANJI", 0x19),
    ("IME_OFF", 0x1A),
    ("ESCAPE", 0x1B),
    ("IME_CONVERT", 0x1C),
    ("IME_NONCONVERT", 0x1D),
    ("IME_ACCEPT", 0x1E),
    ("IME_MODECHANGE", 0x1F),
    ("SPACE", 0x20),
    ("PAGE_UP", 0x21),
    ("PAGE_DOWN", 0x22),
    ("END", 0x23),
    ("HOME", 0x24),
    ("LEFT_ARROW", 0x25),
    ("UP_ARROW", 0x26),
    ("RIGHT_ARROW", 0x27),
    ("DOWN_ARROW", 0x28),
    ("SELECT", 0x29),
    ("PRINT", 0x2A),
    ("EXECUTE", 0x2B),
    ("PRINT_SCREEN", 0x2C),
    ("INS", 0x2D),
    ("DEL", 0x2E),
    ("HELP", 0x2F),
    ("ZERO", 0x30),
    ("ONE", 0x31),
    ("TWO", 0x32),
    ("THREE", 0x33),
    ("FOUR", 0x34),
    ("FIVE", 0x35),
    ("SIX", 0x36),
    ("SEVEN", 0x37),
    ("EIGHT", 0x38),
    ("NINE", 0x39),
    ("A", 0x41),
    ("B", 0x42),
    ("C", 0x43),
    ("D", 0x44),
    ("E", 0x45),
    ("F", 0x46),
    ("G", 0x47),
    ("H", 0x48),
    ("I", 0x49),
    ("J", 0x4A),
    ("K", 0x4B),
    ("L", 0x4C),
    ("M", 0x4D),
    ("N", 0x4E),
    ("O", 0x4F),
    ("P", 0x50),
    ("Q", 0x51),
    ("R", 0x52),
    ("S", 0x53),
    ("T", 0x54),
    ("U", 0x55),
    ("V", 0x56),
    ("W", 0x57),
    ("X", 0x58),
    ("Y", 0x59),
    ("Z", 0x5A),
    ("LEFT_WIN", 0x5B),
    ("RIGHT_WIN", 0x5C),
    ("APPS", 0x5D),
    ("SLEEP", 0x5F),
    ("NUM_ZERO", 0x60),
    ("NUM_ONE", 0x61),
    ("NUM_TWO", 0x62),
    ("NUM_THREE", 0x63),
    ("NUM_FOUR", 0x64),
    ("NUM_FIVE", 0x65),
    ("NUM_SIX", 0x66),
    ("NUM_SEVEN", 0x67),
    ("NUM_EIGHT", 0x68),
    ("NUM_NINE", 0x69),
    ("MULTIPLY", 0x6A),
    ("ADD", 0x6B),
    ("SEPARATOR", 0x6C),
    ("SUBTRACT", 0x6D),
    ("DECIMAL", 0x6E),
    ("DIVIDE", 0x6F),
    ("F1", 0x70),
    ("F2", 0x71),
    ("F3", 0x72),
    ("F4", 0x73),
    ("F5", 0x74),
    ("F6", 0x75),
    ("F7", 0x76),
    ("F8", 0x77),
    ("F9", 0x78),
    ("F10", 0x79),
    ("F11", 0x7A),
    ("F12", 0x7B),
    ("F13", 0x7C),
    ("F14", 0x7D),
    ("F15", 0x7E),
    ("F16", 0x7F),
    ("F17", 0x80),
    ("F18", 0x81),
    ("F19", 0x82),
    ("F20", 0x83),
    ("F21", 0x84),
    ("F22", 0x85),
    ("F23", 0x86),
    ("F24", 0x87),
    ("NUM_LOCK", 0x90),
    ("SCROLL_LOCK", 0x91),
    ("BROWSER_BACK", 0xA6),
    ("BROWSER_FORWARD", 0xA7),
    ("BROWSER_REFRESH", 0xA8),
    ("BROWSER_STOP", 0xA9),
    ("BROWSER_SEARCH", 0xAA),
    ("BROWSER_FAVORITES", 0xAB),
    ("BROWSER_HOME", 0xAC),
    ("VOLUME_MUTE", 0xAD),
    ("VOLUME_DOWN", 0xAE),
    ("VOLUME_UP", 0xAF),
    ("MEDIA_NEXT_TRACK", 0xB0),
    ("MEDIA_PREV_TRACK", 0xB1),
    ("MEDIA_STOP", 0xB2),
    ("MEDIA_PLAY_PAUSE", 0xB3),
    ("LAUNCH_MAIL", 0xB4),
    ("LAUNCH_MEDIA_SELECT", 0xB5),
    ("LAUNCH_APP1", 0xB6),
    ("LAUNCH_APP2", 0xB7),
    ("OEM_ONE", 0xBA),
    ("OEM_PLUS", 0xBB),
    ("OEM_COMMA", 0xBC),
    ("OEM_MINUS", 0xBD),
    ("OEM_PERIOD", 0xBE),
    ("OEM_TWO", 0xBF),
    ("OEM_THREE", 0xC0),
    ("OEM_FOUR", 0xDB),
    ("OEM_FIVE", 0xDC),
    ("OEM_SIX", 0xDD),
    ("OEM_SEVEN", 0xDE),
    ("OEM_EIGHT", 0xDF),
    ("OEM_102", 0xE2),
    ("IME_PROCESS", 0xE5),
    ("PACKET", 0xE7),
    ("ATTN", 0xF6),
    ("CRSEL", 0xF7),
    ("EXSEL", 0xF8),
    ("EREOF", 0xF9),
    ("PLAY", 0xFA),
    ("ZOOM", 0xFB),
    ("PA1", 0xFD),
    ("OEM_CLEAR", 0xFE),
];

/// Look up a standard `Key` name.  Names are case-sensitive, like the table.
pub fn key_code(name: &str) -> Option<u8> {
    KEY_NAMES
        .iter()
        .find(|(candidate, _)| *candidate == name)
        .map(|(_, code)| *code)
}

/// Canonical name for a virtual-key code (first entry in [`KEY_NAMES`]).
pub fn key_name(code: u8) -> Option<&'static str> {
    KEY_NAMES
        .iter()
        .find(|(_, candidate)| *candidate == code)
        .map(|(name, _)| *name)
}

// Modifier virtual-key codes polled as a group.
const VK_SHIFT: u8 = 0x10;
const VK_CONTROL: u8 = 0x11;
const VK_MENU: u8 = 0x12;

#[cfg(windows)]
pub fn is_game_window_foreground() -> bool {
    use windows_sys::Win32::System::Threading::GetCurrentProcessId;
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        GetForegroundWindow, GetWindowThreadProcessId,
    };

    // SAFETY: both calls are pure queries with valid arguments.
    unsafe {
        let window = GetForegroundWindow();
        if window.is_null() {
            return false;
        }
        let mut process_id = 0u32;
        GetWindowThreadProcessId(window, &mut process_id);
        process_id == GetCurrentProcessId()
    }
}

#[cfg(not(windows))]
pub fn is_game_window_foreground() -> bool {
    false
}

#[cfg(windows)]
fn platform_key_down(code: u8) -> bool {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::GetAsyncKeyState;

    // SAFETY: GetAsyncKeyState only reads keyboard state.  The high bit means
    // "down since the last poll".
    unsafe { GetAsyncKeyState(i32::from(code)) < 0 }
}

#[cfg(not(windows))]
fn platform_key_down(_code: u8) -> bool {
    false
}

// ---------------------------------------------------------------------------
// Bind registry
// ---------------------------------------------------------------------------

struct Bind {
    id: BindId,
    key: u8,
    modifiers: Modifiers,
    callback: KeyCallback,
}

struct Registry {
    binds: Vec<Bind>,
    /// Previous down state for every key that has at least one bind.
    states: BTreeMap<u8, bool>,
    next_id: BindId,
    focused: bool,
}

impl Registry {
    const fn new() -> Self {
        Self {
            binds: Vec::new(),
            states: BTreeMap::new(),
            next_id: 1,
            focused: false,
        }
    }
}

static REGISTRY: Mutex<Registry> = Mutex::new(Registry::new());
static BIND_COUNT: AtomicUsize = AtomicUsize::new(0);

fn lock_registry() -> MutexGuard<'static, Registry> {
    match REGISTRY.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// Register a callback for a key plus an exact modifier set.
///
/// `key` is a standard `Key` name such as `"F9"` or `"SPACE"`.  Returns an ID for
/// [`unregister_key_bind`], or an error for an unknown name.
pub fn register_key_bind(
    key: &str,
    modifiers: Modifiers,
    callback: KeyCallback,
) -> Result<BindId, String> {
    let code = key_code(key).ok_or_else(|| format!("unknown key name {key:?}"))?;
    let mut registry = lock_registry();
    let id = registry.next_id;
    registry.next_id = registry.next_id.wrapping_add(1).max(1);
    registry.binds.push(Bind {
        id,
        key: code,
        modifiers,
        callback,
    });
    registry
        .states
        .entry(code)
        .or_insert_with(|| platform_key_down(code));
    BIND_COUNT.store(registry.binds.len(), Ordering::Release);
    Ok(id)
}

/// Remove a bind.  Returns `false` if the ID is unknown.
pub fn unregister_key_bind(id: BindId) -> bool {
    let mut registry = lock_registry();
    let before = registry.binds.len();
    registry.binds.retain(|bind| bind.id != id);
    if registry.binds.len() == before {
        return false;
    }

    // Drop edge state for keys nobody listens to any more.
    let Registry { binds, states, .. } = &mut *registry;
    states.retain(|code, _| binds.iter().any(|bind| bind.key == *code));
    BIND_COUNT.store(binds.len(), Ordering::Release);
    true
}

/// Number of registered binds (diagnostics and tests).
pub fn bind_count() -> usize {
    BIND_COUNT.load(Ordering::Acquire)
}

/// Is the named key down right now?  Unlike a bind, this is a direct query and
/// is not gated on focus.
pub fn is_key_down(key: &str) -> bool {
    key_code(key).is_some_and(platform_key_down)
}

/// Is either Shift key held right now? Used by the loader's boot-time Safe Mode
/// shortcut before any mod or Lua code runs.
pub fn is_shift_down() -> bool {
    platform_key_down(VK_SHIFT)
}

// ---------------------------------------------------------------------------
// Tick polling
// ---------------------------------------------------------------------------

/// Poll registered keys if the game window is focused.  Called by the tick
/// drain on the game thread.  It allocates only when a key is actually pressed
/// (to hand callbacks to the drop below); the common path is stack-only.
pub fn pump() {
    let binds = BIND_COUNT.load(Ordering::Acquire);
    if binds == 0 {
        return;
    }
    let started = crate::perf::now_nanos();
    crate::perf::record_stage(crate::perf::Stage::Keys, binds);
    pump_binds();
    crate::perf::record_op(
        "keys.pump",
        &[],
        crate::perf::now_nanos().saturating_sub(started),
    );
}

fn pump_binds() {
    let focused = is_game_window_foreground();
    let mut registry = lock_registry();

    if !focused {
        if registry.focused {
            registry.focused = false;
            for down in registry.states.values_mut() {
                *down = false;
            }
        }
        return;
    }

    if !registry.focused {
        // Entering focus: seed the edge state so keys held during the focus
        // change do not count as new presses.  No allocation: the map values
        // are updated in place.
        registry.focused = true;
        for (code, down) in registry.states.iter_mut() {
            *down = platform_key_down(*code);
        }
        return;
    }

    let held = Modifiers::from_state(
        platform_key_down(VK_SHIFT),
        platform_key_down(VK_CONTROL),
        platform_key_down(VK_MENU),
    );

    // Two passes avoid allocation when nothing is pressed: first update the
    // edge state into a stack bitmap, then collect matching callbacks only for
    // keys that just went down.
    let mut pressed = [false; 256];
    for (code, was_down) in registry.states.iter_mut() {
        let down = platform_key_down(*code);
        if down && !*was_down {
            pressed[usize::from(*code)] = true;
        }
        *was_down = down;
    }

    let mut fire: Vec<(BindId, KeyCallback)> = Vec::new();
    for bind in &registry.binds {
        if pressed[usize::from(bind.key)] && modifiers_match(bind.modifiers, held) {
            fire.push((bind.id, bind.callback.clone()));
        }
    }
    drop(registry);

    for (id, callback) in fire {
        match catch_unwind(AssertUnwindSafe(|| callback())) {
            Ok(()) => {}
            Err(payload) => {
                crate::diag::report_panic("key bind", &format!("#{id}"), payload.as_ref())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn modifiers_match_exactly() {
        let none = Modifiers::from_state(false, false, false);
        let shift = Modifiers::from_state(true, false, false);
        let ctrl_shift = Modifiers::from_state(true, true, false);

        assert!(modifiers_match(Modifiers::NONE, none));
        assert!(!modifiers_match(Modifiers::NONE, shift));
        assert!(!modifiers_match(Modifiers::NONE, ctrl_shift));

        assert!(modifiers_match(Modifiers::SHIFT, shift));
        assert!(!modifiers_match(Modifiers::SHIFT, none));
        assert!(!modifiers_match(Modifiers::SHIFT, ctrl_shift));

        assert!(modifiers_match(
            Modifiers::SHIFT | Modifiers::CONTROL,
            ctrl_shift
        ));
        assert!(!modifiers_match(
            Modifiers::SHIFT | Modifiers::CONTROL,
            shift
        ));
        assert!(!modifiers_match(
            Modifiers::SHIFT | Modifiers::CONTROL | Modifiers::ALT,
            ctrl_shift
        ));
    }

    #[test]
    fn modifier_names_round_trip() {
        assert_eq!(
            Modifiers::from_names(&["SHIFT", "CONTROL", "ALT"]),
            Ok(Modifiers::ALL)
        );
        assert_eq!(Modifiers::from_names(&["CONTROL"]), Ok(Modifiers::CONTROL));
        assert_eq!(Modifiers::from_names(&[]), Ok(Modifiers::NONE));
        assert!(Modifiers::from_names(&["CTRL"]).is_err());
    }

    #[test]
    fn key_name_table_round_trips() {
        for &(name, code) in KEY_NAMES {
            assert_eq!(key_code(name), Some(code), "lookup of {name}");
            let canonical = key_name(code).expect("every code has a canonical name");
            assert_eq!(
                key_code(canonical),
                Some(code),
                "{name} canonicalises to {canonical}"
            );
        }
        assert_eq!(key_code("F9"), Some(0x78));
        assert_eq!(key_code("RETURN"), Some(0x0D));
        assert_eq!(key_code("NUM_ZERO"), Some(0x60));
        assert_eq!(key_code("OEM_ONE"), Some(0xBA));
        assert_eq!(key_code("LEFT_ARROW"), Some(0x25));
        assert_eq!(key_code("f9"), None);
        assert_eq!(key_code("ENTER"), None);
    }

    #[test]
    fn key_names_are_unique_and_nonempty() {
        let mut seen = std::collections::BTreeSet::new();
        for &(name, _) in KEY_NAMES {
            assert!(!name.is_empty());
            assert!(seen.insert(name), "duplicate key name {name}");
        }
    }

    #[test]
    fn registering_an_unknown_key_fails() {
        let result = register_key_bind("NOT_A_KEY", Modifiers::NONE, Arc::new(|| {}));
        assert!(result.is_err());
    }

    #[test]
    fn unregistering_a_bind_removes_it_once() {
        let id = register_key_bind("F24", Modifiers::NONE, Arc::new(|| {})).unwrap();
        assert!(unregister_key_bind(id));
        assert!(!unregister_key_bind(id), "a second removal is a no-op");
    }
}
