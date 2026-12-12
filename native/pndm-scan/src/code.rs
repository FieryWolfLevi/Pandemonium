//! Byte/string searches and decoded xrefs.
//!
//! Only RIP-relative references and direct near calls/jumps are tracked.
//! Decoding is done with `iced-x86` (decoder only) and the instruction's RVA
//! is reconstructed from the decoder position, so the rest of the library
//! never sees absolute addresses unless it asks for them.

use crate::image::Image;
use iced_x86::{Decoder, DecoderOptions, Mnemonic, OpKind};
use memchr::memmem;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Xref {
    /// RVA of the instruction that performs the reference/call.
    pub insn_rva: u32,
    /// Absolute virtual address of the target.
    pub target_va: u64,
}

#[derive(Debug, Clone, Default)]
pub struct Xrefs {
    pub ip_rel: Vec<Xref>,
    pub calls: Vec<Xref>,
    pub jumps: Vec<Xref>,
}

fn is_direct_near_branch(instr: &iced_x86::Instruction) -> bool {
    matches!(
        instr.op0_kind(),
        OpKind::NearBranch16 | OpKind::NearBranch32 | OpKind::NearBranch64
    )
}

pub fn utf16le(text: &str) -> Vec<u8> {
    text.encode_utf16().flat_map(|u| u.to_le_bytes()).collect()
}

/// Find all RVAs of `needle` in the bytes-backed part of every section.
pub fn find_bytes_in_image(image: &dyn Image, needle: &[u8]) -> Vec<u32> {
    let mut out = Vec::new();
    for section in image.sections() {
        let Some(bytes) = image.section_bytes(section) else {
            continue;
        };
        for pos in memmem::find_iter(bytes, needle) {
            out.push(section.rva.saturating_add(pos as u32));
        }
    }
    out.sort_unstable();
    out.dedup();
    out
}

pub fn find_ascii(image: &dyn Image, text: &str) -> Vec<u32> {
    find_bytes_in_image(image, text.as_bytes())
}

pub fn find_utf16le(image: &dyn Image, text: &str) -> Vec<u32> {
    find_bytes_in_image(image, &utf16le(text))
}

/// Decode `.text` once and collect RIP-relative references to `ip_targets`
/// and direct near calls/jumps to the respective target lists.
pub fn scan_xrefs(
    image: &dyn Image,
    ip_targets: &[u64],
    call_targets: &[u64],
    jump_targets: &[u64],
) -> Result<Xrefs, String> {
    let text = image
        .text_section()
        .ok_or_else(|| "image has no executable .text section".to_string())?;
    let bytes = image
        .section_bytes(text)
        .ok_or_else(|| ".text section is not backed by file bytes".to_string())?;
    let mut decoder = Decoder::with_ip(
        64,
        bytes,
        image.base_va().wrapping_add(text.rva as u64),
        DecoderOptions::NONE,
    );

    let mut out = Xrefs::default();
    while decoder.can_decode() {
        let pos = decoder.position();
        let instr = decoder.decode();
        let rva = text.rva.saturating_add(pos as u32);

        if !ip_targets.is_empty() && instr.is_ip_rel_memory_operand() {
            let target = instr.ip_rel_memory_address();
            if ip_targets.contains(&target) {
                out.ip_rel.push(Xref {
                    insn_rva: rva,
                    target_va: target,
                });
            }
        }

        if !call_targets.is_empty()
            && instr.mnemonic() == Mnemonic::Call
            && is_direct_near_branch(&instr)
        {
            let target = instr.near_branch_target();
            if call_targets.contains(&target) {
                out.calls.push(Xref {
                    insn_rva: rva,
                    target_va: target,
                });
            }
        }

        if !jump_targets.is_empty()
            && instr.mnemonic() == Mnemonic::Jmp
            && is_direct_near_branch(&instr)
        {
            let target = instr.near_branch_target();
            if jump_targets.contains(&target) {
                out.jumps.push(Xref {
                    insn_rva: rva,
                    target_va: target,
                });
            }
        }
    }

    Ok(out)
}
