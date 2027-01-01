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
    Waiting, // futex/poll wait; woken by FUTEX_WAKE / fd ready
    Exited(i32),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Mapping {
    pub addr: u64,
    pub len: u64,
    pub prot: u64,
}

#[derive(Debug)]
pub struct Process {
    pub pid: i32,
    pub ppid: i32,
    pub state: ProcState,
    pub fds: FdTable,
    pub brk: u64,
    pub cwd: String,
    pub mappings: Vec<Mapping>,
    pub next_mmap: u64,
    pub sigactions: BTreeMap<u64, u64>,
    pub sigmask: u64,
}

#[derive(Debug)]
pub struct Kernel {
    pub vfs: Vfs,
    pub console: Console,
    procs: BTreeMap<i32, Process>,
    next_pid: i32,
    pub hostname: String,
    futex_waiters: BTreeMap<u64, Vec<i32>>,
    epolls: BTreeMap<i32, Vec<i32>>,
    next_epoll_fd: i32,
    /// Guest clock (ns since boot); host sets from Android monotonic.
    pub clock_ns: u64,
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
            futex_waiters: BTreeMap::new(),
            epolls: BTreeMap::new(),
            next_epoll_fd: 100,
            clock_ns: 0,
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
                mappings: Vec::new(),
                next_mmap: 0x4000_0000,
                sigactions: BTreeMap::new(),
                sigmask: 0,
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

            SYS_MMAP => {
                let len = call.args[1];
                if len == 0 { return EINVAL; }
                let aligned = len.div_ceil(4096) * 4096;
                let proc = self.procs.get_mut(&pid).unwrap();
                let addr = if call.args[0] != 0 && call.args[3] & 0x10 != 0 {
                    call.args[0] & !0xfff // MAP_FIXED
                } else {
                    let a = proc.next_mmap;
                    proc.next_mmap += aligned;
                    a
                };
                proc.mappings.push(Mapping { addr, len: aligned, prot: call.args[2] });
                addr as i64
            }
            SYS_MUNMAP => {
                let (addr, len) = (call.args[0], call.args[1]);
                let proc = self.procs.get_mut(&pid).unwrap();
                let before = proc.mappings.len();
                proc.mappings.retain(|m| m.addr + m.len <= addr || m.addr >= addr + len);
                if proc.mappings.len() == before { ENOMEM } else { 0 }
            }
            SYS_MPROTECT => {
                let (addr, len, prot) = (call.args[0], call.args[1], call.args[2]);
                let proc = self.procs.get_mut(&pid).unwrap();
                let mut hit = false;
                for m in proc.mappings.iter_mut() {
                    if m.addr < addr + len && addr < m.addr + m.len {
                        m.prot = prot;
                        hit = true;
                    }
                }
                if hit { 0 } else { ENOMEM }
            }
            SYS_FUTEX => {
                let (uaddr, op, val) = (call.args[0], call.args[1] & 0x7f, call.args[2]);
                match op {
                    FUTEX_WAIT => {
                        // buf carries current *uaddr (supervisor copied it)
                        let cur = if buf.len() >= 4 {
                            u32::from_le_bytes(buf[..4].try_into().unwrap()) as u64
                        } else { val };
                        if cur != val {
                            EAGAIN
                        } else {
                            self.futex_waiters.entry(uaddr).or_default().push(pid);
                            self.procs.get_mut(&pid).unwrap().state = ProcState::Waiting;
                            0
                        }
                    }
                    FUTEX_WAKE => {
                        let want = val as usize;
                        let waiters = self.futex_waiters.entry(uaddr).or_default();
                        let n = want.min(waiters.len());
                        let woken: Vec<i32> = waiters.drain(..n).collect();
                        for w in &woken {
                            if let Some(p) = self.procs.get_mut(w) {
                                if p.state == ProcState::Waiting { p.state = ProcState::Running; }
                            }
                        }
                        n as i64
                    }
                    _ => ENOSYS,
                }
            }
            SYS_CLONE | SYS_FORK => {
                // flags in args[0]; CLONE_VM etc. recorded by supervisor.
                // Child inherits cwd/fds count via fresh table (slice 2:
                // fd sharing semantics land with supervisor fork).
                let cwd = self.procs[&pid].cwd.clone();
                let child = self.spawn(pid);
                self.procs.get_mut(&child).unwrap().cwd = cwd;
                child as i64
            }
            SYS_WAIT4 => {
                let want_pid = call.args[0] as i32;
                let options = call.args[2];
                let found = self.procs.values()
                    .find(|p| p.ppid == pid
                        && (want_pid <= 0 || p.pid == want_pid)
                        && matches!(p.state, ProcState::Exited(_)))
                    .map(|p| (p.pid, if let ProcState::Exited(c) = p.state { c } else { 0 }));
                match found {
                    Some((child, code)) => {
                        if buf.len() >= 4 {
                            buf[..4].copy_from_slice(&((code & 0xff) << 8).to_le_bytes());
                        }
                        self.procs.remove(&child);
                        child as i64
                    }
                    None => {
                        let has_child = self.procs.values().any(|p| p.ppid == pid);
                        if !has_child { ECHILD }
                        else if options & WNOHANG != 0 { 0 }
                        else {
                            self.procs.get_mut(&pid).unwrap().state = ProcState::Waiting;
                            0
                        }
                    }
                }
            }
            SYS_RT_SIGACTION => {
                let signum = call.args[0];
                if signum == 0 || signum > 64 { return EINVAL; }
                let proc = self.procs.get_mut(&pid).unwrap();
                let old = proc.sigactions.get(&signum).copied().unwrap_or(0);
                if buf.len() >= 8 {
                    buf[..8].copy_from_slice(&old.to_le_bytes());
                }
                // args[1] = new handler addr (0 = query only in slice 2 model)
                if call.args[1] != 0 {
                    proc.sigactions.insert(signum, call.args[1]);
                }
                0
            }
            SYS_RT_SIGPROCMASK => {
                let proc = self.procs.get_mut(&pid).unwrap();
                if buf.len() >= 8 {
                    buf[..8].copy_from_slice(&proc.sigmask.to_le_bytes());
                }
                proc.sigmask = call.args[1];
                0
            }
            SYS_IOCTL => {
                let fd = call.args[0] as i32;
                match call.args[1] {
                    TCGETS if (0..=2).contains(&fd) => {
                        // struct termios (kernel): 4x tcflag_t + c_line + c_cc[19]
                        if buf.len() < 36 { return EFAULT; }
                        buf[..36].fill(0);
                        // c_iflag/c_oflag/c_cflag/c_lflag sane defaults
                        buf[0..4].copy_from_slice(&0x500u32.to_le_bytes());
                        buf[8..12].copy_from_slice(&0xbfu32.to_le_bytes());
                        buf[12..16].copy_from_slice(&0x8a3bu32.to_le_bytes());
                        0
                    }
                    TIOCGWINSZ if (0..=2).contains(&fd) => {
                        if buf.len() < 8 { return EFAULT; }
                        buf[0..2].copy_from_slice(&24u16.to_le_bytes()); // rows
                        buf[2..4].copy_from_slice(&80u16.to_le_bytes()); // cols
                        buf[4..8].fill(0);
                        0
                    }
                    _ if (0..=2).contains(&fd) => ENOTTY,
                    _ => EBADF,
                }
            }
            SYS_CLOCK_GETTIME => {
                if buf.len() < 16 { return EFAULT; }
                let sec = (self.clock_ns / 1_000_000_000) as i64;
                let nsec = (self.clock_ns % 1_000_000_000) as i64;
                buf[0..8].copy_from_slice(&sec.to_le_bytes());
                buf[8..16].copy_from_slice(&nsec.to_le_bytes());
                0
            }
            SYS_PPOLL => {
                // buf = struct pollfd[nfds] {i32 fd, i16 events, i16 revents}
                let nfds = call.args[1] as usize;
                if buf.len() < nfds * 8 { return EFAULT; }
                let mut ready = 0i64;
                for i in 0..nfds {
                    let fd = i32::from_le_bytes(buf[i*8..i*8+4].try_into().unwrap());
                    let events = i16::from_le_bytes(buf[i*8+4..i*8+6].try_into().unwrap());
                    let mut revents: i16 = 0;
                    if fd == 0 && events & 0x1 != 0 && self.console.input_len() > 0 {
                        revents |= 0x1; // POLLIN
                    }
                    if (fd == 1 || fd == 2) && events & 0x4 != 0 {
                        revents |= 0x4; // POLLOUT always ready
                    }
                    if revents != 0 { ready += 1; }
                    buf[i*8+6..i*8+8].copy_from_slice(&revents.to_le_bytes());
                }
                ready
            }
            SYS_EPOLL_CREATE1 => {
                let fd = self.next_epoll_fd;
                self.next_epoll_fd += 1;
                self.epolls.insert(fd, Vec::new());
                fd as i64
            }
            SYS_EPOLL_CTL => {
                let (epfd, op, fd) = (call.args[0] as i32, call.args[1], call.args[2] as i32);
                match self.epolls.get_mut(&epfd) {
                    None => EBADF,
                    Some(list) => {
                        match op {
                            EPOLL_CTL_ADD => { if !list.contains(&fd) { list.push(fd); } 0 }
                            EPOLL_CTL_DEL => { list.retain(|&f| f != fd); 0 }
                            _ => 0, // MOD
                        }
                    }
                }
            }
            SYS_EPOLL_PWAIT => {
                let epfd = call.args[0] as i32;
                let Some(list) = self.epolls.get(&epfd).cloned() else { return EBADF };
                // buf = struct epoll_event[] {u32 events, u64 data} packed 12B
                let max = call.args[2] as usize;
                let mut n = 0usize;
                for fd in list {
                    let ready = (fd == 0 && self.console.input_len() > 0) || fd == 1 || fd == 2;
                    if ready && n < max && buf.len() >= (n + 1) * 12 {
                        let ev: u32 = if fd == 0 { 0x1 } else { 0x4 };
                        buf[n*12..n*12+4].copy_from_slice(&ev.to_le_bytes());
                        buf[n*12+4..n*12+12].copy_from_slice(&(fd as u64).to_le_bytes());
                        n += 1;
                    }
                }
                n as i64
            }
            SYS_SCHED_YIELD | SYS_GETCPU => 0,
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

    #[test]
    fn tranche2_mmap_futex_clone_wait_clock() {
        let mut k = Kernel::new();
        k.clock_ns = 1_500_000_000;
        let mut buf = vec![0u8; 64];
        let addr = k.dispatch(1, Syscall::new(SYS_MMAP, [0, 8192, 3, 0x22, u64::MAX, 0]), &mut buf, None);
        assert_eq!(addr, 0x4000_0000);
        assert_eq!(k.dispatch(1, Syscall::new(SYS_MPROTECT, [addr as u64, 4096, 1, 0, 0, 0]), &mut buf, None), 0);
        assert_eq!(k.dispatch(1, Syscall::new(SYS_MUNMAP, [addr as u64, 8192, 0, 0, 0, 0]), &mut buf, None), 0);
        assert_eq!(k.dispatch(1, Syscall::new(SYS_MUNMAP, [addr as u64, 8192, 0, 0, 0, 0]), &mut buf, None), ENOMEM);

        // clock_gettime
        assert_eq!(k.dispatch(1, Syscall::new(SYS_CLOCK_GETTIME, [1, 0, 16, 0, 0, 0]), &mut buf, None), 0);
        assert_eq!(i64::from_le_bytes(buf[0..8].try_into().unwrap()), 1);
        assert_eq!(i64::from_le_bytes(buf[8..16].try_into().unwrap()), 500_000_000);

        // clone + exit + wait4
        let child = k.dispatch(1, Syscall::new(SYS_CLONE, [17, 0, 0, 0, 0, 0]), &mut buf, None);
        assert!(child > 1);
        k.dispatch(child as i32, Syscall::new(SYS_EXIT_GROUP, [3, 0, 0, 0, 0, 0]), &mut buf, None);
        let waited = k.dispatch(1, Syscall::new(SYS_WAIT4, [u64::MAX, 0, 0, 0, 0, 0]), &mut buf, None);
        assert_eq!(waited, child);
        assert_eq!(i32::from_le_bytes(buf[0..4].try_into().unwrap()), 3 << 8);
        assert_eq!(k.dispatch(1, Syscall::new(SYS_WAIT4, [u64::MAX, 0, 0, 0, 0, 0]), &mut buf, None), ECHILD);

        // futex wait/wake
        let child2 = k.dispatch(1, Syscall::new(SYS_CLONE, [17, 0, 0, 0, 0, 0]), &mut buf, None) as i32;
        let mut fbuf = 5u32.to_le_bytes().to_vec();
        assert_eq!(k.dispatch(child2, Syscall::new(SYS_FUTEX, [0x5000, FUTEX_WAIT, 5, 0, 0, 0]), &mut fbuf, None), 0);
        assert_eq!(k.process(child2).unwrap().state, ProcState::Waiting);
        assert_eq!(k.dispatch(1, Syscall::new(SYS_FUTEX, [0x5000, FUTEX_WAKE, 1, 0, 0, 0]), &mut buf, None), 1);
        assert_eq!(k.process(child2).unwrap().state, ProcState::Running);
        // value mismatch -> EAGAIN, no wait
        assert_eq!(k.dispatch(child2, Syscall::new(SYS_FUTEX, [0x5000, FUTEX_WAIT, 9, 0, 0, 0]), &mut fbuf, None), EAGAIN);
    }

    #[test]
    fn tranche2_ioctl_poll_epoll_sigaction() {
        let mut k = Kernel::new();
        let mut buf = vec![0u8; 128];
        assert_eq!(k.dispatch(1, Syscall::new(SYS_IOCTL, [0, TCGETS, 36, 0, 0, 0]), &mut buf, None), 0);
        assert_eq!(k.dispatch(1, Syscall::new(SYS_IOCTL, [1, TIOCGWINSZ, 8, 0, 0, 0]), &mut buf, None), 0);
        assert_eq!(u16::from_le_bytes(buf[2..4].try_into().unwrap()), 80);
        assert_eq!(k.dispatch(1, Syscall::new(SYS_IOCTL, [9, TCGETS, 36, 0, 0, 0]), &mut buf, None), EBADF);

        // poll stdout writable
        buf[0..4].copy_from_slice(&1i32.to_le_bytes());
        buf[4..6].copy_from_slice(&0x4i16.to_le_bytes());
        assert_eq!(k.dispatch(1, Syscall::new(SYS_PPOLL, [0, 1, 0, 0, 0, 0]), &mut buf, None), 1);
        assert_eq!(i16::from_le_bytes(buf[6..8].try_into().unwrap()), 0x4);

        // epoll
        let ep = k.dispatch(1, Syscall::new(SYS_EPOLL_CREATE1, [0; 6]), &mut buf, None);
        assert!(ep >= 100);
        assert_eq!(k.dispatch(1, Syscall::new(SYS_EPOLL_CTL, [ep as u64, EPOLL_CTL_ADD, 1, 0, 0, 0]), &mut buf, None), 0);
        assert_eq!(k.dispatch(1, Syscall::new(SYS_EPOLL_PWAIT, [ep as u64, 0, 4, 0, 0, 0]), &mut buf, None), 1);

        // sigaction store/query
        assert_eq!(k.dispatch(1, Syscall::new(SYS_RT_SIGACTION, [2, 0x1234, 0, 0, 0, 0]), &mut buf, None), 0);
        assert_eq!(k.dispatch(1, Syscall::new(SYS_RT_SIGACTION, [2, 0, 0, 0, 0, 0]), &mut buf, None), 0);
        assert_eq!(u64::from_le_bytes(buf[0..8].try_into().unwrap()), 0x1234);
    }
}
