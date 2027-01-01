// SPDX-License-Identifier: GPL-2.0-or-later
//! Boot wiring (slice 3): rootfs seed -> boot check -> init process ->
//! supervisor event loop, host-testable end to end with MockMemory.
//!
//! On device the Android host forks the guest, installs the seccomp
//! filter (or ptrace), then feeds real notifications into
//! `BootSession::handle`. Here the same path is driven by scripted
//! notifications simulating busybox init, so the wiring — not just
//! the pieces — is tested. Guest does NOT boot on device yet; the
//! boot marker is the contract the device proof must produce.

use crate::kernel::Kernel;
use crate::memory::GuestMemory;
use crate::rootfs::{alpine_boot_check, seed_from_tar, SeedError, SeedReport};
use crate::supervisor::{InterceptMode, SeccompNotif, SeccompNotifResp, Supervisor};

/// Line init must print to console for a boot to count as proven.
/// Device test: install APK, start guest, this exact line in console
/// log + `uname -a` showing the release below = boot proof.
pub const BOOT_MARKER: &str = "POCKETVM_BOOT_OK";
pub const KERNEL_RELEASE: &str = "6.18.0-pocketvm-rust";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BootError {
    Seed(SeedError),
    Missing(Vec<&'static str>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BootReport {
    pub seed: SeedReport,
    pub init_pid: i32,
    pub trapped: u64,
    pub continued: u64,
    pub marker_seen: bool,
    pub init_exit: Option<i64>,
}

pub struct BootSession {
    pub kernel: Kernel,
    pub supervisor: Supervisor,
    pub init_pid: i32,
    seed: SeedReport,
    init_exit: Option<i64>,
}

impl BootSession {
    /// Seed rootfs tar into a fresh kernel, verify Alpine layout,
    /// spawn init (pid 1). Fails before any guest code runs if the
    /// rootfs is incomplete — named missing pieces, no half-boot.
    pub fn start(tar: &[u8], mode: InterceptMode) -> Result<Self, BootError> {
        let mut kernel = Kernel::new();
        let seed = seed_from_tar(&mut kernel.vfs, tar).map_err(BootError::Seed)?;
        alpine_boot_check(&kernel.vfs).map_err(BootError::Missing)?;
        // Synthetic /dev + /proc mount points guest init expects.
        kernel.vfs.mkdir_p("/dev");
        kernel.vfs.mkdir_p("/proc");
        kernel.vfs.mkdir_p("/sys");
        kernel.vfs.mkdir_p("/tmp");
        let init_pid = 1; // Kernel::new spawns init as pid 1
        Ok(Self {
            kernel,
            supervisor: Supervisor::new(mode),
            init_pid,
            seed,
            init_exit: None,
        })
    }

    /// One trapped syscall from the guest through the supervisor.
    pub fn handle<M: GuestMemory>(
        &mut self,
        notif: &SeccompNotif,
        mem: &mut M,
    ) -> SeccompNotifResp {
        let resp = self
            .supervisor
            .handle(&mut self.kernel, self.init_pid, notif, mem);
        if matches!(
            notif.data.nr as u64,
            crate::syscall::SYS_EXIT | crate::syscall::SYS_EXIT_GROUP
        ) {
            self.init_exit = Some(notif.data.args[0] as i64);
        }
        resp
    }

    pub fn marker_seen(&self) -> bool {
        self.kernel.console.output_str().contains(BOOT_MARKER)
    }

    pub fn report(&self) -> BootReport {
        BootReport {
            seed: self.seed.clone(),
            init_pid: self.init_pid,
            trapped: self.supervisor.trapped,
            continued: self.supervisor.continued,
            marker_seen: self.marker_seen(),
            init_exit: self.init_exit,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::MockMemory;
    use crate::rootfs::make_tar;
    use crate::supervisor::{SeccompData, AUDIT_ARCH_AARCH64};

    fn alpine_tar() -> Vec<u8> {
        make_tar(&[
            ("bin/", b'5', b"", ""),
            ("bin/busybox", b'0', b"\x7fELF-fake", ""),
            ("bin/sh", b'2', b"", "busybox"),
            ("etc/os-release", b'0', b"ID=alpine\n", ""),
            ("lib/ld-musl-aarch64.so.1", b'2', b"", "libc.musl-aarch64.so.1"),
        ])
    }

    fn notif(nr: i32, args: [u64; 6]) -> SeccompNotif {
        SeccompNotif {
            id: 1,
            pid: 999,
            flags: 0,
            data: SeccompData {
                nr,
                arch: AUDIT_ARCH_AARCH64,
                instruction_pointer: 0,
                args,
            },
        }
    }

    #[test]
    fn scripted_init_reaches_boot_marker() {
        let mut s = BootSession::start(&alpine_tar(), InterceptMode::SeccompNotify).unwrap();
        assert_eq!(s.init_pid, 1);
        let mut mem = MockMemory::new();
        mem.map_range(0x1_0000, 8192);
        // init writes marker to stdout (fd 1)
        let line = format!("{BOOT_MARKER} {KERNEL_RELEASE}\n");
        mem.write(0x1_0000, line.as_bytes()).unwrap();
        let r = s.handle(
            &notif(64, [1, 0x1_0000, line.len() as u64, 0, 0, 0]),
            &mut mem,
        );
        assert_eq!(r.val, line.len() as i64);
        // uname fills guest buffer
        let r = s.handle(&notif(160, [0, 0x1_1000, 390, 0, 0, 0]), &mut mem);
        assert_eq!(r.error, 0);
        // sched_yield continues natively, exit_group(0) ends init
        let r = s.handle(&notif(124, [0; 6]), &mut mem);
        assert_ne!(r.flags, 0);
        s.handle(&notif(94, [0; 6]), &mut mem);
        let report = s.report();
        assert!(report.marker_seen);
        assert_eq!(report.init_exit, Some(0));
        assert_eq!(report.continued, 1);
        assert!(report.trapped >= 3);
        assert_eq!(report.seed.files, 2);
    }

    #[test]
    fn incomplete_rootfs_refuses_boot() {
        let tar = make_tar(&[("etc/hostname", b'0', b"x\n", "")]);
        match BootSession::start(&tar, InterceptMode::PtraceSysemu) {
            Err(BootError::Missing(m)) => assert_eq!(m.len(), 2), // os-release pre-seeded by Kernel::new
            _ => panic!("expected Missing"),
        }
    }
}
