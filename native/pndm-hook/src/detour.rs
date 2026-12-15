//! Hand-written x64 inline detours (M3).
//!
//! [`install`] handles two cases.
//!
//! * A target that does **not** start with an unconditional jump gets the
//!   classic inline detour: at least 14 bytes of the prologue are copied
//!   (enough for an absolute `jmp qword ptr [rip+0]`), relocated into a
//!   trampoline, and the target is patched with a jump to the generated stub.
//! * A target that already starts with an unconditional jump is *chained*
//!   without writing past that first instruction.  Another hooker (PolyHook,
//!   ...) may have stolen only those bytes and its trampoline may
//!   return to `target + instruction_len`; overwriting a fixed 14 bytes would
//!   place `int3` bytes on that return path.  Chaining therefore rewrites
//!   exactly the pointer/displacement that the existing jump uses:
//!
//!   - `E9 rel32`: the stub and its trampoline are allocated within ±2 GiB of
//!     the target, and only the 4-byte `rel32` at `target+1` is replaced.  The
//!     trampoline is an absolute jump to the original destination.
//!   - `FF 25 [rip+disp32]`: only the 8-byte pointer slot is replaced; the
//!     jump instruction itself is untouched.
//!   - `EB rel8` is refused: there is no room for a near stub and the short
//!     jump cannot be redirected safely.
//!
//! The stub:
//!
//! 1. saves every volatile register, the flags and the complete x87/SSE state
//!    (`fxsave64`), so `DeltaSeconds` in `XMM1` survives,
//! 2. calls the Rust drain function with the Windows x64 stack alignment
//!    (16-byte aligned before `call`, 32-byte shadow space),
//! 3. restores that state and jumps to the trampoline with the **original**
//!    stack pointer, so the relocated prologue sees exactly the frame the
//!    original function expected,
//! 4. the trampoline executes the relocated instructions and jumps back to
//!    `target + stolen_length` (or, for a chained jump, jumps straight to the
//!    destination another tool's hook used).
//!
//! The trampoline is always allocated within ±2 GiB of the target when the
//! prologue contains a RIP-relative operand or when an `E9 rel32` is chained;
//! otherwise relocation would move the operand out of range.  If no such
//! allocation is possible, `install` returns an error and the caller leaves
//! the game untouched.
//!
//! The final patch is written atomically when an aligned 8-byte compare-
//! exchange can cover it (the `E9 rel32` and `FF 25` slot cases).  Otherwise
//! every other thread is suspended (and checked not to be stopped inside the
//! patched bytes), so no thread can observe a half-written jump.
//! `FlushInstructionCache` runs before the threads are resumed.

use std::fmt;

use iced_x86::{
    BlockEncoder, BlockEncoderOptions, Decoder, DecoderOptions, FlowControl, Formatter,
    Instruction, InstructionBlock, IntelFormatter,
};

/// `jmp qword ptr [rip+0]` followed by an absolute 64-bit address.
pub const JMP_ABS_LEN: usize = 14;

/// Length of a `jmp rel32` (`E9 cd`) instruction.
pub const JMP_REL32_LEN: usize = 5;

/// Safety bound for relocated prologue bytes.
pub const MAX_PROLOGUE: usize = 64;

/// Largest displacement that still fits a RIP-relative operand: ±2 GiB.
pub const MAX_TRAMPOLINE_DISTANCE: usize = 0x7FFF_0000;

/// Stub stack allocation: 0x20 shadow space + 0x200 `fxsave` area + 8 bytes of
/// padding.  `0x228 % 16 == 8`, which turns the entry `rsp % 16 == 8` into
/// `rsp % 16 == 0` right before the `call` (the Windows x64 ABI requirement).
pub const STUB_STACK: u32 = 0x228;

/// Offset of the `fxsave`/`fxrstor` area from the stub's stack pointer.
pub const STUB_FXSAVE_OFFSET: u8 = 0x20;

/// A failed hook operation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HookError {
    /// The operation is not implemented on this platform.
    Unsupported,
    /// The target prologue could not be decoded.
    Decode(String),
    /// The prologue contains control flow / cannot be placed elsewhere.
    Relocate(String),
    /// Patching or allocating executable memory failed.
    Patch(String),
    /// The existing jump at the target cannot be chained safely.
    UnsupportedChain(String),
}

impl fmt::Display for HookError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Unsupported => write!(f, "hook is only supported on Windows x64"),
            Self::Decode(message) => write!(f, "prologue decode failed: {message}"),
            Self::Relocate(message) => write!(f, "prologue relocation failed: {message}"),
            Self::Patch(message) => write!(f, "code patch failed: {message}"),
            Self::UnsupportedChain(message) => write!(f, "unsupported hook chain: {message}"),
        }
    }
}

impl std::error::Error for HookError {}

/// Relocated prologue bytes plus the number of original bytes they replace.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Relocated {
    pub bytes: Vec<u8>,
    pub stolen: usize,
}

/// `jmp qword ptr [rip+0]; <absolute address>` (14 bytes).
pub fn absolute_jmp(target: usize) -> [u8; JMP_ABS_LEN] {
    let mut bytes = [0u8; JMP_ABS_LEN];
    bytes[0] = 0xff;
    bytes[1] = 0x25;
    // bytes[2..6] stay 0: the indirect target is the 8 bytes after the
    // instruction.
    bytes[6..14].copy_from_slice(&(target as u64).to_le_bytes());
    bytes
}

/// Decode whole prologue instructions until at least [`JMP_ABS_LEN`] bytes are
/// covered.
fn decode_prologue(code: &[u8], ip: usize) -> Result<(Vec<Instruction>, usize), HookError> {
    let mut decoder = Decoder::with_ip(64, code, ip as u64, DecoderOptions::NONE);
    let mut instructions = Vec::new();
    let mut length = 0usize;
    while length < JMP_ABS_LEN {
        if !decoder.can_decode() {
            return Err(HookError::Decode(format!(
                "prologue ends after {length} bytes ({JMP_ABS_LEN} needed)"
            )));
        }
        let instruction = decoder.decode();
        if instruction.is_invalid() {
            return Err(HookError::Decode(format!(
                "invalid instruction at +{length:#x}"
            )));
        }
        // A stolen `call` is unsafe: the callee returns to the instruction
        // after it, which is inside the bytes we overwrite.  Branches and
        // returns are unsafe for the same reason (they leave the trampoline's
        // instruction block).  Only straight-line instructions may be stolen.
        if !matches!(instruction.flow_control(), FlowControl::Next) {
            return Err(HookError::Relocate(format!(
                "control-flow instruction ({:?}) at +{length:#x} cannot be relocated",
                instruction.flow_control()
            )));
        }
        length = length.saturating_add(instruction.len());
        if length > MAX_PROLOGUE {
            return Err(HookError::Relocate(format!(
                "prologue exceeds {MAX_PROLOGUE} bytes"
            )));
        }
        instructions.push(instruction);
    }
    Ok((instructions, length))
}

/// Number of whole prologue bytes needed to cover an absolute jump.
pub fn prologue_len(code: &[u8]) -> Result<usize, HookError> {
    decode_prologue(code, 0).map(|(_, length)| length)
}

/// An unconditional jump found at the very start of a target.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LeadingJump {
    /// `E9 rel32` (5 bytes).  Only the displacement at `ip+1` may be patched.
    Rel32 { destination: usize },
    /// `FF 25 [rip+disp32]` (6 or 7 bytes).  Only the qword at `slot` may be
    /// patched; the instruction bytes are never touched.
    RipIndirect {
        destination: usize,
        slot: usize,
        length: usize,
    },
    /// `EB rel8` (2 bytes).  Chaining is refused.
    Rel8 { destination: usize },
}

impl LeadingJump {
    /// Address the existing jump transfers control to.
    pub fn destination(self) -> usize {
        match self {
            Self::Rel32 { destination }
            | Self::RipIndirect { destination, .. }
            | Self::Rel8 { destination } => destination,
        }
    }

    /// Number of bytes occupied by the jump instruction at the target.
    pub fn instruction_len(self) -> usize {
        match self {
            Self::Rel32 { .. } => JMP_REL32_LEN,
            Self::RipIndirect { length, .. } => length,
            Self::Rel8 { .. } => 2,
        }
    }

    /// Whether chaining rewrites only the 8-byte pointer slot.
    pub fn is_slot(self) -> bool {
        matches!(self, Self::RipIndirect { .. })
    }
}

/// Detect an unconditional jump as the first instruction at `ip`.
///
/// `read_qword` is used for the `jmp qword ptr [rip+disp32]` form and must read
/// from the live process image (the slot may be outside the prologue bytes).
/// Relative jumps never call the reader.
pub fn leading_jump(
    code: &[u8],
    ip: usize,
    read_qword: &mut dyn FnMut(usize) -> Result<u64, HookError>,
) -> Result<Option<LeadingJump>, HookError> {
    if code.is_empty() {
        return Ok(None);
    }
    let mut decoder = Decoder::with_ip(64, code, ip as u64, DecoderOptions::NONE);
    if !decoder.can_decode() {
        return Ok(None);
    }
    let instruction = decoder.decode();
    if instruction.is_invalid() {
        return Ok(None);
    }
    let flow = instruction.flow_control();
    if !matches!(
        flow,
        FlowControl::UnconditionalBranch | FlowControl::IndirectBranch
    ) {
        return Ok(None);
    }

    if instruction.is_ip_rel_memory_operand() {
        let length = instruction.len();
        if !matches!(flow, FlowControl::IndirectBranch) || !(6..=7).contains(&length) {
            return Err(HookError::UnsupportedChain(format!(
                "unsupported RIP-relative jump encoding at {ip:#x} (length {length})"
            )));
        }
        let slot = instruction.ip_rel_memory_address() as usize;
        let destination = read_qword(slot)? as usize;
        if destination == 0 {
            return Err(HookError::Relocate(format!(
                "jump at {ip:#x} resolves to a null address"
            )));
        }
        return Ok(Some(LeadingJump::RipIndirect {
            destination,
            slot,
            length,
        }));
    }

    if flow == FlowControl::IndirectBranch {
        return Err(HookError::Relocate(format!(
            "jump at {ip:#x} is indirect through a register/absolute operand; cannot chain it"
        )));
    }

    let destination = instruction.near_branch_target() as usize;
    if destination == 0 {
        return Err(HookError::Relocate(format!(
            "jump at {ip:#x} resolves to a null address"
        )));
    }
    match (instruction.len(), code.first().copied()) {
        (2, Some(0xeb)) => Ok(Some(LeadingJump::Rel8 { destination })),
        (5, Some(0xe9)) => Ok(Some(LeadingJump::Rel32 { destination })),
        (length, _) => Err(HookError::UnsupportedChain(format!(
            "unsupported relative jump encoding at {ip:#x} (length {length}); only E9 rel32 can be chained"
        ))),
    }
}

/// Build the chained trampoline for a target that starts with a jump.
///
/// The jump is not followed: the trampoline is a single absolute jump to the
/// same destination.  `stolen` is the length of the existing jump instruction,
/// not the size of any replacement patch (the target instruction itself is
/// never rewritten wholesale for `E9 rel32`/`FF 25`).
pub fn relocate_leading_jump(
    code: &[u8],
    ip: usize,
    read_qword: &mut dyn FnMut(usize) -> Result<u64, HookError>,
) -> Result<Option<Relocated>, HookError> {
    let Some(jump) = leading_jump(code, ip, read_qword)? else {
        return Ok(None);
    };
    if let LeadingJump::Rel8 { destination } = jump {
        return Err(HookError::UnsupportedChain(format!(
            "short jmp rel8 at {ip:#x} -> {destination:#x} cannot be chained; refusing to patch"
        )));
    }
    Ok(Some(Relocated {
        bytes: absolute_jmp(jump.destination()).to_vec(),
        stolen: jump.instruction_len(),
    }))
}

/// The four `rel32` displacement bytes that make `E9` at `target` reach `stub`.
pub fn chain_rel32(target: usize, stub: usize) -> Result<[u8; 4], HookError> {
    let next = target
        .checked_add(JMP_REL32_LEN)
        .ok_or_else(|| HookError::Patch(format!("target {target:#x} overflows")))?;
    let delta = stub as i128 - next as i128;
    if !(i32::MIN as i128..=i32::MAX as i128).contains(&delta) {
        return Err(HookError::Patch(format!(
            "stub {stub:#x} is out of rel32 range from {target:#x} (delta {delta})"
        )));
    }
    Ok((delta as i32).to_le_bytes())
}

/// The eight bytes to store into a `FF 25 [rip+disp32]` pointer slot.
pub fn chain_slot(stub: usize) -> [u8; 8] {
    (stub as u64).to_le_bytes()
}

/// The 8-byte aligned qword containing the 4-byte `rel32` of the jump at
/// `target`, as `(base, offset)`, when the displacement does not straddle the
/// qword boundary.  One 64-bit compare-exchange on `base` can then rewrite the
/// displacement without touching any other byte.
pub fn rel32_cas_window(target: usize) -> Option<(usize, usize)> {
    let rel32 = target.checked_add(1)?;
    let base = rel32 & !7usize;
    let offset = rel32 - base;
    (offset + 4 <= 8).then_some((base, offset))
}

/// Replace four bytes of `qword` at `offset`, leaving every other byte alone.
pub fn splice_rel32(qword: u64, offset: usize, rel32: [u8; 4]) -> u64 {
    debug_assert!(offset + rel32.len() <= 8);
    let mut bytes = qword.to_le_bytes();
    bytes[offset..offset + rel32.len()].copy_from_slice(&rel32);
    u64::from_le_bytes(bytes)
}

/// Reject a prologue whose first [`MAX_PROLOGUE`] bytes contain a branch back
/// into the bytes that the detour is about to overwrite.
///
/// A branch *to* the target itself is fine (it re-enters the patched jump);
/// a branch into the middle of the stolen bytes would land in the middle of
/// the absolute jump and crash the process.
#[allow(dead_code)] // used by `install` (Windows) and the tests
fn check_branch_targets(
    code: &[u8],
    ip: usize,
    stolen: usize,
    log: &mut dyn FnMut(&str),
) -> Result<(), HookError> {
    let start = ip;
    let end = ip.saturating_add(stolen);
    let mut decoder = Decoder::with_ip(64, code, ip as u64, DecoderOptions::NONE);
    let mut checked = 0usize;
    while decoder.can_decode() {
        let instruction = decoder.decode();
        if instruction.is_invalid() {
            break;
        }
        checked += 1;
        let flow = instruction.flow_control();
        if matches!(
            flow,
            FlowControl::ConditionalBranch | FlowControl::UnconditionalBranch | FlowControl::Call
        ) {
            let target = instruction.near_branch_target() as usize;
            if target > start && target < end {
                return Err(HookError::Relocate(format!(
                    "branch at {:#x} targets {target:#x}, inside the {stolen}-byte patched range at {start:#x}",
                    instruction.ip() as usize
                )));
            }
        }
        // Bytes after a return or an unconditional jump belong to a different
        // path/function; do not interpret them as reachable branches.
        if matches!(flow, FlowControl::Return | FlowControl::UnconditionalBranch) {
            break;
        }
        if instruction.next_ip() as usize >= start.saturating_add(code.len()) {
            break;
        }
    }
    log(&format!(
        "M3: branch check ok ({checked} instructions scanned, no branch into [{start:#x}, {end:#x}))"
    ));
    Ok(())
}

fn encode(
    instructions: &[Instruction],
    stolen: usize,
    new_ip: usize,
) -> Result<Relocated, HookError> {
    let block = InstructionBlock::new(instructions, new_ip as u64);
    let result = BlockEncoder::encode(64, block, BlockEncoderOptions::NONE)
        .map_err(|err| HookError::Relocate(err.to_string()))?;
    if result.code_buffer.is_empty() {
        return Err(HookError::Relocate("encoder produced no bytes".into()));
    }
    Ok(Relocated {
        bytes: result.code_buffer,
        stolen,
    })
}

/// Re-encode the first >=14 prologue bytes so they execute correctly at
/// `new_ip`.
pub fn relocate(code: &[u8], old_ip: usize, new_ip: usize) -> Result<Relocated, HookError> {
    let (instructions, stolen) = decode_prologue(code, old_ip)?;
    encode(&instructions, stolen, new_ip)
}

fn emit_abs_indirect(opcode: u8, target: usize, out: &mut Vec<u8>) {
    out.extend_from_slice(&[0xff, opcode, 0x00, 0x00, 0x00, 0x00]);
    out.extend_from_slice(&(target as u64).to_le_bytes());
}

/// Emit `call qword ptr [rip+2]; jmp short +8; dq target`.
///
/// Unlike a `jmp`, a `call` leaves a return address directly after the
/// instruction.  If the pointer were stored there (`call [rip+0]` followed by
/// the 8-byte address), the callee would return into the pointer bytes and
/// execute them as instructions (`0xFA` is a privileged `cli`, for example).
/// The two-byte skip jump carries the return past the pointer instead.
fn emit_abs_call(target: usize, out: &mut Vec<u8>) {
    // call qword ptr [rip+2] -> the qword after `jmp short +8`
    out.extend_from_slice(&[0xff, 0x15, 0x02, 0x00, 0x00, 0x00]);
    // jmp short +8 -> skip the 8-byte target
    out.extend_from_slice(&[0xeb, 0x08]);
    out.extend_from_slice(&(target as u64).to_le_bytes());
}

/// Build the register-preserving stub that calls `drain` and then jumps to
/// `trampoline` with the original stack pointer.
///
/// Layout:
///
/// ```text
/// pushfq; push rax, rcx, rdx, r8-r11       ; 8 pushes -> rsp % 16 == 8
/// sub rsp, 0x228                          ; rsp % 16 == 0, 8-byte pad
/// lea rax, [rsp+0x20]; fxsave [rax]       ; x87, MXCSR, XMM0-XMM15
/// call [rip+2] -> drain                   ; callee entry rsp % 16 == 8
/// jmp short +8                            ; return lands here, skip the pointer
/// dq drain
/// fxrstor [rsp+0x20]
/// add rsp, 0x228
/// pop r11, r10, r9, r8, rdx, rcx, rax; popfq
/// jmp [rip+0] -> trampoline
/// ```
pub fn build_stub(drain: usize, trampoline: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(0x100);
    // Save flags and every volatile GPR (Windows x64: RAX, RCX, RDX, R8-R11).
    out.push(0x9c); // pushfq
    out.push(0x50); // push rax
    out.push(0x51); // push rcx
    out.push(0x52); // push rdx
    out.extend_from_slice(&[0x41, 0x50]); // push r8
    out.extend_from_slice(&[0x41, 0x51]); // push r9
    out.extend_from_slice(&[0x41, 0x52]); // push r10
    out.extend_from_slice(&[0x41, 0x53]); // push r11

    // 0x228: 0x20 shadow space, 0x200 fxsave area at +0x20, 8 bytes of pad.
    out.extend_from_slice(&[0x48, 0x81, 0xec]); // sub rsp, imm32
    out.extend_from_slice(&STUB_STACK.to_le_bytes());
    // lea rax, [rsp+0x20]
    out.extend_from_slice(&[0x48, 0x8d, 0x44, 0x24, STUB_FXSAVE_OFFSET]);
    out.extend_from_slice(&[0x0f, 0xae, 0x00]); // fxsave [rax]
    emit_abs_call(drain, &mut out); // call drain; skip its inline pointer on return

    // fxrstor [rsp+0x20]
    out.extend_from_slice(&[0x0f, 0xae, 0x4c, 0x24, STUB_FXSAVE_OFFSET]);
    out.extend_from_slice(&[0x48, 0x81, 0xc4]); // add rsp, imm32
    out.extend_from_slice(&STUB_STACK.to_le_bytes());
    out.extend_from_slice(&[0x41, 0x5b]); // pop r11
    out.extend_from_slice(&[0x41, 0x5a]); // pop r10
    out.extend_from_slice(&[0x41, 0x59]); // pop r9
    out.extend_from_slice(&[0x41, 0x58]); // pop r8
    out.push(0x5a); // pop rdx
    out.push(0x59); // pop rcx
    out.push(0x58); // pop rax
    out.push(0x9d); // popfq
    emit_abs_indirect(0x25, trampoline, &mut out); // jmp qword ptr [rip+0]
    out
}

#[allow(dead_code)] // only the Windows installer logs hex dumps
fn hex(bytes: &[u8]) -> String {
    use fmt::Write as _;
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        let _ = write!(out, "{byte:02x}");
    }
    out
}

#[allow(dead_code)] // only the Windows installer logs decoded instructions
fn instruction_text(instruction: &Instruction) -> String {
    let mut formatter = IntelFormatter::new();
    let mut text = String::new();
    formatter.format(instruction, &mut text);
    text
}

// ---------------------------------------------------------------------------
// Live installation (Windows only)
// ---------------------------------------------------------------------------

#[cfg(windows)]
mod live {
    use super::*;
    use std::ffi::c_void;
    use std::ptr;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::thread;
    use std::time::Duration;

    /// Publish (or clear) the trampoline address before/after patching.
    fn publish_trampoline(published: Option<&AtomicUsize>, value: usize) {
        if let Some(published) = published {
            published.store(value, Ordering::Release);
        }
    }

    use windows_sys::core::BOOL;
    use windows_sys::Win32::Foundation::{
        CloseHandle, GetLastError, ERROR_INVALID_PARAMETER, HANDLE, STILL_ACTIVE,
    };
    use windows_sys::Win32::System::Diagnostics::Debug::{
        FlushInstructionCache, GetThreadContext, CONTEXT, CONTEXT_CONTROL_AMD64,
    };
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, Thread32First, Thread32Next, TH32CS_SNAPTHREAD, THREADENTRY32,
    };
    use windows_sys::Win32::System::Memory::{
        VirtualAlloc, VirtualFree, VirtualProtect, VirtualQuery, MEMORY_BASIC_INFORMATION,
        MEM_COMMIT, MEM_FREE, MEM_RELEASE, MEM_RESERVE, PAGE_EXECUTE_READWRITE, PAGE_GUARD,
        PAGE_NOACCESS,
    };
    use windows_sys::Win32::System::Threading::{
        GetCurrentProcess, GetCurrentProcessId, GetCurrentThreadId, GetExitCodeThread, OpenThread,
        ResumeThread, SuspendThread, THREAD_GET_CONTEXT, THREAD_QUERY_INFORMATION,
        THREAD_SUSPEND_RESUME,
    };

    /// What a chained detour rewrote, so [`Detour::uninstall`] can reverse
    /// exactly that value and nothing else.
    #[derive(Debug, Clone, Copy)]
    enum ChainPatch {
        /// `E9 rel32`: original/installed 4-byte displacement at `target + 1`.
        Rel32 {
            target: usize,
            original: [u8; 4],
            installed: [u8; 4],
        },
        /// `FF 25 [rip+disp32]`: original/installed qword at `slot`.
        Slot {
            slot: usize,
            original: u64,
            installed: u64,
        },
    }

    /// A live inline detour.  Never dropped automatically: the caller decides
    /// when (and whether) to restore the original bytes.
    pub struct Detour {
        target: usize,
        trampoline: usize,
        /// Kept for diagnostics; never freed while the process runs.
        stub: usize,
        /// Original bytes replaced by a fresh (non-chained) 14-byte patch.
        original: Vec<u8>,
        chain: Option<ChainPatch>,
    }

    impl Detour {
        /// Address of the relocated prologue (the original function body
        /// continues after it).
        pub fn trampoline(&self) -> usize {
            self.trampoline
        }

        pub fn stub(&self) -> usize {
            self.stub
        }

        pub fn target(&self) -> usize {
            self.target
        }

        /// Restore exactly the bytes/pointer the detour changed.
        pub fn uninstall(&mut self) -> Result<(), HookError> {
            let mut log = |_: &str| {};
            match self.chain {
                // Restoring a fresh 14-byte patch is exactly as sensitive as
                // installing it: suspend every other thread and verify none is
                // stopped inside the bytes being rewritten.
                None => patch_code_atomic(self.target, &self.original, &mut log),
                Some(ChainPatch::Rel32 {
                    target,
                    original,
                    installed,
                }) => write_rel32_atomic(target, installed, original, &mut log),
                Some(ChainPatch::Slot {
                    slot,
                    original,
                    installed,
                }) => swap_slot_atomic(slot, installed, original, &mut log),
            }
        }
    }

    fn read_code(addr: usize, len: usize) -> Result<Vec<u8>, HookError> {
        let end = addr
            .checked_add(len)
            .ok_or_else(|| HookError::Decode("target address overflows".into()))?;
        let mut current = addr;
        while current < end {
            let mut info = MEMORY_BASIC_INFORMATION::default();
            let written = unsafe {
                VirtualQuery(
                    current as *const c_void,
                    &mut info,
                    core::mem::size_of::<MEMORY_BASIC_INFORMATION>(),
                )
            };
            if written == 0 {
                return Err(HookError::Patch(format!(
                    "VirtualQuery failed at {current:#x}"
                )));
            }
            if info.State != MEM_COMMIT
                || info.Protect & PAGE_GUARD != 0
                || info.Protect & PAGE_NOACCESS != 0
            {
                return Err(HookError::Patch(format!(
                    "target page at {current:#x} is not readable code"
                )));
            }
            let Some(region_end) = (info.BaseAddress as usize).checked_add(info.RegionSize) else {
                return Err(HookError::Patch("target region overflows".into()));
            };
            if region_end <= current {
                return Err(HookError::Patch("target region does not advance".into()));
            }
            current = region_end.min(end);
        }
        let mut bytes = vec![0u8; len];
        unsafe {
            ptr::copy_nonoverlapping(addr as *const u8, bytes.as_mut_ptr(), len);
        }
        Ok(bytes)
    }

    fn in_range(addr: usize, range: (usize, usize)) -> bool {
        addr >= range.0 && addr.saturating_sub(range.0) < range.1.saturating_sub(range.0)
    }

    fn alloc_at(hint: usize, size: usize) -> Option<usize> {
        let ptr = unsafe {
            VirtualAlloc(
                hint as *const c_void,
                size,
                MEM_RESERVE | MEM_COMMIT,
                PAGE_EXECUTE_READWRITE,
            )
        };
        (!ptr.is_null()).then_some(ptr as usize)
    }

    /// Walk free regions within ±2 GiB of `near` and try to allocate there.
    fn alloc_in_free_region(near: usize, size: usize) -> Option<usize> {
        let low = near.saturating_sub(MAX_TRAMPOLINE_DISTANCE).max(0x1_0000);
        let high = near.saturating_add(MAX_TRAMPOLINE_DISTANCE);
        let mut addr = (low + 0xffff) & !0xffff;
        let mut probes = 0u32;
        while addr < high && probes < 8192 {
            let mut info = MEMORY_BASIC_INFORMATION::default();
            let written = unsafe {
                VirtualQuery(
                    addr as *const c_void,
                    &mut info,
                    core::mem::size_of::<MEMORY_BASIC_INFORMATION>(),
                )
            };
            if written == 0 {
                break;
            }
            let base = info.BaseAddress as usize;
            let Some(region_end) = base.checked_add(info.RegionSize) else {
                break;
            };
            if info.State == MEM_FREE {
                let hint = addr.max(base) & !0xffff;
                if let Some(ptr) = alloc_at(hint, size) {
                    if ptr.abs_diff(near) <= MAX_TRAMPOLINE_DISTANCE {
                        return Some(ptr);
                    }
                    unsafe {
                        VirtualFree(ptr as *mut c_void, 0, MEM_RELEASE);
                    }
                }
            }
            let next = region_end.max(addr.saturating_add(0x1_0000));
            if next <= addr {
                break;
            }
            addr = next;
            probes += 1;
        }
        None
    }

    fn alloc_exec(near: usize, size: usize, need_near: bool) -> Result<usize, HookError> {
        let size = (size.max(0x1000) + 0xfff) & !0xfff;
        // Hinted allocations every 16 MiB, out to ±2 GiB.
        for step in 0..=128u64 {
            let delta = (step * 0x10_0000) as usize;
            for direction in [true, false] {
                let hint = if direction {
                    near.wrapping_add(delta)
                } else {
                    near.wrapping_sub(delta)
                } & !0xffff;
                if hint == 0 {
                    continue;
                }
                if let Some(ptr) = alloc_at(hint, size) {
                    if !need_near || ptr.abs_diff(near) <= MAX_TRAMPOLINE_DISTANCE {
                        return Ok(ptr);
                    }
                    unsafe {
                        VirtualFree(ptr as *mut c_void, 0, MEM_RELEASE);
                    }
                }
            }
        }
        if let Some(ptr) = alloc_in_free_region(near, size) {
            return Ok(ptr);
        }
        if need_near {
            return Err(HookError::Patch(format!(
                "no executable memory within 2 GiB of {near:#x} for RIP-relative relocation"
            )));
        }
        let fallback = unsafe {
            VirtualAlloc(
                ptr::null(),
                size,
                MEM_RESERVE | MEM_COMMIT,
                PAGE_EXECUTE_READWRITE,
            )
        };
        if fallback.is_null() {
            Err(HookError::Patch(format!("VirtualAlloc({size:#x}) failed")))
        } else {
            Ok(fallback as usize)
        }
    }

    fn release_exec(addr: usize) {
        if addr != 0 {
            unsafe {
                VirtualFree(addr as *mut c_void, 0, MEM_RELEASE);
            }
        }
    }

    fn copy_to_exec(dest: usize, bytes: &[u8]) -> Result<(), HookError> {
        if dest == 0 || bytes.is_empty() {
            return Err(HookError::Patch("invalid executable buffer".into()));
        }
        unsafe {
            ptr::copy_nonoverlapping(bytes.as_ptr(), dest as *mut u8, bytes.len());
        }
        flush(dest, bytes.len());
        Ok(())
    }

    /// Allocate executable memory and copy `bytes` into it.  Used for native
    /// `Func` thunks.  The allocation is intentionally never released: the
    /// engine may hold the pointer for the rest of the process.
    pub fn write_executable(bytes: &[u8]) -> Result<usize, HookError> {
        if bytes.is_empty() {
            return Err(HookError::Patch("empty executable image".into()));
        }
        let mem = alloc_exec(0x1_0000_0000, 0x1000, false)?;
        copy_to_exec(mem, bytes)?;
        Ok(mem)
    }

    fn flush(addr: usize, len: usize) {
        unsafe {
            FlushInstructionCache(GetCurrentProcess(), addr as *const c_void, len);
        }
    }

    /// Restores the previous page protection when dropped, so no early return
    /// can leave the target page writable/executable.
    struct RestoreProtection {
        addr: usize,
        len: usize,
        old: u32,
    }

    impl Drop for RestoreProtection {
        fn drop(&mut self) {
            let mut ignored = 0u32;
            unsafe {
                VirtualProtect(self.addr as *const c_void, self.len, self.old, &mut ignored);
            }
        }
    }

    /// `CONTEXT` as returned by `GetThreadContext` must be 16-byte aligned on
    /// x64.  `windows-sys` declares it without an alignment attribute, so wrap
    /// it.
    #[repr(C, align(16))]
    struct AlignedContext(CONTEXT);

    const MAX_LOGGED_FAILURES: usize = 8;

    #[derive(Clone, Copy)]
    struct ThreadFail {
        tid: u32,
        op: &'static str,
        err: u32,
    }

    struct SuspendFailure {
        count: usize,
        exited_ignored: usize,
        samples: [ThreadFail; MAX_LOGGED_FAILURES],
        sample_len: usize,
    }

    impl SuspendFailure {
        fn new() -> Self {
            Self {
                count: 0,
                exited_ignored: 0,
                samples: [ThreadFail {
                    tid: 0,
                    op: "",
                    err: 0,
                }; MAX_LOGGED_FAILURES],
                sample_len: 0,
            }
        }

        fn record(&mut self, tid: u32, op: &'static str, err: u32) {
            self.count += 1;
            if self.sample_len < MAX_LOGGED_FAILURES {
                self.samples[self.sample_len] = ThreadFail { tid, op, err };
                self.sample_len += 1;
            }
        }

        fn format_details(&self) -> String {
            let mut out = String::new();
            for (i, sample) in self.samples[..self.sample_len].iter().enumerate() {
                if i > 0 {
                    out.push_str(", ");
                }
                let _ = core::fmt::Write::write_fmt(
                    &mut out,
                    format_args!("tid={} {} err={}", sample.tid, sample.op, sample.err),
                );
            }
            if self.count > self.sample_len {
                let _ = core::fmt::Write::write_fmt(
                    &mut out,
                    format_args!(", +{} more", self.count - self.sample_len),
                );
            }
            if self.exited_ignored > 0 {
                let _ = core::fmt::Write::write_fmt(
                    &mut out,
                    format_args!("; ignored {} exited", self.exited_ignored),
                );
            }
            out
        }
    }

    enum SuspendOutcome {
        Suspended {
            threads: SuspendedThreads,
            exited_ignored: usize,
        },
        Busy,
        Failed(SuspendFailure),
    }

    /// Suspended thread handles that resume themselves on drop.  Keeping this
    /// as a guard means every error/early-return path resumes the process.
    struct SuspendedThreads {
        handles: Vec<HANDLE>,
    }

    impl SuspendedThreads {
        fn len(&self) -> usize {
            self.handles.len()
        }

        fn resume(&mut self) {
            for handle in self.handles.drain(..) {
                unsafe {
                    ResumeThread(handle);
                    CloseHandle(handle);
                }
            }
        }
    }

    impl Drop for SuspendedThreads {
        fn drop(&mut self) {
            self.resume();
        }
    }

    fn other_thread_ids() -> Vec<u32> {
        let snapshot = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0) };
        if snapshot == windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE {
            return Vec::new();
        }
        let mut entry = THREADENTRY32 {
            dwSize: core::mem::size_of::<THREADENTRY32>() as u32,
            ..Default::default()
        };
        let process = unsafe { GetCurrentProcessId() };
        let current = unsafe { GetCurrentThreadId() };
        let mut ids = Vec::new();
        if unsafe { Thread32First(snapshot, &mut entry) } != 0 {
            loop {
                if entry.th32OwnerProcessID == process && entry.th32ThreadID != current {
                    ids.push(entry.th32ThreadID);
                }
                if unsafe { Thread32Next(snapshot, &mut entry) } == 0 {
                    break;
                }
            }
        }
        unsafe {
            CloseHandle(snapshot);
        }
        ids
    }

    /// Suspend every other thread and verify that none of them stopped inside
    /// the bytes that are about to be overwritten.
    fn suspend_others(addr: usize, len: usize) -> SuspendOutcome {
        let ids = other_thread_ids();
        if ids.is_empty() {
            return SuspendOutcome::Suspended {
                threads: SuspendedThreads {
                    handles: Vec::new(),
                },
                exited_ignored: 0,
            };
        }
        let mut opened: Vec<(u32, HANDLE)> = Vec::with_capacity(ids.len());
        let mut failure = SuspendFailure::new();
        for id in ids {
            let handle = unsafe {
                OpenThread(
                    THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_QUERY_INFORMATION,
                    0,
                    id,
                )
            };
            if handle.is_null() {
                let err = unsafe { GetLastError() };
                if err == ERROR_INVALID_PARAMETER {
                    // Thread already exited between snapshot and OpenThread.
                    failure.exited_ignored += 1;
                } else {
                    failure.record(id, "OpenThread", err);
                }
            } else {
                opened.push((id, handle));
            }
        }
        if failure.count > 0 {
            // Nothing has been suspended yet. Close opened handles without
            // calling ResumeThread, then report the failure.
            for (_, handle) in opened {
                unsafe {
                    CloseHandle(handle);
                }
            }
            return SuspendOutcome::Failed(failure);
        }
        // Pre-allocate before suspending any thread so no heap allocation
        // happens while another thread might hold the process heap lock.
        let mut threads = SuspendedThreads {
            handles: Vec::with_capacity(opened.len()),
        };
        for &(id, handle) in &opened {
            if unsafe { SuspendThread(handle) } == u32::MAX {
                let err = unsafe { GetLastError() };
                let mut exit_code = 0u32;
                let exited = unsafe { GetExitCodeThread(handle, &mut exit_code) } != 0
                    && exit_code != STILL_ACTIVE as u32;
                unsafe {
                    CloseHandle(handle);
                }
                if exited {
                    failure.exited_ignored += 1;
                } else {
                    failure.record(id, "SuspendThread", err);
                }
            } else {
                threads.handles.push(handle);
            }
        }
        if failure.count > 0 {
            // Dropping `threads` resumes and closes every handle we suspended.
            drop(threads);
            return SuspendOutcome::Failed(failure);
        }
        let end = addr.saturating_add(len);
        for &handle in &threads.handles {
            let mut context = AlignedContext(CONTEXT::default());
            context.0.ContextFlags = CONTEXT_CONTROL_AMD64;
            if unsafe { GetThreadContext(handle, &mut context.0) } == 0 {
                let mut exit_code = 0u32;
                let exited = unsafe { GetExitCodeThread(handle, &mut exit_code) } != 0
                    && exit_code != STILL_ACTIVE as u32;
                if exited {
                    continue;
                }
                // We could not prove where this thread stopped, so patching is
                // unsafe.  Drop the guard (resuming every thread) and retry.
                return SuspendOutcome::Busy;
            }
            let rip = context.0.Rip as usize;
            // The first byte belongs to the patch too: use a half-open
            // range `[addr, end)` rather than a strict `>`.
            if in_range(rip, (addr, end)) {
                // Dropping `threads` resumes every suspended thread.
                return SuspendOutcome::Busy;
            }
        }
        SuspendOutcome::Suspended {
            threads,
            exited_ignored: failure.exited_ignored,
        }
    }

    /// Allocation-free code write used while every other thread is suspended.
    ///
    /// The caller formats the human-readable error only after resuming the
    /// threads, so a heap-lock deadlock can never be triggered by `format!`
    /// inside the suspension window.
    fn write_patch_raw(addr: usize, bytes: &[u8]) -> Result<(), ()> {
        if bytes.is_empty() {
            return Ok(());
        }
        let mut old = 0u32;
        let changed: BOOL = unsafe {
            VirtualProtect(
                addr as *const c_void,
                bytes.len(),
                PAGE_EXECUTE_READWRITE,
                &mut old,
            )
        };
        if changed == 0 {
            return Err(());
        }
        let _restore = RestoreProtection {
            addr,
            len: bytes.len(),
            old,
        };
        unsafe {
            ptr::copy_nonoverlapping(bytes.as_ptr(), addr as *mut u8, bytes.len());
        }
        flush(addr, bytes.len());
        Ok(())
    }

    #[link(name = "kernel32")]
    extern "system" {
        #[cfg_attr(target_env = "gnu", link_name = "_InterlockedCompareExchange64")]
        #[cfg_attr(not(target_env = "gnu"), link_name = "InterlockedCompareExchange64")]
        fn InterlockedCompareExchange64(
            destination: *mut i64,
            exchange: i64,
            comparand: i64,
        ) -> i64;
    }

    /// 64-bit interlocked compare-exchange (`lock cmpxchg` on x64).
    fn cas64(addr: usize, expected: u64, desired: u64) -> u64 {
        debug_assert_eq!(addr & 7, 0, "CAS on unaligned address {addr:#x}");
        unsafe {
            InterlockedCompareExchange64(addr as *mut i64, desired as i64, expected as i64) as u64
        }
    }

    /// Atomic 64-bit load: a compare-exchange with identical exchange and
    /// comparand returns the current value without changing it.
    fn load64(addr: usize) -> u64 {
        cas64(addr, 0, 0)
    }

    fn protect_rwx(addr: usize, len: usize) -> Result<RestoreProtection, HookError> {
        let mut old = 0u32;
        let changed: BOOL =
            unsafe { VirtualProtect(addr as *const c_void, len, PAGE_EXECUTE_READWRITE, &mut old) };
        if changed == 0 {
            return Err(HookError::Patch(format!(
                "VirtualProtect(RWX) failed at {addr:#x}"
            )));
        }
        Ok(RestoreProtection { addr, len, old })
    }

    /// Rewrite only the 4-byte `rel32` of a 5-byte `E9` jump at `target`.
    ///
    /// When the displacement lies inside one 8-byte aligned qword, a single
    /// 64-bit compare-exchange covers it while preserving every surrounding
    /// byte.  Otherwise every other thread is suspended and exactly four
    /// bytes are written.  No byte after the jump is ever touched.
    fn write_rel32_atomic(
        target: usize,
        expected: [u8; 4],
        replacement: [u8; 4],
        log: &mut dyn FnMut(&str),
    ) -> Result<(), HookError> {
        if let Some((base, offset)) = rel32_cas_window(target) {
            let _restore = protect_rwx(base, 8)?;
            for _ in 0..64 {
                let current = load64(base);
                let current_bytes = current.to_le_bytes();
                if current_bytes[offset..offset + 4] != expected {
                    return Err(HookError::Patch(format!(
                        "rel32 at {target:#x} changed while patching (expected {}, found {})",
                        hex(&expected),
                        hex(&current_bytes[offset..offset + 4])
                    )));
                }
                let desired = splice_rel32(current, offset, replacement);
                if cas64(base, current, desired) == current {
                    flush(target, JMP_REL32_LEN);
                    log(&format!(
                        "M3: rel32 CAS swap at {:#x} (8-byte window) -> {}",
                        target + 1,
                        hex(&replacement)
                    ));
                    return Ok(());
                }
            }
            return Err(HookError::Patch(format!(
                "rel32 at {target:#x} kept changing; refused to patch"
            )));
        }
        log(&format!(
            "M3: rel32 at {target:#x} straddles an 8-byte window; suspending threads for a 4-byte write"
        ));
        patch_code_atomic_range(target + 1, &replacement, target, JMP_REL32_LEN, log)
    }

    /// Replace only the qword pointer slot used by `FF 25 [rip+disp32]`.
    fn swap_slot_atomic(
        slot: usize,
        expected: u64,
        replacement: u64,
        log: &mut dyn FnMut(&str),
    ) -> Result<(), HookError> {
        if slot & 7 == 0 {
            let _restore = protect_rwx(slot, 8)?;
            for _ in 0..64 {
                let current = load64(slot);
                if current != expected {
                    return Err(HookError::Patch(format!(
                        "slot at {slot:#x} changed while patching (expected {expected:#x}, found {current:#x})"
                    )));
                }
                if cas64(slot, current, replacement) == current {
                    flush(slot, 8);
                    log(&format!(
                        "M3: slot swap at {slot:#x}: {expected:#x} -> {replacement:#x}"
                    ));
                    return Ok(());
                }
            }
            return Err(HookError::Patch(format!(
                "slot at {slot:#x} kept changing; refused to patch"
            )));
        }
        log(&format!(
            "M3: slot at {slot:#x} is not 8-byte aligned; suspending threads for an 8-byte write"
        ));
        patch_code_atomic_range(slot, &replacement.to_le_bytes(), slot, 8, log)
    }

    /// Patch `addr` while no other thread can execute the bytes.
    fn patch_code_atomic(
        addr: usize,
        bytes: &[u8],
        log: &mut dyn FnMut(&str),
    ) -> Result<(), HookError> {
        patch_code_atomic_range(addr, bytes, addr, bytes.len(), log)
    }

    /// Like [`patch_code_atomic`], but checks that no suspended thread is
    /// stopped inside `[guard_addr, guard_addr + guard_len)` (the range whose
    /// interpretation depends on the write) rather than inside the write
    /// itself.
    fn patch_code_atomic_range(
        addr: usize,
        bytes: &[u8],
        guard_addr: usize,
        guard_len: usize,
        log: &mut dyn FnMut(&str),
    ) -> Result<(), HookError> {
        log(&format!(
            "M3: preparing atomic patch at {addr:#x} ({} bytes, suspending other threads)",
            bytes.len()
        ));
        const MAX_SUSPEND_FAIL_RETRIES: usize = 4;
        let mut failed_attempts = 0usize;
        for _ in 0..32 {
            match suspend_others(guard_addr, guard_len) {
                SuspendOutcome::Suspended {
                    mut threads,
                    exited_ignored,
                } => {
                    let suspended = threads.len();
                    // No formatting/allocation may happen while the threads
                    // are suspended: another thread could hold the heap lock.
                    let result = write_patch_raw(addr, bytes);
                    // Explicit, before logging: every path resumes the threads
                    // even if the raw write returns an error code.
                    threads.resume();
                    let result = result.map_err(|()| {
                        HookError::Patch(format!("VirtualProtect(RWX) failed at {addr:#x}"))
                    });
                    if exited_ignored > 0 {
                        log(&format!(
                            "M3: VirtualProtect(RWX) + patch written with {suspended} other thread(s) suspended (ignored {exited_ignored} exited)"
                        ));
                    } else {
                        log(&format!(
                            "M3: VirtualProtect(RWX) + patch written with {suspended} other thread(s) suspended"
                        ));
                    }
                    log("M3: FlushInstructionCache ok, original protection restored, threads resumed");
                    return result;
                }
                SuspendOutcome::Busy => {
                    thread::sleep(Duration::from_millis(1));
                }
                SuspendOutcome::Failed(failure) => {
                    failed_attempts += 1;
                    let details = failure.format_details();
                    if failed_attempts < MAX_SUSPEND_FAIL_RETRIES {
                        log(&format!(
                            "M3: could not suspend {} thread(s) (attempt {failed_attempts}/{MAX_SUSPEND_FAIL_RETRIES}; {details}); retrying in 15ms",
                            failure.count
                        ));
                        thread::sleep(Duration::from_millis(15));
                        continue;
                    }
                    // Patching while some thread could not be suspended (and
                    // therefore could not be verified) is not safe.  Leave the
                    // target untouched; all handles were closed by the guard.
                    log(&format!(
                        "M3: could not suspend {} thread(s) after {failed_attempts} attempt(s) ({details}); refusing to patch (target left untouched)",
                        failure.count
                    ));
                    return Err(HookError::Patch(format!(
                        "could not suspend {} other thread(s) ({details}); target left unpatched",
                        failure.count
                    )));
                }
            }
        }
        Err(HookError::Patch(
            "a thread stayed inside the patch range for 32 attempts".into(),
        ))
    }

    /// Install a notification detour on `target`.
    ///
    /// `drain` is called once per invocation of the target, after every
    /// volatile register and the flags have been saved.  The target's own
    /// body then runs unchanged through the trampoline.
    ///
    /// `code_range` is the executable image bounds used in diagnostics.  A
    /// leading jump is never followed: it is chained, even if it points
    /// outside the module (for example into another hook's detour).
    pub fn install(
        target: usize,
        drain: usize,
        code_range: (usize, usize),
        log: &mut dyn FnMut(&str),
    ) -> Result<Detour, HookError> {
        install_mode(target, drain, None, None, code_range, log)
    }

    /// Install a *relay* detour: the patched entry jumps straight to
    /// `handler`, a normal Rust `extern "system"` function with the target's
    /// own signature.  The handler is expected to call
    /// [`Detour::trampoline`] to run the original body.
    ///
    /// Unlike [`install`], no register-saving stub is generated: the relay is
    /// a plain C-ABI call, so the handler can read and rewrite arguments,
    /// skip the original and rewrite the return value.
    pub fn install_relay(
        target: usize,
        handler: usize,
        code_range: (usize, usize),
        log: &mut dyn FnMut(&str),
    ) -> Result<Detour, HookError> {
        install_mode(target, handler, Some(handler), None, code_range, log)
    }

    /// Relay installation that publishes the trampoline to `published`
    /// **before** the target entry is patched.
    ///
    /// The handler must be able to run as soon as another thread executes the
    /// patched entry.  `published` is set to the trampoline address (release)
    /// while the patching code still has every other thread suspended, so the
    /// handler never observes `0`; a failed patch resets it to `0`.
    pub fn install_relay_publishing(
        target: usize,
        handler: usize,
        published: &AtomicUsize,
        code_range: (usize, usize),
        log: &mut dyn FnMut(&str),
    ) -> Result<Detour, HookError> {
        install_mode(
            target,
            handler,
            Some(handler),
            Some(published),
            code_range,
            log,
        )
    }

    fn install_mode(
        target: usize,
        drain: usize,
        relay: Option<usize>,
        published: Option<&AtomicUsize>,
        code_range: (usize, usize),
        log: &mut dyn FnMut(&str),
    ) -> Result<Detour, HookError> {
        if target == 0 || drain == 0 {
            return Err(HookError::Patch("null hook address".into()));
        }
        log(&format!(
            "M3: target {target:#x} (module range {:#x}..{:#x}; leading jump will be chained, not followed)",
            code_range.0, code_range.1
        ));
        let code = read_code(target, MAX_PROLOGUE)?;
        log(&format!("M3: prologue bytes={}", hex(&code)));

        let mut read_qword = |slot: usize| -> Result<u64, HookError> {
            let bytes = read_code(slot, 8)?;
            let array: [u8; 8] = bytes.as_slice().try_into().map_err(|_| {
                HookError::Decode(format!("jump slot at {slot:#x} did not yield 8 bytes"))
            })?;
            Ok(u64::from_le_bytes(array))
        };
        let leading = leading_jump(&code, target, &mut read_qword)?;

        if let Some(jump) = leading {
            match jump {
                LeadingJump::Rel8 { destination } => {
                    let message = format!(
                        "M3: chaining refused: short jmp rel8 at {target:#x} -> {destination:#x} is unsupported"
                    );
                    log(&message);
                    return Err(HookError::UnsupportedChain(message));
                }
                LeadingJump::Rel32 { destination } => {
                    log(&format!(
                        "M3: strategy: chaining onto another tool's hook: rel32 at {target:#x} -> {destination:#x}"
                    ));
                    let original: [u8; 4] = code
                        .get(1..JMP_REL32_LEN)
                        .ok_or_else(|| HookError::Decode("rel32 prologue too short".into()))?
                        .try_into()
                        .map_err(|_| HookError::Decode("rel32 prologue too short".into()))?;
                    return install_rel32_chain(
                        target,
                        drain,
                        destination,
                        original,
                        relay,
                        published,
                        log,
                    );
                }
                LeadingJump::RipIndirect {
                    destination,
                    slot,
                    length,
                } => {
                    log(&format!(
                        "M3: strategy: chaining onto another tool's hook: slot swap at {slot:#x} -> {destination:#x} ({length}-byte jmp)"
                    ));
                    return install_slot_chain(
                        target,
                        drain,
                        destination,
                        slot,
                        relay,
                        published,
                        log,
                    );
                }
            }
        }

        log("M3: strategy: fresh prologue");
        let (instructions, stolen) = decode_prologue(&code, target)?;
        let mut offset = 0usize;
        for instruction in &instructions {
            log(&format!(
                "M3: +{offset:#04x} len={:#04x} {:?} {}",
                instruction.len(),
                instruction.flow_control(),
                instruction_text(instruction)
            ));
            offset += instruction.len();
        }
        log(&format!(
            "M3: stolen={stolen} bytes (covers the {JMP_ABS_LEN}-byte absolute jmp)"
        ));
        check_branch_targets(&code, target, stolen, log)?;
        if stolen > code.len() {
            return Err(HookError::Decode(format!(
                "stolen length {stolen} exceeds the {} prologue bytes read",
                code.len()
            )));
        }

        let need_near = instructions.iter().any(|instruction| {
            instruction.is_ip_rel_memory_operand()
                || (instruction.flow_control() == FlowControl::Call
                    && instruction.near_branch_target() != 0)
        });
        log(&format!(
            "M3: RIP-relative operand in prologue: {need_near} (trampoline max distance {MAX_TRAMPOLINE_DISTANCE:#x})"
        ));

        let trampoline_mem = alloc_exec(target, 0x400, need_near)?;
        log(&format!(
            "M3: trampoline at {trampoline_mem:#x} (distance {:#x})",
            trampoline_mem.abs_diff(target)
        ));

        let relocated = match encode(&instructions, stolen, trampoline_mem) {
            Ok(relocated) => relocated,
            Err(err) => {
                release_exec(trampoline_mem);
                return Err(err);
            }
        };
        if relocated.stolen != stolen {
            release_exec(trampoline_mem);
            return Err(HookError::Relocate("relocation length mismatch".into()));
        }
        log(&format!(
            "M3: relocated {stolen} bytes -> {} bytes: {}",
            relocated.bytes.len(),
            hex(&relocated.bytes)
        ));

        let mut trampoline_code = relocated.bytes;
        trampoline_code.extend_from_slice(&absolute_jmp(target.saturating_add(stolen)));
        if let Err(err) = copy_to_exec(trampoline_mem, &trampoline_code) {
            release_exec(trampoline_mem);
            return Err(err);
        }
        log(&format!("M3: trampoline bytes={}", hex(&trampoline_code)));

        let (stub_mem, stub, owned_stub) = match relay {
            Some(handler) => (handler, absolute_jmp(handler).to_vec(), None),
            None => {
                let stub_mem = match alloc_exec(target, 0x400, false) {
                    Ok(addr) => addr,
                    Err(err) => {
                        release_exec(trampoline_mem);
                        return Err(err);
                    }
                };
                let stub = build_stub(drain, trampoline_mem);
                if let Err(err) = copy_to_exec(stub_mem, &stub) {
                    release_exec(stub_mem);
                    release_exec(trampoline_mem);
                    return Err(err);
                }
                (stub_mem, stub, Some(stub_mem))
            }
        };
        log(&format!("M3: stub at {stub_mem:#x} bytes={}", hex(&stub)));

        let mut patch = Vec::with_capacity(stolen);
        patch.extend_from_slice(&absolute_jmp(stub_mem));
        patch.resize(stolen, 0x90);
        publish_trampoline(published, trampoline_mem);
        if let Err(err) = patch_code_atomic(target, &patch, log) {
            publish_trampoline(published, 0);
            if let Some(owned_stub) = owned_stub {
                release_exec(owned_stub);
            }
            release_exec(trampoline_mem);
            return Err(err);
        }

        log(&format!(
            "M3: detour installed: target={target:#x} trampoline={trampoline_mem:#x} stub={stub_mem:#x}"
        ));
        Ok(Detour {
            target,
            trampoline: trampoline_mem,
            stub: stub_mem,
            original: code[..stolen].to_vec(),
            chain: None,
        })
    }

    /// Chain onto an existing `E9 rel32` by replacing only the displacement.
    ///
    /// Both the stub and the trampoline are allocated within ±2 GiB so the
    /// 5-byte `E9` can reach the stub.  The trampoline is an absolute jump to
    /// the destination the other hook used.
    #[allow(clippy::too_many_arguments)]
    fn install_rel32_chain(
        target: usize,
        drain: usize,
        destination: usize,
        original: [u8; 4],
        relay: Option<usize>,
        published: Option<&AtomicUsize>,
        log: &mut dyn FnMut(&str),
    ) -> Result<Detour, HookError> {
        let trampoline_mem = match alloc_exec(target, 0x400, true) {
            Ok(addr) => addr,
            Err(err) => return Err(err),
        };
        log(&format!(
            "M3: chained trampoline at {trampoline_mem:#x} (distance {:#x})",
            trampoline_mem.abs_diff(target)
        ));
        let trampoline_code = absolute_jmp(destination).to_vec();
        if let Err(err) = copy_to_exec(trampoline_mem, &trampoline_code) {
            release_exec(trampoline_mem);
            return Err(err);
        }
        log(&format!(
            "M3: chained trampoline is one absolute jmp to {destination:#x}"
        ));

        let (stub_mem, stub) = match relay {
            Some(handler) => {
                let stub_mem = match alloc_exec(target, 0x400, true) {
                    Ok(addr) => addr,
                    Err(err) => {
                        release_exec(trampoline_mem);
                        return Err(err);
                    }
                };
                let stub = absolute_jmp(handler).to_vec();
                if let Err(err) = copy_to_exec(stub_mem, &stub) {
                    release_exec(stub_mem);
                    release_exec(trampoline_mem);
                    return Err(err);
                }
                (stub_mem, stub)
            }
            None => {
                let stub_mem = match alloc_exec(target, 0x400, true) {
                    Ok(addr) => addr,
                    Err(err) => {
                        release_exec(trampoline_mem);
                        return Err(err);
                    }
                };
                let stub = build_stub(drain, trampoline_mem);
                if let Err(err) = copy_to_exec(stub_mem, &stub) {
                    release_exec(stub_mem);
                    release_exec(trampoline_mem);
                    return Err(err);
                }
                (stub_mem, stub)
            }
        };
        log(&format!("M3: stub at {stub_mem:#x} bytes={}", hex(&stub)));

        let replacement = match chain_rel32(target, stub_mem) {
            Ok(rel32) => rel32,
            Err(err) => {
                release_exec(stub_mem);
                release_exec(trampoline_mem);
                return Err(err);
            }
        };
        log(&format!(
            "M3: chaining onto another tool's hook: rel32 → stub at {stub_mem:#x} (only bytes [{:#x}, {:#x}) change)",
            target + 1,
            target + JMP_REL32_LEN
        ));
        publish_trampoline(published, trampoline_mem);
        if let Err(err) = write_rel32_atomic(target, original, replacement, log) {
            publish_trampoline(published, 0);
            release_exec(stub_mem);
            release_exec(trampoline_mem);
            return Err(err);
        }

        log(&format!(
            "M3: detour installed: target={target:#x} trampoline={trampoline_mem:#x} stub={stub_mem:#x} (rel32 chain)"
        ));
        Ok(Detour {
            target,
            trampoline: trampoline_mem,
            stub: stub_mem,
            original: original.to_vec(),
            chain: Some(ChainPatch::Rel32 {
                target,
                original,
                installed: replacement,
            }),
        })
    }

    /// Chain onto an existing `FF 25 [rip+disp32]` by swapping only its slot.
    #[allow(clippy::too_many_arguments)]
    fn install_slot_chain(
        target: usize,
        drain: usize,
        destination: usize,
        slot: usize,
        relay: Option<usize>,
        published: Option<&AtomicUsize>,
        log: &mut dyn FnMut(&str),
    ) -> Result<Detour, HookError> {
        let trampoline_mem = match alloc_exec(target, 0x400, false) {
            Ok(addr) => addr,
            Err(err) => return Err(err),
        };
        log(&format!("M3: chained trampoline at {trampoline_mem:#x}"));
        let trampoline_code = absolute_jmp(destination).to_vec();
        if let Err(err) = copy_to_exec(trampoline_mem, &trampoline_code) {
            release_exec(trampoline_mem);
            return Err(err);
        }
        log(&format!(
            "M3: chained trampoline is one absolute jmp to {destination:#x}"
        ));

        let (stub_mem, installed, owned_stub) = match relay {
            Some(handler) => (handler, handler as u64, None),
            None => {
                let stub_mem = match alloc_exec(target, 0x400, false) {
                    Ok(addr) => addr,
                    Err(err) => {
                        release_exec(trampoline_mem);
                        return Err(err);
                    }
                };
                let stub = build_stub(drain, trampoline_mem);
                if let Err(err) = copy_to_exec(stub_mem, &stub) {
                    release_exec(stub_mem);
                    release_exec(trampoline_mem);
                    return Err(err);
                }
                log(&format!("M3: stub at {stub_mem:#x} bytes={}", hex(&stub)));
                (stub_mem, stub_mem as u64, Some(stub_mem))
            }
        };

        let original = destination as u64;
        log(&format!(
            "M3: chaining onto another tool's hook: slot swap at {slot:#x} → stub at {stub_mem:#x} (8-byte data write, no code change)"
        ));
        publish_trampoline(published, trampoline_mem);
        if let Err(err) = swap_slot_atomic(slot, original, installed, log) {
            publish_trampoline(published, 0);
            if let Some(owned_stub) = owned_stub {
                release_exec(owned_stub);
            }
            release_exec(trampoline_mem);
            return Err(err);
        }

        log(&format!(
            "M3: detour installed: target={target:#x} trampoline={trampoline_mem:#x} stub={stub_mem:#x} (slot chain)"
        ));
        Ok(Detour {
            target,
            trampoline: trampoline_mem,
            stub: stub_mem,
            original: Vec::new(),
            chain: Some(ChainPatch::Slot {
                slot,
                original,
                installed,
            }),
        })
    }
}

#[cfg(windows)]
pub use live::{install, install_relay, install_relay_publishing, write_executable, Detour};

#[cfg(not(windows))]
/// Live installation is Windows-only; pure relocation helpers still work.
pub fn install(
    _target: usize,
    _drain: usize,
    _code_range: (usize, usize),
    _log: &mut dyn FnMut(&str),
) -> Result<(), HookError> {
    Err(HookError::Unsupported)
}

#[cfg(test)]
mod tests {
    use super::*;
    use iced_x86::{Decoder, DecoderOptions};

    #[test]
    fn absolute_jump_is_fourteen_bytes_and_relative_to_itself() {
        let bytes = absolute_jmp(0x1122_3344_5566_7788);
        assert_eq!(bytes.len(), JMP_ABS_LEN);
        assert_eq!(&bytes[..6], &[0xff, 0x25, 0, 0, 0, 0]);
        assert_eq!(
            u64::from_le_bytes(bytes[6..14].try_into().unwrap()),
            0x1122_3344_5566_7788
        );
    }

    #[test]
    fn prologue_covers_an_absolute_jump() {
        // mov rax,[rip+0x1234] ; sub rsp,0x28 ; mov [rsp+8],rbx
        let code = [
            0x48, 0x8b, 0x05, 0x34, 0x12, 0x00, 0x00, 0x48, 0x83, 0xec, 0x28, 0x48, 0x89, 0x5c,
            0x24, 0x08,
        ];
        assert_eq!(prologue_len(&code).unwrap(), 16);
    }

    #[test]
    fn chains_a_jmp_rel32_first_prologue_as_one_absolute_jmp() {
        let ip = 0x1000_0000usize;
        let mut code = vec![0x90u8; 16];
        code[0] = 0xe9;
        code[1..5].copy_from_slice(&0x1234i32.to_le_bytes());
        let destination = ip + 5 + 0x1234;

        let jump = leading_jump(&code, ip, &mut |slot| {
            panic!("relative jump must not read a qword slot (got {slot:#x})")
        })
        .unwrap()
        .expect("leading jump detected");
        assert_eq!(jump, LeadingJump::Rel32 { destination });
        assert_eq!(jump.instruction_len(), JMP_REL32_LEN);

        let relocated = relocate_leading_jump(&code, ip, &mut |slot| {
            panic!("relative jump must not read a qword slot (got {slot:#x})")
        })
        .unwrap()
        .expect("leading jump detected");
        assert_eq!(relocated.stolen, JMP_REL32_LEN);
        assert_eq!(relocated.bytes, absolute_jmp(destination));
    }

    #[test]
    fn chains_a_jmp_rip_indirect_first_prologue_and_reads_the_qword() {
        let ip = 0x2000_0000usize;
        let destination = 0x1234_5678_9abc_def0u64;
        let mut code = vec![0x90u8; 24];
        code[..6].copy_from_slice(&[0xff, 0x25, 0x04, 0x00, 0x00, 0x00]);
        let slot = ip + 6 + 4;
        code[10..18].copy_from_slice(&destination.to_le_bytes());

        let jump = leading_jump(&code, ip, &mut |asked| {
            assert_eq!(asked, slot);
            Ok(destination)
        })
        .unwrap()
        .expect("leading jump detected");
        assert_eq!(
            jump,
            LeadingJump::RipIndirect {
                destination: destination as usize,
                slot,
                length: 6
            }
        );

        let relocated = relocate_leading_jump(&code, ip, &mut |asked| {
            assert_eq!(asked, slot);
            Ok(destination)
        })
        .unwrap()
        .expect("leading jump detected");
        assert_eq!(relocated.stolen, 6);
        assert_eq!(relocated.bytes, absolute_jmp(destination as usize));
    }

    #[test]
    fn chains_a_rex_jmp_rip_indirect_first_prologue() {
        let ip = 0x3000_0000usize;
        let destination = 0x0fed_cba9_8765_4321u64;
        let mut code = vec![0x90u8; 24];
        code[..7].copy_from_slice(&[0x48, 0xff, 0x25, 0x04, 0x00, 0x00, 0x00]);
        let slot = ip + 7 + 4;
        code[11..19].copy_from_slice(&destination.to_le_bytes());

        let relocated = relocate_leading_jump(&code, ip, &mut |asked| {
            assert_eq!(asked, slot);
            Ok(destination)
        })
        .unwrap()
        .expect("leading jump detected");
        assert_eq!(relocated.stolen, 7);
        assert_eq!(relocated.bytes, absolute_jmp(destination as usize));
    }

    #[test]
    fn refuses_to_chain_a_short_jmp_rel8() {
        let ip = 0x1000_0000usize;
        let code = [0xeb, 0x10, 0x90, 0x90];
        let destination = ip + 2 + 0x10;

        let jump = leading_jump(&code, ip, &mut |slot| {
            panic!("relative jump must not read a qword slot (got {slot:#x})")
        })
        .unwrap()
        .expect("leading jump detected");
        assert_eq!(jump, LeadingJump::Rel8 { destination });
        assert_eq!(jump.instruction_len(), 2);

        let err = relocate_leading_jump(&code, ip, &mut |_| {
            panic!("relative jump must not read a qword slot")
        })
        .unwrap_err();
        assert!(matches!(err, HookError::UnsupportedChain(_)), "{err}");
    }

    #[test]
    fn rel32_chain_changes_only_the_displacement() {
        let target = 0x1000_0000usize;
        let stub = target + 0x2000;
        let mut memory = vec![0xccu8; 16];
        memory[0] = 0xe9;
        memory[1..5].copy_from_slice(&0x1234_5678i32.to_le_bytes());
        let before = memory.clone();

        let displacement = chain_rel32(target, stub).unwrap();
        memory[1..JMP_REL32_LEN].copy_from_slice(&displacement);

        assert_eq!(memory[0], 0xe9, "opcode is untouched");
        assert_eq!(&memory[1..5], &displacement);
        assert_eq!(
            &memory[JMP_REL32_LEN..],
            &before[JMP_REL32_LEN..],
            "bytes after the first instruction are untouched"
        );

        let mut decoder = Decoder::with_ip(64, &memory, target as u64, DecoderOptions::NONE);
        let jump = decoder.decode();
        assert_eq!(jump.len(), JMP_REL32_LEN);
        assert_eq!(jump.near_branch_target(), stub as u64);
    }

    #[test]
    fn ff25_chain_changes_only_the_qword_slot() {
        let target = 0x2000_0000usize;
        let old = 0x1111_2222_3333_4444u64;
        let stub = 0x5555_6666_7777_8888u64;
        let slot_offset = 0x20usize;
        let displacement = slot_offset as i32 - 6;

        let mut memory = vec![0xaau8; 0x40];
        memory[..6].copy_from_slice(&[0xff, 0x25, 0, 0, 0, 0]);
        memory[2..6].copy_from_slice(&displacement.to_le_bytes());
        memory[slot_offset..slot_offset + 8].copy_from_slice(&old.to_le_bytes());
        let before = memory.clone();

        let jump = leading_jump(&memory[..8], target, &mut |asked| {
            assert_eq!(asked, target + slot_offset);
            Ok(old)
        })
        .unwrap()
        .expect("leading jump detected");
        assert_eq!(
            jump,
            LeadingJump::RipIndirect {
                destination: old as usize,
                slot: target + slot_offset,
                length: 6
            }
        );
        assert!(jump.is_slot());

        memory[slot_offset..slot_offset + 8].copy_from_slice(&chain_slot(stub as usize));

        assert_eq!(
            &memory[..6],
            &before[..6],
            "the FF 25 instruction bytes are untouched"
        );
        assert_eq!(
            &memory[6..slot_offset],
            &before[6..slot_offset],
            "bytes between the instruction and the slot are untouched"
        );
        assert_eq!(
            &memory[slot_offset + 8..],
            &before[slot_offset + 8..],
            "bytes after the slot are untouched"
        );
        assert_eq!(
            u64::from_le_bytes(memory[slot_offset..slot_offset + 8].try_into().unwrap()),
            stub
        );
    }

    #[test]
    fn rel32_cas_window_packs_only_the_displacement() {
        // target+1 == ..05: the rel32 straddles an 8-byte boundary, so the
        // installer must fall back to a suspended 4-byte write.
        assert_eq!(rel32_cas_window(0x1000_0004), None);

        // target+1 == ..09: one aligned qword covers bytes ..08..10.
        let target = 0x1000_0008usize;
        let (base, offset) = rel32_cas_window(target).expect("aligned window");
        assert_eq!(base, 0x1000_0008);
        assert_eq!(offset, 1);

        let current = 0x1122_3344_5566_7788u64;
        let rel32 = [1, 2, 3, 4];
        let desired = splice_rel32(current, offset, rel32);
        let current_bytes = current.to_le_bytes();
        let desired_bytes = desired.to_le_bytes();
        assert_eq!(&desired_bytes[offset..offset + 4], &rel32);
        assert_eq!(&desired_bytes[..offset], &current_bytes[..offset]);
        assert_eq!(&desired_bytes[offset + 4..], &current_bytes[offset + 4..]);
    }

    #[test]
    fn does_not_treat_a_normal_prologue_as_a_leading_jump() {
        let code = [
            0x48, 0x8b, 0x05, 0x34, 0x12, 0x00, 0x00, 0x48, 0x83, 0xec, 0x28, 0x48, 0x89, 0x5c,
            0x24, 0x08,
        ];
        let result = relocate_leading_jump(&code, 0x1000, &mut |_| {
            panic!("normal prologue must not read a jump slot")
        })
        .unwrap();
        assert!(result.is_none());
    }

    #[test]
    fn relocates_a_rip_relative_operand() {
        let code = [
            0x48, 0x8b, 0x05, 0x34, 0x12, 0x00, 0x00, 0x48, 0x83, 0xec, 0x28, 0x48, 0x89, 0x5c,
            0x24, 0x08,
        ];
        let old_ip = 0x1000_0000;
        let new_ip = 0x2000_0000;
        let relocated = relocate(&code, old_ip, new_ip).unwrap();
        assert_eq!(relocated.stolen, 16);

        let mut decoder =
            Decoder::with_ip(64, &relocated.bytes, new_ip as u64, DecoderOptions::NONE);
        let instruction = decoder.decode();
        assert_eq!(instruction.len(), 7);
        // mov rax,[rip+disp]: the displacement must now point at the same
        // absolute address as before.
        assert_eq!(
            instruction.memory_displacement64(),
            (old_ip as u64) + 7 + 0x1234
        );
    }

    #[test]
    fn relocation_fails_when_rip_relative_data_is_out_of_range() {
        let code = [
            0x48, 0x8b, 0x05, 0x34, 0x12, 0x00, 0x00, 0x48, 0x83, 0xec, 0x28, 0x48, 0x89, 0x5c,
            0x24, 0x08,
        ];
        // The data lives above 4 GiB and the trampoline is >2 GiB away: no
        // RIP- or EIP-relative encoding can reach it, so the encoder must
        // reject instead of truncating the displacement.
        let err = relocate(&code, 0x2_0000_0000, 0x1000_0000).unwrap_err();
        assert!(matches!(err, HookError::Relocate(_)), "{err}");
    }

    #[test]
    fn relocation_preserves_rip_relative_target_when_encoder_uses_eip_relative() {
        let code = [
            0x48, 0x8b, 0x05, 0x34, 0x12, 0x00, 0x00, 0x48, 0x83, 0xec, 0x28, 0x48, 0x89, 0x5c,
            0x24, 0x08,
        ];
        // iced may rewrite a RIP-relative operand as EIP-relative when the
        // target fits in 32 bits; the absolute address must not change.
        let new_ip = 0x1_0000_0000u64;
        let relocated = relocate(&code, 0x1000_0000, new_ip as usize).unwrap();
        let mut decoder = Decoder::with_ip(64, &relocated.bytes, new_ip, DecoderOptions::NONE);
        let instruction = decoder.decode();
        assert_eq!(
            instruction.ip_rel_memory_address(),
            0x1000_0000 + 7 + 0x1234
        );
    }

    #[test]
    fn rejects_a_call_in_the_prologue() {
        // sub rsp,0x28 ; call $+0x1000 ; nops (15 bytes total, covers 14).
        // A stolen call would return into bytes the detour overwrites.
        let mut code = vec![0x48, 0x83, 0xec, 0x28];
        let call_ip = 0x1000_0004u64;
        let call_target = call_ip + 5 + 0x1000;
        code.push(0xe8);
        code.extend_from_slice(&((call_target - (call_ip + 5)) as i32).to_le_bytes());
        code.extend_from_slice(&[0x90; 5]);

        let err = relocate(&code, 0x1000_0000, 0x2000_0000).unwrap_err();
        assert!(matches!(err, HookError::Relocate(_)), "{err}");
    }

    #[test]
    fn rejects_control_flow_in_the_prologue() {
        // ret is not a valid prologue for relocation.
        let err = prologue_len(&[0xc3, 0x90, 0x90, 0x90]).unwrap_err();
        assert!(matches!(err, HookError::Relocate(_)), "{err}");
    }

    #[test]
    fn rejects_a_branch_back_into_the_patched_range() {
        let mut code = vec![0x90u8; 32];
        // jmp short $-16 at +16 -> target = ip + 2, inside [ip, ip+14).
        code[16] = 0xeb;
        code[17] = 0xf0;
        let err = check_branch_targets(&code, 0x1000, 14, &mut |_| {}).unwrap_err();
        assert!(matches!(err, HookError::Relocate(_)), "{err}");
    }

    #[test]
    fn accepts_a_branch_outside_the_patched_range() {
        let mut code = vec![0x90u8; 32];
        // jmp short $+2 at +16 -> target = ip + 20, outside the patch range.
        code[16] = 0xeb;
        code[17] = 0x00;
        assert!(check_branch_targets(&code, 0x1000, 14, &mut |_| {}).is_ok());
    }

    #[test]
    fn stub_preserves_volatile_state_and_calls_both_addresses() {
        let drain = 0x1234_5678_9abc_def0u64;
        let trampoline = 0x0fed_cba9_8765_4321u64;
        let stub = build_stub(drain as usize, trampoline as usize);

        assert_eq!(stub[0], 0x9c, "pushfq first");
        assert_eq!(*stub.last().unwrap(), 0x0f, "ends inside the jmp address");
        assert!(
            stub.windows(8)
                .any(|window| window == { drain }.to_le_bytes().as_slice()),
            "drain pointer is embedded"
        );
        assert!(
            stub.windows(8)
                .any(|window| window == { trampoline }.to_le_bytes().as_slice()),
            "trampoline pointer is embedded"
        );
        // `call [rip+2]` must be followed by `jmp short +8`, then the pointer:
        // a plain `call [rip+0]` would return into the pointer bytes.
        let call = stub
            .windows(6)
            .position(|window| window == [0xff, 0x15, 0x02, 0, 0, 0])
            .expect("call qword ptr [rip+2]");
        assert_eq!(&stub[call + 6..call + 8], &[0xeb, 0x08], "skip jump");
        assert_eq!(
            &stub[call + 8..call + 16],
            drain.to_le_bytes(),
            "drain pointer after the skip jump"
        );
        assert!(stub
            .windows(6)
            .any(|window| window == [0xff, 0x25, 0, 0, 0, 0]));
    }

    #[test]
    fn stub_saves_full_fpu_state_and_keeps_stack_alignment() {
        let stub = build_stub(0x1000, 0x2000);
        assert!(
            stub.windows(7)
                .any(|window| window == [0x48, 0x81, 0xec, 0x28, 0x02, 0x00, 0x00]),
            "sub rsp, 0x228"
        );
        assert!(
            stub.windows(7)
                .any(|window| window == [0x48, 0x81, 0xc4, 0x28, 0x02, 0x00, 0x00]),
            "add rsp, 0x228"
        );
        assert!(
            stub.windows(3).any(|window| window == [0x0f, 0xae, 0x00]),
            "fxsave [rax]"
        );
        assert!(
            stub.windows(5)
                .any(|window| window == [0x0f, 0xae, 0x4c, 0x24, 0x20]),
            "fxrstor [rsp+0x20]"
        );
        // 0x228 is 8 mod 16, so entry rsp%16==8 becomes rsp%16==0 before call.
        assert_eq!(STUB_STACK % 16, 8);
    }

    #[test]
    fn decoder_reaches_a_valid_instruction_boundary() {
        // A normal MSVC prologue with a stack-relative save.
        let code = [
            0x48, 0x89, 0x5c, 0x24, 0x08, 0x48, 0x89, 0x74, 0x24, 0x10, 0x57, 0x48, 0x83, 0xec,
            0x20,
        ];
        assert_eq!(prologue_len(&code).unwrap(), 15);
    }
}
