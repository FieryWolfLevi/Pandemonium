//! Host-testable Shift Safe Mode sampling used by the Windows loader worker.
//!
//! The early sample runs before cooked-pak staging, the background Lua preload
//! thread and `guard::safe_start`; the late sample runs after engine/user32
//! initialization. Neither writes a switch/config/state file.

use pndm_common::early::{self, EarlyScan};
use pndm_common::{safeboot, LoaderPaths};

#[derive(Debug)]
pub struct EarlySample {
    pub shift_safe: bool,
    pub early_scan: EarlyScan,
}

/// Early startup sample: read the persistent `no-lua` switch and the injected
/// Shift state, set session flags if Safe Mode is triggered, then run pak staging.
pub fn early_sample(paths: &LoaderPaths, shift_down: bool) -> EarlySample {
    let no_lua_switch = paths.switch("no-lua").exists();
    let startup_mode = safeboot::startup_mode(shift_down, no_lua_switch);
    let shift_safe = startup_mode.safe_mode_triggered();
    if shift_safe {
        safeboot::set_session_no_mods(true);
        safeboot::set_session_safe_mode(true);
    }
    let early_scan = early::prepare(paths);
    EarlySample {
        shift_safe,
        early_scan,
    }
}

#[derive(Debug)]
pub struct LateSample {
    pub shift_safe: bool,
    pub triggered: bool,
}

/// Late startup sample after engine/user32 init. It can disable Lua mods for
/// this boot but cannot undo cooked paks already staged by the early sample.
pub fn late_sample(paths: &LoaderPaths, shift_safe: bool, shift_down: bool) -> LateSample {
    if !shift_safe && !paths.switch("no-lua").exists() && shift_down {
        safeboot::set_session_no_mods(true);
        safeboot::set_session_safe_mode(true);
        return LateSample {
            shift_safe: true,
            triggered: true,
        };
    }
    LateSample {
        shift_safe,
        triggered: false,
    }
}
