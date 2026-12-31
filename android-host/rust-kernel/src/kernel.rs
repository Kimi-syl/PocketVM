//! The Rust userspace kernel core: process table + syscall dispatch.
//! Memory buffers are passed explicitly in slice 1 (host tests); the
//! Android supervisor slice will copy to/from guest memory via
//! process_vm_readv/writev (ptrace) or seccomp-notify + pidfd_getfd.

use crate::console::Console;
use crate::syscall::*;
use crate::vfs::{normalize, FdTable, Vfs};
use std::collections::BTreeMap;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProcState {
    Running,
    Exited(i32),
}

#[derive(Debug)]
pub struct Process {
    pub pid: i32,
    pub ppid: i32,
    pub state: ProcState,
    pub fds: FdTable,
    pub brk: u64,
    pub cwd: String,
}

#[derive(Debug)]
pub struct Kernel {
    pub vfs: Vfs,
    pub console: Console,
    procs: BTreeMap<i32, Process>,
    next_pid: i32,
    pub hostname: String,
}

impl Default for Kernel {
    fn default() -> Self {
        Self::new()
    }
}

impl Kernel {
    pub fn new() -> Self {
        let mut k = Self {
            vfs: Vfs::new(),
            console: Console::default(),
            procs: BTreeMap::new(),
            next_pid: 1,
            hostname: "pocketvm".into(),
        };
        k.vfs.write_file("/etc/hostname", b"pocketvm\n".to_vec());
        k.vfs.write_file(
            "/etc/os-release",
            b"NAME=\"PocketVM Alpine\"\nID=alpine\n".to_vec(),
        );
        k.spawn(0); // init, pid 1
        k
    }

    pub fn spawn(&mut self, ppid: i32) -> i32 {
        let pid = self.next_pid;
        self.next_pid += 1;
        self.procs.insert(
            pid,
            Process {
                pid,
                ppid,
                state: ProcState::Running,
                fds: FdTable::new(),
                brk: 0x1000_0000,
                cwd: "/".into(),
            },
        );
        pid
    }

    pub fn process(&self, pid: i32) -> Option<&Process> {
        self.procs.get(&pid)
    }

    /// Dispatch one intercepted syscall. `buf` is guest memory for
    /// read/write-style calls (already copied by the supervisor);
    /// `path` is the decoded path argument for openat.
    /// Returns Linux-style value (negative = -errno).
    pub fn dispatch(&mut self, pid: i32, call: Syscall, buf: &mut [u8], path: Option<&str>) -> i64 {
        if !self.procs.contains_key(&pid) {
            return EINVAL;
        }
        match call.nr {
            SYS_GETPID => pid as i64,
            SYS_GETUID | SYS_GETEUID | SYS_GETGID | SYS_GETEGID => 0, // guest root
            SYS_SET_TID_ADDRESS => pid as i64,
            SYS_WRITE | SYS_WRITEV => {
                let fd = call.args[0] as i32;
                if fd == 1 || fd == 2 {
                    self.console.write(buf) as i64
                } else {
                    EBADF
                }
            }
            SYS_READ => {
                let fd = call.args[0] as i32;
                let want = (call.args[2] as usize).min(buf.len());
                if fd == 0 {
                    let data = self.console.read_input(want);
                    buf[..data.len()].copy_from_slice(&data);
                    data.len() as i64
                } else {
                    let Some(proc) = self.procs.get_mut(&pid) else {
                        return EINVAL;
                    };
                    let Some(open) = proc.fds.get_mut(fd) else {
                        return EBADF;
                    };
                    let path = open.path.clone();
                    let pos = open.pos;
                    let Some(data) = self.vfs.read_file(&path) else {
                        return ENOENT;
                    };
                    if pos >= data.len() {
                        return 0;
                    }
                    let n = want.min(data.len() - pos);
                    buf[..n].copy_from_slice(&data[pos..pos + n]);
                    if let Some(open) = self.procs.get_mut(&pid).and_then(|p| p.fds.get_mut(fd)) {
                        open.pos += n;
                    }
                    n as i64
                }
            }
            SYS_OPENAT => {
                let Some(raw) = path else { return EFAULT };
                let resolved = if raw.starts_with('/') {
                    normalize(raw)
                } else {
                    let cwd = self.procs[&pid].cwd.clone();
                    normalize(&format!("{cwd}/{raw}"))
                };
                let Some(resolved) = resolved else {
                    return ENOENT;
                };
                if !self.vfs.exists(&resolved) {
                    return ENOENT;
                }
                self.procs.get_mut(&pid).unwrap().fds.open(resolved) as i64
            }
            SYS_CLOSE => {
                let fd = call.args[0] as i32;
                if (0..=2).contains(&fd) {
                    0
                } else if self.procs.get_mut(&pid).unwrap().fds.close(fd) {
                    0
                } else {
                    EBADF
                }
            }
            SYS_BRK => {
                let proc = self.procs.get_mut(&pid).unwrap();
                if call.args[0] != 0 && call.args[0] >= proc.brk {
                    proc.brk = call.args[0];
                }
                proc.brk as i64
            }
            SYS_UNAME => {
                // struct utsname: 6 fields x 65 bytes
                let fields = [
                    "Linux",
                    self.hostname.as_str(),
                    "6.18.0-pocketvm-rust",
                    "#1 PocketVM Rust userspace kernel",
                    "aarch64",
                    "(none)",
                ];
                let mut off = 0;
                for f in fields {
                    if off + 65 > buf.len() {
                        return EFAULT;
                    }
                    buf[off..off + 65].fill(0);
                    let bytes = f.as_bytes();
                    let n = bytes.len().min(64);
                    buf[off..off + n].copy_from_slice(&bytes[..n]);
                    off += 65;
                }
                0
            }
            SYS_GETRANDOM => {
                // Deterministic xorshift in slice 1; supervisor slice must
                // seed from Android getrandom. Not for guest crypto yet.
                let mut x: u64 = 0x9e37_79b9_7f4a_7c15 ^ pid as u64;
                for b in buf.iter_mut() {
                    x ^= x << 13;
                    x ^= x >> 7;
                    x ^= x << 17;
                    *b = x as u8;
                }
                buf.len() as i64
            }
            SYS_EXIT | SYS_EXIT_GROUP => {
                let code = call.args[0] as i32;
                self.procs.get_mut(&pid).unwrap().state = ProcState::Exited(code);
                code as i64
            }
            _ => ENOSYS,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn init_writes_console_and_uname() {
        let mut k = Kernel::new();
        let mut buf = b"hello pocketvm\n".to_vec();
        let n = k.dispatch(
            1,
            Syscall::new(SYS_WRITE, [1, 0, 15, 0, 0, 0]),
            &mut buf,
            None,
        );
        assert_eq!(n, 15);
        assert_eq!(k.console.output_str(), "hello pocketvm\n");

        let mut uts = vec![0u8; 65 * 6];
        assert_eq!(
            k.dispatch(1, Syscall::new(SYS_UNAME, [0; 6]), &mut uts, None),
            0
        );
        assert_eq!(&uts[0..5], b"Linux");
        assert_eq!(&uts[65 * 4..65 * 4 + 7], b"aarch64");
    }

    #[test]
    fn open_read_close_hostname() {
        let mut k = Kernel::new();
        let fd = k.dispatch(
            1,
            Syscall::new(SYS_OPENAT, [AT_FDCWD as u64, 0, 0, 0, 0, 0]),
            &mut [],
            Some("/etc/hostname"),
        );
        assert_eq!(fd, 3);
        let mut buf = vec![0u8; 32];
        let n = k.dispatch(
            1,
            Syscall::new(SYS_READ, [fd as u64, 0, 32, 0, 0, 0]),
            &mut buf,
            None,
        );
        assert_eq!(&buf[..n as usize], b"pocketvm\n");
        assert_eq!(
            k.dispatch(
                1,
                Syscall::new(SYS_CLOSE, [fd as u64, 0, 0, 0, 0, 0]),
                &mut [],
                None
            ),
            0
        );
        assert_eq!(
            k.dispatch(
                1,
                Syscall::new(SYS_READ, [fd as u64, 0, 1, 0, 0, 0]),
                &mut buf,
                None
            ),
            EBADF
        );
    }

    #[test]
    fn unknown_syscall_enosys_and_exit() {
        let mut k = Kernel::new();
        assert_eq!(
            k.dispatch(1, Syscall::new(9999, [0; 6]), &mut [], None),
            ENOSYS
        );
        k.dispatch(
            1,
            Syscall::new(SYS_EXIT_GROUP, [42, 0, 0, 0, 0, 0]),
            &mut [],
            None,
        );
        assert_eq!(k.process(1).unwrap().state, ProcState::Exited(42));
    }
}
