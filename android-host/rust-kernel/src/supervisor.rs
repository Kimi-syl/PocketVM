// SPDX-License-Identifier: GPL-2.0-or-later
//! Supervisor design (slice 2): seccomp-notify preferred, ptrace fallback.
//!
//! Host-testable parts: wire structs + ioctl numbers for
//! SECCOMP_IOCTL_NOTIF_*, notification validation, response building,
//! BPF filter program construction (which syscalls trap to supervisor
//! vs run natively), ptrace fallback step plan, and the event state
//! machine that turns a trapped syscall into a kernel dispatch.
//! The actual fork/seccomp/ioctl syscalls run only in the Android
//! host process on device; nothing here claims a guest has booted.

use crate::memory::{CopyBackend, GuestMemory};
use crate::syscall::Syscall;

// linux/seccomp.h
pub const SECCOMP_SET_MODE_FILTER: u64 = 1;
pub const SECCOMP_FILTER_FLAG_NEW_LISTENER: u64 = 1 << 3;
pub const SECCOMP_RET_ALLOW: u32 = 0x7fff_0000;
pub const SECCOMP_RET_USER_NOTIF: u32 = 0x7fc0_0000;
pub const SECCOMP_RET_KILL_PROCESS: u32 = 0x8000_0000;
// _IOWR('!', 0, struct seccomp_notif) etc; sizes: notif=80, resp=24.
pub const SECCOMP_IOCTL_NOTIF_RECV: u64 = 0xc050_2100;
pub const SECCOMP_IOCTL_NOTIF_SEND: u64 = 0xc018_2101;
pub const SECCOMP_IOCTL_NOTIF_ID_VALID: u64 = 0x4008_2102;
pub const SECCOMP_IOCTL_NOTIF_ADDFD: u64 = 0x4018_2103;

/// struct seccomp_data (64 bytes) as delivered in a notification.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[repr(C)]
pub struct SeccompData {
    pub nr: i32,
    pub arch: u32,
    pub instruction_pointer: u64,
    pub args: [u64; 6],
}
pub const AUDIT_ARCH_AARCH64: u32 = 0xc000_00b7;

/// struct seccomp_notif (80 bytes).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[repr(C)]
pub struct SeccompNotif {
    pub id: u64,
    pub pid: u32,
    pub flags: u32,
    pub data: SeccompData,
}

/// struct seccomp_notif_resp (24 bytes).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[repr(C)]
pub struct SeccompNotifResp {
    pub id: u64,
    pub val: i64,
    pub error: i32,
    pub flags: u32,
}
/// SECCOMP_USER_NOTIF_FLAG_CONTINUE: let guest syscall run natively.
/// Only for syscalls on the native allowlist (pure compute/clock reads
/// that cannot touch host paths); everything else we answer ourselves.
pub const SECCOMP_USER_NOTIF_FLAG_CONTINUE: u32 = 1;

impl SeccompNotif {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.id == 0 {
            return Err("notif id 0");
        }
        if self.pid == 0 {
            return Err("notif pid 0");
        }
        if self.data.arch != AUDIT_ARCH_AARCH64 {
            return Err("guest arch not aarch64");
        }
        if self.data.nr < 0 {
            return Err("negative syscall nr");
        }
        Ok(())
    }
    pub fn syscall(&self) -> Syscall {
        Syscall::new(self.data.nr as u64, self.data.args)
    }
    /// Response carrying our kernel's return value. Linux convention:
    /// negative result goes in `error` as -errno, val=0.
    pub fn respond(&self, result: i64) -> SeccompNotifResp {
        if result < 0 && result >= -4095 {
            SeccompNotifResp {
                id: self.id,
                val: 0,
                error: result as i32,
                flags: 0,
            }
        } else {
            SeccompNotifResp {
                id: self.id,
                val: result,
                error: 0,
                flags: 0,
            }
        }
    }
    pub fn respond_continue(&self) -> SeccompNotifResp {
        SeccompNotifResp {
            id: self.id,
            val: 0,
            error: 0,
            flags: SECCOMP_USER_NOTIF_FLAG_CONTINUE,
        }
    }
}

/// Syscalls allowed to run natively on Android's kernel without
/// trapping: no path/fd/namespace access, result depends only on
/// guest's own memory/registers. Everything else traps to us.
/// (getpid etc. must trap: guest pid namespace is ours, not host's.)
/// Allowlist (kept explicit so the trap list is auditable):
/// clock_gettime/gettimeofday are NOT here: the guest clock is ours.
/// sched_yield, getcpu — pure hints, no observable host state.
pub const NATIVE_ALLOW: &[u64] = &[124 /* sched_yield */, 168 /* getcpu */];

/// Classic BPF program: trap every syscall to user-notify except
/// NATIVE_ALLOW; kill on wrong arch (guest is arm64-only).
/// Returns (code, jt, jf, k) sock_filter tuples for SECCOMP_SET_MODE_FILTER.
pub fn build_filter() -> Vec<(u16, u8, u8, u32)> {
    // BPF_LD|W|ABS=0x20, BPF_JMP|JEQ|K=0x15, BPF_RET|K=0x06
    // seccomp_data offsets: nr=0, arch=4
    let mut p = vec![
        (0x20, 0, 0, 4),                              // load arch
        (0x15, 1, 0, AUDIT_ARCH_AARCH64),             // if aarch64 skip kill
        (0x06, 0, 0, SECCOMP_RET_KILL_PROCESS),       // kill
        (0x20, 0, 0, 0),                              // load nr
    ];
    for &nr in NATIVE_ALLOW {
        // if nr == allowed, jump to final ALLOW (patched below)
        p.push((0x15, 0, 0, nr as u32));
    }
    p.push((0x06, 0, 0, SECCOMP_RET_USER_NOTIF));
    p.push((0x06, 0, 0, SECCOMP_RET_ALLOW));
    // patch allow jumps: instruction i jumps jt forward to ALLOW index
    let allow_idx = p.len() - 1;
    for (i, insn) in p.iter_mut().enumerate() {
        if insn.0 == 0x15 && NATIVE_ALLOW.contains(&(insn.3 as u64)) {
            insn.1 = (allow_idx - i - 1) as u8;
        }
    }
    p
}

/// ptrace fallback plan (when seccomp-notify unavailable on the OEM
/// kernel / zygote policy): ordered steps the Android host performs.
/// PTRACE_SYSEMU where available avoids executing the trapped syscall
/// on host kernel; otherwise syscall-entry stop + rewrite nr to -1.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PtraceStep {
    ForkGuest,
    Traceme,
    SetOptionsSysGood,
    SyscallEntryStop,
    ReadRegsX8Nr,
    CopyGuestMemory,
    DispatchKernel,
    WriteRegsX0Result,
    SyscallExitStop,
    Continue,
}

pub fn ptrace_plan(sysemu_available: bool) -> Vec<PtraceStep> {
    use PtraceStep::*;
    let mut v = vec![ForkGuest, Traceme, SetOptionsSysGood, SyscallEntryStop, ReadRegsX8Nr, CopyGuestMemory, DispatchKernel, WriteRegsX0Result];
    if !sysemu_available {
        v.push(SyscallExitStop);
    }
    v.push(Continue);
    v
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InterceptMode {
    SeccompNotify,
    PtraceSysemu,
    PtraceSyscall,
}

impl InterceptMode {
    pub fn copy_backend(&self) -> CopyBackend {
        match self {
            Self::SeccompNotify => CopyBackend::ProcessVm,
            _ => CopyBackend::PtracePeekPoke,
        }
    }
    /// Preference order probe result -> mode. Seccomp-notify needs
    /// kernel >=5.0 + listener fd creation allowed from app process.
    pub fn choose(seccomp_notify_ok: bool, sysemu_ok: bool) -> Self {
        if seccomp_notify_ok {
            Self::SeccompNotify
        } else if sysemu_ok {
            Self::PtraceSysemu
        } else {
            Self::PtraceSyscall
        }
    }
}

/// One trapped-syscall event through the supervisor state machine.
/// Host-testable: feed a notif + guest memory, get response + whether
/// guest buffers were written back. Buffer convention matches
/// Kernel::dispatch: arg1 = buffer addr, arg2 = length for read/write
/// style calls; path syscalls read a cstr from arg1.
pub struct Supervisor {
    pub mode: InterceptMode,
    pub trapped: u64,
    pub continued: u64,
}

impl Supervisor {
    pub fn new(mode: InterceptMode) -> Self {
        Self { mode, trapped: 0, continued: 0 }
    }

    pub fn handle<M: GuestMemory>(
        &mut self,
        kernel: &mut crate::kernel::Kernel,
        guest_pid: i32,
        notif: &SeccompNotif,
        mem: &mut M,
    ) -> SeccompNotifResp {
        if notif.validate().is_err() {
            return SeccompNotifResp { id: notif.id, val: 0, error: -22, flags: 0 };
        }
        let call = notif.syscall();
        if NATIVE_ALLOW.contains(&call.nr) {
            self.continued += 1;
            return notif.respond_continue();
        }
        self.trapped += 1;
        // Buffer: read-style syscalls get guest bytes in, write-style
        // get kernel bytes out. Size from arg2 capped by MAX_COPY.
        let buf_addr = call.args[1];
        let buf_len = (call.args[2] as usize).min(crate::memory::MAX_COPY);
        let mut buf = if buf_len > 0 && buf_addr != 0 {
            mem.read_vec(buf_addr, buf_len).unwrap_or_else(|_| vec![0u8; buf_len])
        } else {
            Vec::new()
        };
        // Path argument for openat-style calls lives at arg1.
        let path = if call.nr == crate::syscall::SYS_OPENAT {
            mem.read_cstr(call.args[1], 4096).ok()
        } else {
            None
        };
        if call.nr == crate::syscall::SYS_OPENAT && path.is_none() {
            return notif.respond(crate::syscall::EFAULT);
        }
        let result = kernel.dispatch(guest_pid, call, &mut buf, path.as_deref());
        // Write back buffer for syscalls that fill it.
        if matches!(
            call.nr,
            crate::syscall::SYS_READ
                | crate::syscall::SYS_UNAME
                | crate::syscall::SYS_GETRANDOM
                | crate::syscall::SYS_CLOCK_GETTIME
                | crate::syscall::SYS_IOCTL
                | crate::syscall::SYS_POLL
                | crate::syscall::SYS_WAIT4
                | crate::syscall::SYS_RT_SIGACTION
        ) && !buf.is_empty()
            && buf_addr != 0
        {
            let _ = mem.write(buf_addr, &buf);
        }
        notif.respond(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::MockMemory;

    fn notif(nr: i32, args: [u64; 6]) -> SeccompNotif {
        SeccompNotif {
            id: 7,
            pid: 1234,
            flags: 0,
            data: SeccompData { nr, arch: AUDIT_ARCH_AARCH64, instruction_pointer: 0, args },
        }
    }

    #[test]
    fn struct_sizes_match_kernel_abi() {
        assert_eq!(std::mem::size_of::<SeccompData>(), 64);
        assert_eq!(std::mem::size_of::<SeccompNotif>(), 80);
        assert_eq!(std::mem::size_of::<SeccompNotifResp>(), 24);
    }

    #[test]
    fn filter_traps_except_allowlist_and_kills_wrong_arch() {
        let p = build_filter();
        assert_eq!(p[2].3, SECCOMP_RET_KILL_PROCESS);
        assert_eq!(p[p.len() - 2].3, SECCOMP_RET_USER_NOTIF);
        assert_eq!(p[p.len() - 1].3, SECCOMP_RET_ALLOW);
        // each allow jump lands exactly on ALLOW
        for (i, insn) in p.iter().enumerate() {
            if insn.0 == 0x15 && NATIVE_ALLOW.contains(&(insn.3 as u64)) {
                assert_eq!(i + 1 + insn.1 as usize, p.len() - 1);
            }
        }
    }

    #[test]
    fn supervisor_dispatches_write_and_continues_yield() {
        let mut k = crate::kernel::Kernel::new();
        let mut mem = MockMemory::new();
        mem.map_range(0x1_0000, 4096);
        mem.write(0x1_0000, b"hi from guest\n").unwrap();
        let mut sup = Supervisor::new(InterceptMode::SeccompNotify);
        let resp = sup.handle(&mut k, 1, &notif(64, [1, 0x1_0000, 14, 0, 0, 0]), &mut mem);
        assert_eq!(resp.val, 14);
        assert_eq!(k.console.output_str(), "hi from guest\n");
        let resp = sup.handle(&mut k, 1, &notif(124, [0; 6]), &mut mem);
        assert_eq!(resp.flags, SECCOMP_USER_NOTIF_FLAG_CONTINUE);
        // bad arch rejected
        let mut bad = notif(64, [0; 6]);
        bad.data.arch = 0x4000_003e;
        assert_eq!(sup.handle(&mut k, 1, &bad, &mut mem).error, -22);
        // errno encoding
        let resp = sup.handle(&mut k, 1, &notif(9999, [0; 6]), &mut mem);
        assert_eq!(resp.error, -38);
    }

    #[test]
    fn mode_choice_and_ptrace_plan() {
        assert_eq!(InterceptMode::choose(true, true), InterceptMode::SeccompNotify);
        assert_eq!(InterceptMode::choose(false, true), InterceptMode::PtraceSysemu);
        assert_eq!(InterceptMode::choose(false, false), InterceptMode::PtraceSyscall);
        assert!(ptrace_plan(true).len() < ptrace_plan(false).len());
    }
}
