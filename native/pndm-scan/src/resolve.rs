//! One resolver per engine symbol.
//!
//! Every resolver derives its answer from [`Image`] bytes only.  No RVA (or
//! any other game-specific number) is hard-coded; the constants below are
//! instruction encodings, structure names and UE semantics.

use crate::code;
use crate::image::Image;
use crate::pattern::Pattern;
use crate::pe::{FunctionTable, RuntimeFunction, Section};
use std::collections::{BTreeMap, BTreeSet};

pub type SymbolResolver = fn(&dyn Image) -> Result<u32, String>;

pub struct Symbol {
    pub name: &'static str,
    pub resolve: SymbolResolver,
}

/// Resolver order matters only for diagnostics; each resolver is independent
/// except that structural validation may re-run a cheap sibling resolver.
pub const SYMBOLS: &[Symbol] = &[
    Symbol {
        name: "GUObjectArray",
        resolve: resolve_guobject_array,
    },
    Symbol {
        name: "GMalloc",
        resolve: resolve_gmalloc,
    },
    Symbol {
        name: "FName_ToString",
        resolve: resolve_fname_to_string,
    },
    Symbol {
        name: "FName_ctor_wchar",
        resolve: resolve_fname_ctor_wchar,
    },
    Symbol {
        name: "StaticConstructObject_Internal",
        resolve: resolve_static_construct_object_internal,
    },
    Symbol {
        name: "FUObjectHashTables_Get",
        resolve: resolve_fuobject_hash_tables_get,
    },
    Symbol {
        name: "GNatives",
        resolve: resolve_gnatives,
    },
    Symbol {
        name: "GameEngine_Tick",
        resolve: resolve_game_engine_tick,
    },
    Symbol {
        name: "ProcessEvent",
        resolve: resolve_process_event,
    },
    Symbol {
        name: "ProcessInternal",
        resolve: resolve_process_internal,
    },
    Symbol {
        name: "ProcessLocalScriptFunction",
        resolve: resolve_process_local_script_function,
    },
];

const ENGINE_PREFIX: &str = "++UE5+Release-";
const ENGINE_PREFIX_UE4: &str = "++UE4+Release-";

fn text(image: &dyn Image) -> Result<&Section, String> {
    image
        .text_section()
        .ok_or_else(|| "image has no executable .text section".to_string())
}

fn text_bytes<'a>(image: &'a dyn Image, text: &Section) -> Result<&'a [u8], String> {
    image
        .section_bytes(text)
        .ok_or_else(|| ".text section is not backed by file bytes".to_string())
}

fn function_table(image: &dyn Image) -> Result<FunctionTable, String> {
    let pd = image
        .pdata_section()
        .ok_or_else(|| "image has no .pdata section".to_string())?;
    let bytes = image
        .section_bytes(pd)
        .ok_or_else(|| ".pdata section is not backed by file bytes".to_string())?;
    let mut functions = Vec::with_capacity(bytes.len() / 12);
    for chunk in bytes.as_chunks::<12>().0 {
        let begin = u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        let end = u32::from_le_bytes([chunk[4], chunk[5], chunk[6], chunk[7]]);
        let unwind = u32::from_le_bytes([chunk[8], chunk[9], chunk[10], chunk[11]]);
        if begin == 0 && end == 0 {
            continue;
        }
        if end <= begin {
            continue;
        }
        functions.push(RuntimeFunction { begin, end, unwind });
    }
    if functions.is_empty() {
        return Err(".pdata contains no usable RUNTIME_FUNCTION entries".into());
    }
    Ok(FunctionTable::from_entries(functions))
}

fn data_section(image: &dyn Image) -> Result<&Section, String> {
    image
        .data_section()
        .ok_or_else(|| "image has no .data section".to_string())
}

fn add_rva_disp(rva: u32, insn_len: u32, disp: i32) -> Option<u32> {
    let value = rva as i64 + insn_len as i64 + disp as i64;
    u32::try_from(value).ok()
}

fn body_for<'a>(
    text: &Section,
    bytes: &'a [u8],
    function: &RuntimeFunction,
) -> Result<&'a [u8], String> {
    let start = function
        .begin
        .checked_sub(text.rva)
        .ok_or_else(|| "function starts before .text".to_string())? as usize;
    let end = function
        .end
        .checked_sub(text.rva)
        .ok_or_else(|| "function ends before .text".to_string())? as usize;
    bytes
        .get(start..end)
        .ok_or_else(|| "function body is outside .text raw bytes".to_string())
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    memchr::memmem::find(haystack, needle).is_some()
}

fn require_function_size(
    function: &RuntimeFunction,
    min: u32,
    max: u32,
    what: &str,
) -> Result<(), String> {
    let len = function.len();
    if !(min..=max).contains(&len) {
        return Err(format!(
            "{what}: candidate at {:#x} has implausible size {len:#x} (expected {min:#x}..={max:#x})",
            function.begin
        ));
    }
    Ok(())
}

/// Resolve a signature that occurs exactly once and starts a `.pdata` function.
fn resolve_unique_function_signature(
    image: &dyn Image,
    functions: &FunctionTable,
    signature: &str,
    min_size: u32,
    max_size: u32,
    what: &str,
) -> Result<u32, String> {
    let text = text(image)?;
    let pattern =
        Pattern::parse(signature).map_err(|e| format!("{what}: invalid signature: {e}"))?;
    let hits = pattern.find_all_in(image, text);
    if hits.is_empty() {
        return Err(format!("{what}: signature not found"));
    }
    let mut starts = BTreeSet::new();
    let mut exact = 0usize;
    for rva in hits {
        if functions.is_start(rva) {
            exact += 1;
            starts.insert(rva);
        } else if let Some(start) = functions.containing_start(rva) {
            starts.insert(start);
        }
    }
    if starts.len() != 1 {
        let mut list = String::new();
        for start in starts.iter().take(8) {
            list.push_str(&format!(" {start:#x}"));
        }
        return Err(format!(
            "{what}: signature is ambiguous ({} function candidates:{list})",
            starts.len()
        ));
    }
    let start = *starts.iter().next().unwrap();
    if exact == 0 {
        return Err(format!(
            "{what}: signature matched inside function {start:#x} but not at its start"
        ));
    }
    let function = functions
        .containing(start)
        .ok_or_else(|| format!("{what}: function {start:#x} is missing from .pdata"))?;
    require_function_size(function, min_size, max_size, what)?;
    Ok(start)
}

// ---------------------------------------------------------------------------
// Engine version
// ---------------------------------------------------------------------------

fn parse_ascii_version(bytes: &[u8]) -> Option<String> {
    let mut i = 0usize;
    let major = parse_ascii_number(bytes, &mut i)?;
    if *bytes.get(i)? != b'.' {
        return None;
    }
    i += 1;
    let minor = parse_ascii_number(bytes, &mut i)?;
    Some(format!("{major}.{minor}"))
}

fn parse_ascii_number(bytes: &[u8], i: &mut usize) -> Option<u32> {
    let start = *i;
    let mut value = 0u32;
    while let Some(&b) = bytes.get(*i) {
        if !b.is_ascii_digit() {
            break;
        }
        value = value.checked_mul(10)?.checked_add((b - b'0') as u32)?;
        *i += 1;
    }
    (*i > start).then_some(value)
}

fn parse_utf16_version(bytes: &[u8]) -> Option<String> {
    let mut i = 0usize;
    let major = parse_utf16_number(bytes, &mut i)?;
    if read_utf16_unit(bytes, i)? != '.' as u16 {
        return None;
    }
    i += 2;
    let minor = parse_utf16_number(bytes, &mut i)?;
    Some(format!("{major}.{minor}"))
}

fn parse_utf16_number(bytes: &[u8], i: &mut usize) -> Option<u32> {
    let start = *i;
    let mut value = 0u32;
    while let Some(unit) = read_utf16_unit(bytes, *i) {
        if !(0x30..=0x39).contains(&unit) {
            break;
        }
        value = value.checked_mul(10)?.checked_add((unit - 0x30) as u32)?;
        *i += 2;
    }
    (*i > start).then_some(value)
}

fn read_utf16_unit(bytes: &[u8], i: usize) -> Option<u16> {
    bytes
        .get(i..i + 2)
        .map(|b| u16::from_le_bytes([b[0], b[1]]))
}

pub fn resolve_engine_version(image: &dyn Image) -> Result<String, String> {
    for prefix in [ENGINE_PREFIX, ENGINE_PREFIX_UE4] {
        for rva in code::find_ascii(image, prefix) {
            let start = rva.saturating_add(prefix.len() as u32);
            if let Some(bytes) = image.read(start, 32) {
                if let Some(version) = parse_ascii_version(bytes) {
                    if version.starts_with("5.") || version.starts_with("4.") {
                        return Ok(version);
                    }
                }
            }
        }
        for rva in code::find_utf16le(image, prefix) {
            let start = rva.saturating_add(prefix.len() as u32 * 2);
            if let Some(bytes) = image.read(start, 64) {
                if let Some(version) = parse_utf16_version(bytes) {
                    if version.starts_with("5.") || version.starts_with("4.") {
                        return Ok(version);
                    }
                }
            }
        }
    }
    Err("no ++UE[45]+Release-<major>.<minor> string found".into())
}

// ---------------------------------------------------------------------------
// GUObjectArray
// ---------------------------------------------------------------------------

pub fn resolve_guobject_array(image: &dyn Image) -> Result<u32, String> {
    let text = text(image)?;
    let data = data_section(image)?;
    // Inlined FUObjectArray::IndexToObject sequence:
    //   mov eax,[rcx+0xc] ; cmp eax,[rip+GUObjectArray+8]
    let pattern = Pattern::parse("8B 41 0C 3B 05 ?? ?? ?? ??")
        .map_err(|e| format!("GUObjectArray: invalid signature: {e}"))?;
    let hits = pattern.find_all_in(image, text);

    let mut counts: BTreeMap<u32, usize> = BTreeMap::new();
    for rva in hits {
        let Some(disp) = image.read_i32(rva + 5) else {
            continue;
        };
        let Some(cmp_target) = add_rva_disp(rva, 9, disp) else {
            continue;
        };
        if !image.contains_rva(cmp_target) {
            continue;
        }
        let Some(base) = cmp_target.checked_sub(8) else {
            continue;
        };
        if !data.contains_rva(base) {
            continue;
        }
        *counts.entry(base).or_default() += 1;
    }
    let ranked: Vec<(u32, usize)> = {
        let mut v: Vec<_> = counts.into_iter().collect();
        v.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
        v
    };
    let Some(&(base, count)) = ranked.first() else {
        return Err("GUObjectArray: IndexToObject signature produced no .data candidate".into());
    };
    let runner_up = ranked.get(1).map(|x| x.1).unwrap_or(0);
    if count < 5 || (runner_up > 0 && count < runner_up.saturating_mul(4)) {
        return Err(format!(
            "GUObjectArray: ambiguous candidates (best {base:#x} x{count}, runner-up x{runner_up})"
        ));
    }

    // The same global must be loaded as the object-array pointer by the same
    // inlined sequence (mov rax,[rip+GUObjectArray]).
    let load_pattern = Pattern::parse("48 8B 05 ?? ?? ?? ??")
        .map_err(|e| format!("GUObjectArray: invalid load signature: {e}"))?;
    let mut has_load = false;
    for rva in load_pattern.find_all_in(image, text) {
        let Some(disp) = image.read_i32(rva + 3) else {
            continue;
        };
        if add_rva_disp(rva, 7, disp) == Some(base) {
            has_load = true;
            break;
        }
    }
    if !has_load {
        return Err(format!(
            "GUObjectArray: candidate {base:#x} is never loaded as a RIP-relative pointer"
        ));
    }

    Ok(base)
}

// ---------------------------------------------------------------------------
// GMalloc
// ---------------------------------------------------------------------------

pub fn resolve_gmalloc(image: &dyn Image) -> Result<u32, String> {
    let text = text(image)?;
    let data = data_section(image)?;
    let bytes = text_bytes(image, text)?;
    // FMemory::Free-style tail dispatcher:
    //   mov rcx,[rip+GMalloc] ... mov rax,[rcx] ... jmp [rax+0x48]
    let pattern = Pattern::parse("48 8B 0D ?? ?? ?? ??")
        .map_err(|e| format!("GMalloc: invalid signature: {e}"))?;
    let mut counts: BTreeMap<u32, usize> = BTreeMap::new();
    for rva in pattern.find_all_in(image, text) {
        let start = (rva - text.rva) as usize;
        let Some(window) = bytes.get(start..start.saturating_add(32)) else {
            continue;
        };
        if !contains(window, &[0x48, 0x8B, 0x01]) || !contains(window, &[0x48, 0xFF, 0x60, 0x48]) {
            continue;
        }
        let Some(disp) = image.read_i32(rva + 3) else {
            continue;
        };
        let Some(target) = add_rva_disp(rva, 7, disp) else {
            continue;
        };
        if !data.contains_rva(target) {
            continue;
        }
        *counts.entry(target).or_default() += 1;
    }
    let mut ranked: Vec<_> = counts.into_iter().collect();
    ranked.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
    let Some(&(target, count)) = ranked.first() else {
        return Err("GMalloc: no FMemory::Free-style allocator dispatch found".into());
    };
    let runner_up = ranked.get(1).map(|x| x.1).unwrap_or(0);
    if count < 3 || (runner_up > 0 && count < runner_up.saturating_mul(2)) {
        return Err(format!(
            "GMalloc: ambiguous allocator candidates (best {target:#x} x{count}, runner-up x{runner_up})"
        ));
    }
    Ok(target)
}

// ---------------------------------------------------------------------------
// FName functions
// ---------------------------------------------------------------------------

pub fn resolve_fname_to_string(image: &dyn Image) -> Result<u32, String> {
    let functions = function_table(image)?;
    resolve_unique_function_signature(
        image,
        &functions,
        "48 89 5C 24 10 48 89 74 24 18 57 48 83 EC 30 83 79 04 00",
        0x80,
        0x400,
        "FName_ToString",
    )
}

pub fn resolve_fname_ctor_wchar(image: &dyn Image) -> Result<u32, String> {
    let functions = function_table(image)?;
    resolve_unique_function_signature(
        image,
        &functions,
        "48 89 5C 24 08 57 48 83 EC 30 48 8B D9 48 89 54 24 20 33 C9 41 8B F8 4C 8B D2 44 8B C9 48 85 D2",
        0x60,
        0x300,
        "FName_ctor_wchar",
    )
}

// ---------------------------------------------------------------------------
// StaticConstructObject_Internal
// ---------------------------------------------------------------------------

pub fn resolve_static_construct_object_internal(image: &dyn Image) -> Result<u32, String> {
    let functions = function_table(image)?;
    resolve_unique_function_signature(
        image,
        &functions,
        "48 89 5C 24 10 48 89 6C 24 18 56 57 41 54 41 56 41 57 48 81 EC F0 02 00 00 48 8B 05",
        0x100,
        0x1000,
        "StaticConstructObject_Internal",
    )
}

// ---------------------------------------------------------------------------
// FUObjectHashTables::Get
// ---------------------------------------------------------------------------

pub fn resolve_fuobject_hash_tables_get(image: &dyn Image) -> Result<u32, String> {
    let text = text(image)?;
    let bytes = text_bytes(image, text)?;
    let functions = function_table(image)?;
    // Thread-local lazy getter: TLS slot lookup, compare against the
    // FUObjectHashTables lock word, then return the hash-table global.
    let pattern = Pattern::parse(
        "8B 0D ?? ?? ?? ?? 65 48 8B 04 25 58 00 00 00 BA ?? ?? ?? ?? \
         48 8B 04 C8 8B 04 02 39 05 ?? ?? ?? ?? 7F ?? 48 8D 05 ?? ?? ?? ??",
    )
    .map_err(|e| format!("FUObjectHashTables_Get: invalid signature: {e}"))?;

    let mut candidates = BTreeSet::new();
    for rva in pattern.find_all_in(image, text) {
        if let Some(start) = functions.containing_start(rva) {
            candidates.insert(start);
        }
    }
    if candidates.is_empty() {
        return Err("FUObjectHashTables_Get: lazy TLS getter signature not found".into());
    }

    let writes = [
        "48 89 05 ?? ?? ?? ??",
        "48 89 1D ?? ?? ?? ??",
        "89 05 ?? ?? ?? ??",
        "F3 0F 7F 05 ?? ?? ?? ??",
        "F3 0F 7F 0D ?? ?? ?? ??",
    ];
    let write_patterns: Vec<Pattern> = writes
        .iter()
        .filter_map(|p| Pattern::parse(p).ok())
        .collect();

    let mut scored: Vec<(u32, usize)> = Vec::new();
    for start in candidates {
        let Some(function) = functions.containing(start) else {
            continue;
        };
        let Ok(body) = body_for(text, bytes, function) else {
            continue;
        };
        let score = write_patterns.iter().map(|p| p.count(body)).sum();
        scored.push((start, score));
    }
    scored.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
    let Some(&(start, score)) = scored.first() else {
        return Err("FUObjectHashTables_Get: no candidate function body".into());
    };
    let runner_up = scored.get(1).map(|x| x.1).unwrap_or(0);
    if score < 30 || (runner_up > 0 && (score as f64) < runner_up as f64 * 1.5) {
        return Err(format!(
            "FUObjectHashTables_Get: ambiguous lazy-init getters (best {start:#x} score {score}, runner-up {runner_up})"
        ));
    }
    let function = functions
        .containing(start)
        .ok_or_else(|| format!("FUObjectHashTables_Get: missing .pdata entry for {start:#x}"))?;
    require_function_size(function, 0x100, 0x400, "FUObjectHashTables_Get")?;
    Ok(start)
}

// ---------------------------------------------------------------------------
// Script VM: GNatives / ProcessLocalScriptFunction
// ---------------------------------------------------------------------------

struct ScriptVm {
    function: u32,
    gnatives: u32,
}

fn find_script_vm(image: &dyn Image) -> Result<ScriptVm, String> {
    let text = text(image)?;
    let data = data_section(image)?;
    let bytes = text_bytes(image, text)?;
    let functions = function_table(image)?;
    // ProcessLocalScriptFunction loads GNatives into r14 before the opcode
    // dispatch loop: lea r14,[rip+GNatives].
    let pattern = Pattern::parse("4C 8D 35 ?? ?? ?? ??")
        .map_err(|e| format!("GNatives: invalid signature: {e}"))?;

    let mut candidates: BTreeMap<u32, u32> = BTreeMap::new();
    for rva in pattern.find_all_in(image, text) {
        let Some(disp) = image.read_i32(rva + 3) else {
            continue;
        };
        let Some(target) = add_rva_disp(rva, 7, disp) else {
            continue;
        };
        if !data.contains_rva(target) {
            continue;
        }
        // The first entry must be a code pointer: GNatives is an array of
        // 256 script-opcode handlers.
        let Some(first) = image.read_u64(target) else {
            continue;
        };
        let Some(first_rva) = image.va_to_rva(first) else {
            continue;
        };
        if !text.contains_rva(first_rva) {
            continue;
        }
        let Some(function) = functions.containing_start(rva) else {
            continue;
        };
        let Some(func) = functions.containing(function) else {
            continue;
        };
        let Ok(body) = body_for(text, bytes, func) else {
            continue;
        };
        // Dispatch loop markers: cmpb $4,(rax) and mov r9,[r14+rcx*8].
        if !contains(body, &[0x80, 0x38, 0x04]) || !contains(body, &[0x4D, 0x8B, 0x0C, 0xCE]) {
            continue;
        }
        candidates.insert(function, target);
    }

    match candidates.len() {
        0 => Err("GNatives/ProcessLocalScriptFunction: script VM dispatch loop not found".into()),
        1 => {
            let (&function, &gnatives) = candidates.iter().next().unwrap();
            let func = functions
                .containing(function)
                .ok_or_else(|| "ProcessLocalScriptFunction: missing .pdata entry".to_string())?;
            require_function_size(func, 0x60, 0x400, "ProcessLocalScriptFunction")?;
            Ok(ScriptVm { function, gnatives })
        }
        _ => {
            let mut list = String::new();
            for (f, g) in candidates.iter().take(8) {
                list.push_str(&format!(" fn={f:#x} gnatives={g:#x};"));
            }
            Err(format!(
                "GNatives: ambiguous script VM candidates ({}){list}",
                candidates.len()
            ))
        }
    }
}

pub fn resolve_gnatives(image: &dyn Image) -> Result<u32, String> {
    find_script_vm(image).map(|vm| vm.gnatives)
}

pub fn resolve_process_local_script_function(image: &dyn Image) -> Result<u32, String> {
    find_script_vm(image).map(|vm| vm.function)
}

// ---------------------------------------------------------------------------
// ProcessInternal
// ---------------------------------------------------------------------------

pub fn resolve_process_internal(image: &dyn Image) -> Result<u32, String> {
    let plsf = resolve_process_local_script_function(image)?;
    let functions = function_table(image)?;
    let text = text(image)?;
    let bytes = text_bytes(image, text)?;
    // ProcessInternal is the small function that directly calls
    // ProcessLocalScriptFunction for the script-bytecode path.
    let pattern = Pattern::parse("E8 ?? ?? ?? ??")
        .map_err(|e| format!("ProcessInternal: invalid call signature: {e}"))?;
    let mut callers = BTreeSet::new();
    for rva in pattern.find_all_in(image, text) {
        let Some(disp) = image.read_i32(rva + 1) else {
            continue;
        };
        let Some(target) = add_rva_disp(rva, 5, disp) else {
            continue;
        };
        if target != plsf {
            continue;
        }
        let Some(start) = functions.containing_start(rva) else {
            continue;
        };
        if start == plsf {
            continue;
        }
        callers.insert(start);
    }

    let start = match callers.len() {
        0 => {
            return Err(format!(
                "ProcessInternal: no direct caller of ProcessLocalScriptFunction ({plsf:#x}) found"
            ))
        }
        1 => *callers.iter().next().unwrap(),
        _ => {
            // Prefer the caller laid out immediately before the callee; UE
            // keeps ProcessInternal directly ahead of ProcessLocalScriptFunction.
            let nearest = callers.iter().copied().filter(|&c| c < plsf).max();
            match nearest {
                Some(c) => c,
                None => {
                    let mut list = String::new();
                    for c in callers.iter().take(8) {
                        list.push_str(&format!(" {c:#x}"));
                    }
                    return Err(format!(
                        "ProcessInternal: ambiguous direct callers of {plsf:#x}:{list}"
                    ));
                }
            }
        }
    };

    // Structural sanity: the caller should contain the script-function test
    // (test $2, r15b) and a normal ret.
    let func = functions
        .containing(start)
        .ok_or_else(|| format!("ProcessInternal: missing .pdata entry for {start:#x}"))?;
    let body = body_for(text, bytes, func)?;
    if !contains(body, &[0x41, 0xF6, 0xC7, 0x02]) || !contains(body, &[0xC3]) {
        return Err(format!(
            "ProcessInternal: caller {start:#x} lacks expected script-dispatch structure"
        ));
    }
    require_function_size(func, 0x60, 0x400, "ProcessInternal")?;
    Ok(start)
}

// ---------------------------------------------------------------------------
// ProcessEvent
// ---------------------------------------------------------------------------

pub fn resolve_process_event(image: &dyn Image) -> Result<u32, String> {
    let functions = function_table(image)?;
    let start = resolve_unique_function_signature(
        image,
        &functions,
        "40 55 56 57 41 54 41 55 41 56 41 57 48 81 EC 00 01 00 00 48 8D 6C 24 30",
        0x200,
        0x800,
        "ProcessEvent",
    )?;

    let text = text(image)?;
    let bytes = text_bytes(image, text)?;
    let func = functions
        .containing(start)
        .ok_or_else(|| format!("ProcessEvent: missing .pdata entry for {start:#x}"))?;
    let body = body_for(text, bytes, func)?;
    // Classic FUObjectArray::IndexToObject inline sequence:
    //   mov eax,[rcx+0xc] ... cmp eax,[rip+GUObjectArray+8]
    if !contains(body, &[0x8B, 0x41, 0x0C]) {
        return Err(format!(
            "ProcessEvent: function {start:#x} lacks the FUObjectArray index load"
        ));
    }
    // Cross-check against the independently resolved GUObjectArray.  The
    // compiler may place unrelated instructions between the load and cmp.
    if let Ok(guobject_array) = resolve_guobject_array(image) {
        let pattern = Pattern::parse("3B 05 ?? ?? ?? ??").unwrap();
        let mut matched = false;
        for rva in pattern.find_all(body, func.begin) {
            if let Some(disp) = image.read_i32(rva + 2) {
                if add_rva_disp(rva, 6, disp) == Some(guobject_array.wrapping_add(8)) {
                    matched = true;
                    break;
                }
            }
        }
        if !matched {
            return Err(format!(
                "ProcessEvent: FUObjectArray reference in {start:#x} does not match GUObjectArray {guobject_array:#x}"
            ));
        }
    }
    Ok(start)
}

// ---------------------------------------------------------------------------
// GameEngine::Tick
// ---------------------------------------------------------------------------

pub fn resolve_game_engine_tick(image: &dyn Image) -> Result<u32, String> {
    let functions = function_table(image)?;

    // The classic UEngine tick warning string is unique to GameEngine::Tick.
    let mut warning_strings = code::find_ascii(image, "Negative delta time! Please see");
    warning_strings.extend(code::find_utf16le(image, "Negative delta time! Please see"));
    warning_strings.sort_unstable();
    warning_strings.dedup();
    if warning_strings.is_empty() {
        return Err("GameEngine_Tick: negative-delta-time string not found".into());
    }

    // The same function also logs its source file.  Finding the *start* of a
    // null-terminated path that ends in `GameEngine.cpp` lets us reject
    // look-alike tick implementations in other translation units.
    let source_strings = find_string_starts_ending_with(image, "GameEngine.cpp");

    let warning_vas: BTreeSet<u64> = warning_strings
        .iter()
        .map(|&rva| image.rva_to_va(rva))
        .collect();
    let source_vas: BTreeSet<u64> = source_strings
        .iter()
        .map(|&rva| image.rva_to_va(rva))
        .collect();
    let mut targets: Vec<u64> = warning_vas.iter().copied().collect();
    targets.extend(source_vas.iter().copied());
    targets.sort_unstable();
    targets.dedup();

    let xrefs = code::scan_xrefs(image, &targets, &[], &[])?;
    if xrefs.ip_rel.is_empty() {
        return Err("GameEngine_Tick: no RIP-relative xref to the tick warning string".into());
    }

    let mut warning_funcs = BTreeSet::new();
    let mut source_funcs = BTreeSet::new();
    for xref in &xrefs.ip_rel {
        let Some(start) = functions.containing_start(xref.insn_rva) else {
            continue;
        };
        if warning_vas.contains(&xref.target_va) {
            warning_funcs.insert(start);
        }
        if source_vas.contains(&xref.target_va) {
            source_funcs.insert(start);
        }
    }

    let chosen = if warning_funcs.len() == 1 {
        warning_funcs.iter().next().copied()
    } else {
        let both: Vec<u32> = warning_funcs.intersection(&source_funcs).copied().collect();
        if both.len() == 1 {
            Some(both[0])
        } else {
            None
        }
    };

    match chosen {
        Some(start) => {
            let func = functions
                .containing(start)
                .ok_or_else(|| format!("GameEngine_Tick: missing .pdata entry for {start:#x}"))?;
            require_function_size(func, 0x80, 0x1000, "GameEngine_Tick")?;
            Ok(start)
        }
        None => {
            let mut list = String::new();
            for f in warning_funcs.iter().take(8) {
                list.push_str(&format!(" {f:#x}"));
            }
            Err(format!(
                "GameEngine_Tick: ambiguous warning-string xref targets:{list}"
            ))
        }
    }
}

/// Return the starts of null-terminated ASCII strings in the image whose text
/// ends with `suffix`.
fn find_string_starts_ending_with(image: &dyn Image, suffix: &str) -> Vec<u32> {
    let mut out = BTreeSet::new();
    for rva in code::find_ascii(image, suffix) {
        if let Some(start) = ascii_string_start(image, rva) {
            if let Some(bytes) = image.read(start, 512) {
                let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
                if bytes[..end].ends_with(suffix.as_bytes()) {
                    out.insert(start);
                }
            }
        }
    }
    out.into_iter().collect()
}

/// Walk backwards to the first byte after a NUL (or the section start).
fn ascii_string_start(image: &dyn Image, rva: u32) -> Option<u32> {
    let section = image.section_for_rva(rva)?;
    let offset = image.rva_to_file_offset(rva)?;
    let lower = section.raw_offset as usize;
    let mut start = offset;
    let limit = lower.max(offset.saturating_sub(1024));
    while start > limit && image.bytes().get(start - 1).copied()? != 0 {
        start -= 1;
    }
    Some(section.rva.saturating_add((start - lower) as u32))
}
