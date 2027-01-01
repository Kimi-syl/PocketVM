// SPDX-License-Identifier: GPL-2.0-or-later
//! Guest-memory copy abstraction (slice 2).
//!
//! The Android supervisor copies syscall buffers to/from the guest
//! process. Two real backends, chosen at runtime on device:
//! - `process_vm_readv/writev` (preferred with seccomp-notify: guest is
//!   stopped in the kernel, supervisor reads its memory by pid)
//! - `PTRACE_PEEKDATA/POKEDATA` word-at-a-time (ptrace fallback)
//! Both need raw syscalls from the host process, so they live behind
//! this trait; host tests use `MockMemory`, an in-memory page map with
//! the same fault semantics (unmapped/short copy = EFAULT, never panic).

use std::collections::BTreeMap;

pub const PAGE_SIZE: u64 = 4096;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CopyError {
    /// Address range not (fully) mapped in guest.
    Fault,
    /// Length over the supervisor's per-syscall cap.
    TooLarge,
}

/// Hard cap per copy: a guest asking the supervisor to copy gigabytes
/// for one read/write is buggy or hostile. 1 MiB matches pipe capacity
/// order of magnitude; larger guest I/O loops in userspace anyway.
pub const MAX_COPY: usize = 1 << 20;

pub trait GuestMemory {
    fn read(&self, addr: u64, out: &mut [u8]) -> Result<(), CopyError>;
    fn write(&mut self, addr: u64, data: &[u8]) -> Result<(), CopyError>;

    fn read_vec(&self, addr: u64, len: usize) -> Result<Vec<u8>, CopyError> {
        if len > MAX_COPY {
            return Err(CopyError::TooLarge);
        }
        let mut buf = vec![0u8; len];
        self.read(addr, &mut buf)?;
        Ok(buf)
    }

    /// Copy a NUL-terminated guest string (path argument), bounded.
    fn read_cstr(&self, addr: u64, max: usize) -> Result<String, CopyError> {
        if max > MAX_COPY {
            return Err(CopyError::TooLarge);
        }
        let mut bytes = Vec::new();
        let mut chunk = [0u8; 64];
        while bytes.len() < max {
            let n = chunk.len().min(max - bytes.len());
            self.read(addr + bytes.len() as u64, &mut chunk[..n])?;
            if let Some(end) = chunk[..n].iter().position(|&b| b == 0) {
                bytes.extend_from_slice(&chunk[..end]);
                return String::from_utf8(bytes).map_err(|_| CopyError::Fault);
            }
            bytes.extend_from_slice(&chunk[..n]);
        }
        Err(CopyError::TooLarge)
    }

    fn read_u64(&self, addr: u64) -> Result<u64, CopyError> {
        let mut b = [0u8; 8];
        self.read(addr, &mut b)?;
        Ok(u64::from_le_bytes(b))
    }
    fn read_u32(&self, addr: u64) -> Result<u32, CopyError> {
        let mut b = [0u8; 4];
        self.read(addr, &mut b)?;
        Ok(u32::from_le_bytes(b))
    }
    fn write_u64(&mut self, addr: u64, v: u64) -> Result<(), CopyError> {
        self.write(addr, &v.to_le_bytes())
    }
    fn write_u32(&mut self, addr: u64, v: u32) -> Result<(), CopyError> {
        self.write(addr, &v.to_le_bytes())
    }
}

/// Which real backend the Android supervisor will use. Recorded in the
/// launch plan so device logs show which path a Note 11 took.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CopyBackend {
    ProcessVm,
    PtracePeekPoke,
}

impl CopyBackend {
    pub fn name(&self) -> &'static str {
        match self {
            Self::ProcessVm => "process_vm_readv/writev",
            Self::PtracePeekPoke => "PTRACE_PEEKDATA/POKEDATA",
        }
    }
}

/// Host-test guest memory: sparse 4 KiB pages, fault on unmapped.
#[derive(Debug, Default)]
pub struct MockMemory {
    pages: BTreeMap<u64, Box<[u8; PAGE_SIZE as usize]>>,
}

impl MockMemory {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn map_page(&mut self, addr: u64) {
        self.pages
            .entry(addr & !(PAGE_SIZE - 1))
            .or_insert_with(|| Box::new([0u8; PAGE_SIZE as usize]));
    }
    pub fn map_range(&mut self, addr: u64, len: u64) {
        let mut a = addr & !(PAGE_SIZE - 1);
        let end = addr.saturating_add(len);
        while a < end {
            self.map_page(a);
            a += PAGE_SIZE;
        }
    }
    pub fn unmap_range(&mut self, addr: u64, len: u64) {
        let mut a = addr & !(PAGE_SIZE - 1);
        let end = addr.saturating_add(len);
        while a < end {
            self.pages.remove(&a);
            a += PAGE_SIZE;
        }
    }
    pub fn mapped_pages(&self) -> usize {
        self.pages.len()
    }
}

impl GuestMemory for MockMemory {
    fn read(&self, addr: u64, out: &mut [u8]) -> Result<(), CopyError> {
        if out.len() > MAX_COPY {
            return Err(CopyError::TooLarge);
        }
        let mut done = 0usize;
        while done < out.len() {
            let cur = addr + done as u64;
            let page = self
                .pages
                .get(&(cur & !(PAGE_SIZE - 1)))
                .ok_or(CopyError::Fault)?;
            let off = (cur & (PAGE_SIZE - 1)) as usize;
            let n = (PAGE_SIZE as usize - off).min(out.len() - done);
            out[done..done + n].copy_from_slice(&page[off..off + n]);
            done += n;
        }
        Ok(())
    }
    fn write(&mut self, addr: u64, data: &[u8]) -> Result<(), CopyError> {
        if data.len() > MAX_COPY {
            return Err(CopyError::TooLarge);
        }
        // Validate whole range first: partial writes on fault would
        // leave guest memory half-updated, unlike a real copy fault
        // mid-buffer which the guest cannot observe as success.
        let mut probe = vec![0u8; data.len().min(1)];
        if !data.is_empty() {
            // touch first and last page via read of 1 byte each end
            self.read(addr, &mut probe)?;
            self.read(addr + data.len() as u64 - 1, &mut probe)?;
            // middle pages: walk page bases
            let mut a = (addr & !(PAGE_SIZE - 1)) + PAGE_SIZE;
            while a < addr + data.len() as u64 {
                if !self.pages.contains_key(&a) {
                    return Err(CopyError::Fault);
                }
                a += PAGE_SIZE;
            }
        }
        let mut done = 0usize;
        while done < data.len() {
            let cur = addr + done as u64;
            let page = self
                .pages
                .get_mut(&(cur & !(PAGE_SIZE - 1)))
                .ok_or(CopyError::Fault)?;
            let off = (cur & (PAGE_SIZE - 1)) as usize;
            let n = (PAGE_SIZE as usize - off).min(data.len() - done);
            page[off..off + n].copy_from_slice(&data[done..done + n]);
            done += n;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn copy_across_pages_and_fault() {
        let mut m = MockMemory::new();
        m.map_range(0x1_0000, 8192);
        m.write(0x1_0ff0, b"0123456789abcdef0123456789abcdef").unwrap();
        let got = m.read_vec(0x1_0ff0, 32).unwrap();
        assert_eq!(&got, b"0123456789abcdef0123456789abcdef");
        // unmapped
        assert_eq!(m.read_vec(0x9_0000, 4), Err(CopyError::Fault));
        assert_eq!(m.write(0x9_0000, b"x"), Err(CopyError::Fault));
        // straddling into unmapped must fault, not partially write
        assert_eq!(m.write(0x1_1ffc, b"abcdefgh"), Err(CopyError::Fault));
        assert_eq!(m.read_vec(0x1_1ffc, 4).unwrap(), vec![0, 0, 0, 0]);
    }

    #[test]
    fn cstr_and_scalar_helpers() {
        let mut m = MockMemory::new();
        m.map_range(0x2_0000, 4096);
        m.write(0x2_0000, b"/bin/busybox\0junk").unwrap();
        assert_eq!(m.read_cstr(0x2_0000, 4096).unwrap(), "/bin/busybox");
        m.write_u64(0x2_0100, 0xdead_beef).unwrap();
        assert_eq!(m.read_u64(0x2_0100).unwrap(), 0xdead_beef);
        m.write_u32(0x2_0108, 42).unwrap();
        assert_eq!(m.read_u32(0x2_0108).unwrap(), 42);
        // no NUL within bound
        m.write(0x2_0200, &[b'a'; 128]).unwrap();
        assert_eq!(m.read_cstr(0x2_0200, 64), Err(CopyError::TooLarge));
    }
}
