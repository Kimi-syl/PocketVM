//! Guest ELF64/AArch64 loader plan. Parses and validates a guest binary
//! (e.g. Alpine busybox / musl ld) and computes segment mappings + initial
//! stack layout. Slice 1 does NOT execute it: execution needs the Android
//! seccomp/ptrace supervisor (next slice), because guest code must never
//! run unintercepted with host permissions.

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Segment {
    pub vaddr: u64,
    pub mem_size: u64,
    pub file_offset: u64,
    pub file_size: u64,
    pub flags: u32, // PF_R=4 PF_W=2 PF_X=1
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoadPlan {
    pub entry: u64,
    pub segments: Vec<Segment>,
    pub interp: Option<String>,
    pub stack_top: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ElfError {
    TooSmall,
    BadMagic,
    Not64Bit,
    NotLittleEndian,
    NotAarch64,
    NotExecutableOrPie,
    TruncatedProgramHeaders,
}

fn u16le(b: &[u8], off: usize) -> Option<u16> {
    Some(u16::from_le_bytes(b.get(off..off + 2)?.try_into().ok()?))
}
fn u32le(b: &[u8], off: usize) -> Option<u32> {
    Some(u32::from_le_bytes(b.get(off..off + 4)?.try_into().ok()?))
}
fn u64le(b: &[u8], off: usize) -> Option<u64> {
    Some(u64::from_le_bytes(b.get(off..off + 8)?.try_into().ok()?))
}

pub const EM_AARCH64: u16 = 183;
pub const PT_LOAD: u32 = 1;
pub const PT_INTERP: u32 = 3;

pub fn plan_load(elf: &[u8], stack_top: u64) -> Result<LoadPlan, ElfError> {
    if elf.len() < 64 {
        return Err(ElfError::TooSmall);
    }
    if &elf[0..4] != b"\x7fELF" {
        return Err(ElfError::BadMagic);
    }
    if elf[4] != 2 {
        return Err(ElfError::Not64Bit);
    }
    if elf[5] != 1 {
        return Err(ElfError::NotLittleEndian);
    }
    let e_type = u16le(elf, 16).ok_or(ElfError::TooSmall)?;
    if e_type != 2 && e_type != 3 {
        // ET_EXEC or ET_DYN (PIE / shared object interpreter)
        return Err(ElfError::NotExecutableOrPie);
    }
    if u16le(elf, 18).ok_or(ElfError::TooSmall)? != EM_AARCH64 {
        return Err(ElfError::NotAarch64);
    }
    let entry = u64le(elf, 24).ok_or(ElfError::TooSmall)?;
    let phoff = u64le(elf, 32).ok_or(ElfError::TooSmall)? as usize;
    let phentsize = u16le(elf, 54).ok_or(ElfError::TooSmall)? as usize;
    let phnum = u16le(elf, 56).ok_or(ElfError::TooSmall)? as usize;
    if phentsize < 56 {
        return Err(ElfError::TruncatedProgramHeaders);
    }
    let mut segments = Vec::new();
    let mut interp = None;
    for i in 0..phnum {
        let off = phoff
            .checked_add(i * phentsize)
            .ok_or(ElfError::TruncatedProgramHeaders)?;
        let p_type = u32le(elf, off).ok_or(ElfError::TruncatedProgramHeaders)?;
        let p_flags = u32le(elf, off + 4).ok_or(ElfError::TruncatedProgramHeaders)?;
        let p_offset = u64le(elf, off + 8).ok_or(ElfError::TruncatedProgramHeaders)?;
        let p_vaddr = u64le(elf, off + 16).ok_or(ElfError::TruncatedProgramHeaders)?;
        let p_filesz = u64le(elf, off + 32).ok_or(ElfError::TruncatedProgramHeaders)?;
        let p_memsz = u64le(elf, off + 40).ok_or(ElfError::TruncatedProgramHeaders)?;
        match p_type {
            PT_LOAD => segments.push(Segment {
                vaddr: p_vaddr,
                mem_size: p_memsz,
                file_offset: p_offset,
                file_size: p_filesz,
                flags: p_flags,
            }),
            PT_INTERP => {
                let start = p_offset as usize;
                let end = start + p_filesz as usize;
                let raw = elf
                    .get(start..end)
                    .ok_or(ElfError::TruncatedProgramHeaders)?;
                interp = Some(
                    String::from_utf8_lossy(raw)
                        .trim_end_matches('\0')
                        .to_string(),
                );
            }
            _ => {}
        }
    }
    Ok(LoadPlan {
        entry,
        segments,
        interp,
        stack_top,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn synthetic_elf() -> Vec<u8> {
        let mut e = vec![0u8; 64 + 56 * 2 + 32];
        e[0..4].copy_from_slice(b"\x7fELF");
        e[4] = 2;
        e[5] = 1;
        e[16..18].copy_from_slice(&3u16.to_le_bytes()); // ET_DYN
        e[18..20].copy_from_slice(&EM_AARCH64.to_le_bytes());
        e[24..32].copy_from_slice(&0x1000u64.to_le_bytes()); // entry
        e[32..40].copy_from_slice(&64u64.to_le_bytes()); // phoff
        e[54..56].copy_from_slice(&56u16.to_le_bytes());
        e[56..58].copy_from_slice(&2u16.to_le_bytes());
        // PT_LOAD
        let p = 64;
        e[p..p + 4].copy_from_slice(&PT_LOAD.to_le_bytes());
        e[p + 4..p + 8].copy_from_slice(&5u32.to_le_bytes());
        e[p + 16..p + 24].copy_from_slice(&0u64.to_le_bytes());
        e[p + 32..p + 40].copy_from_slice(&0x100u64.to_le_bytes());
        e[p + 40..p + 48].copy_from_slice(&0x200u64.to_le_bytes());
        // PT_INTERP -> "/lib/ld-musl-aarch64.so.1\0" at offset 64+112
        let p2 = 64 + 56;
        let interp = b"/lib/ld-musl-aarch64.so.1\0";
        e[p2..p2 + 4].copy_from_slice(&PT_INTERP.to_le_bytes());
        e[p2 + 8..p2 + 16].copy_from_slice(&((64 + 112) as u64).to_le_bytes());
        e[p2 + 32..p2 + 40].copy_from_slice(&(interp.len() as u64).to_le_bytes());
        e[64 + 112..64 + 112 + interp.len()].copy_from_slice(interp);
        e
    }

    #[test]
    fn parses_arm64_pie_with_interp() {
        let plan = plan_load(&synthetic_elf(), 0x7fff_0000).unwrap();
        assert_eq!(plan.entry, 0x1000);
        assert_eq!(plan.segments.len(), 1);
        assert_eq!(plan.interp.as_deref(), Some("/lib/ld-musl-aarch64.so.1"));
    }

    #[test]
    fn rejects_x86_64() {
        let mut e = synthetic_elf();
        e[18..20].copy_from_slice(&62u16.to_le_bytes());
        assert_eq!(plan_load(&e, 0), Err(ElfError::NotAarch64));
    }
}
