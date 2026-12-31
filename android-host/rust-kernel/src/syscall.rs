//! AArch64 Linux syscall numbers (asm-generic/unistd.h) and dispatch types.
//! Guest processes are native arm64; the host intercepts their syscalls
//! (seccomp user-notification where available, ptrace fallback) and answers
//! them from this table instead of letting them reach Android's kernel
//! with host paths/permissions.

pub const SYS_IOCTL: u64 = 29;
pub const SYS_OPENAT: u64 = 56;
pub const SYS_CLOSE: u64 = 57;
pub const SYS_LSEEK: u64 = 62;
pub const SYS_READ: u64 = 63;
pub const SYS_WRITE: u64 = 64;
pub const SYS_WRITEV: u64 = 66;
pub const SYS_EXIT: u64 = 93;
pub const SYS_EXIT_GROUP: u64 = 94;
pub const SYS_SET_TID_ADDRESS: u64 = 96;
pub const SYS_FUTEX: u64 = 98;
pub const SYS_CLOCK_GETTIME: u64 = 113;
pub const SYS_GETPID: u64 = 172;
pub const SYS_GETUID: u64 = 174;
pub const SYS_GETEUID: u64 = 175;
pub const SYS_GETGID: u64 = 176;
pub const SYS_GETEGID: u64 = 177;
pub const SYS_BRK: u64 = 214;
pub const SYS_MUNMAP: u64 = 215;
pub const SYS_MMAP: u64 = 222;
pub const SYS_MPROTECT: u64 = 226;
pub const SYS_UNAME: u64 = 160;
pub const SYS_GETRANDOM: u64 = 278;
// tranche 2
pub const SYS_EPOLL_CREATE1: u64 = 20;
pub const SYS_EPOLL_CTL: u64 = 21;
pub const SYS_EPOLL_PWAIT: u64 = 22;
pub const SYS_PPOLL: u64 = 73;
pub const SYS_POLL: u64 = 73; // asm-generic has ppoll only; poll alias
pub const SYS_RT_SIGACTION: u64 = 134;
pub const SYS_RT_SIGPROCMASK: u64 = 135;
pub const SYS_CLONE: u64 = 220;
pub const SYS_FORK: u64 = 1079; // not asm-generic; busybox uses clone
pub const SYS_WAIT4: u64 = 260;
pub const SYS_SCHED_YIELD: u64 = 124;
pub const SYS_GETCPU: u64 = 168;
pub const TCGETS: u64 = 0x5401;
pub const TIOCGWINSZ: u64 = 0x5413;
pub const EPOLL_CTL_ADD: u64 = 1;
pub const EPOLL_CTL_DEL: u64 = 2;
pub const FUTEX_WAIT: u64 = 0;
pub const FUTEX_WAKE: u64 = 1;
pub const WNOHANG: u64 = 1;

pub const AT_FDCWD: i64 = -100;

// Errnos returned to guest as negative values, Linux convention.
pub const EPERM: i64 = -1;
pub const ENOENT: i64 = -2;
pub const EBADF: i64 = -9;
pub const EFAULT: i64 = -14;
pub const EINVAL: i64 = -22;
pub const ENOSYS: i64 = -38;
pub const EAGAIN: i64 = -11;
pub const ENOMEM: i64 = -12;
pub const ECHILD: i64 = -10;
pub const ENOTTY: i64 = -25;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Syscall {
    pub nr: u64,
    pub args: [u64; 6],
}

impl Syscall {
    pub fn new(nr: u64, args: [u64; 6]) -> Self {
        Self { nr, args }
    }
    pub fn name(&self) -> &'static str {
        match self.nr {
            SYS_IOCTL => "ioctl",
            SYS_OPENAT => "openat",
            SYS_CLOSE => "close",
            SYS_LSEEK => "lseek",
            SYS_READ => "read",
            SYS_WRITE => "write",
            SYS_WRITEV => "writev",
            SYS_EXIT => "exit",
            SYS_EXIT_GROUP => "exit_group",
            SYS_SET_TID_ADDRESS => "set_tid_address",
            SYS_FUTEX => "futex",
            SYS_CLOCK_GETTIME => "clock_gettime",
            SYS_GETPID => "getpid",
            SYS_GETUID => "getuid",
            SYS_GETEUID => "geteuid",
            SYS_GETGID => "getgid",
            SYS_GETEGID => "getegid",
            SYS_BRK => "brk",
            SYS_MUNMAP => "munmap",
            SYS_MMAP => "mmap",
            SYS_MPROTECT => "mprotect",
            SYS_UNAME => "uname",
            SYS_GETRANDOM => "getrandom",
            SYS_EPOLL_CREATE1 => "epoll_create1",
            SYS_EPOLL_CTL => "epoll_ctl",
            SYS_EPOLL_PWAIT => "epoll_pwait",
            SYS_PPOLL => "ppoll",
            SYS_RT_SIGACTION => "rt_sigaction",
            SYS_RT_SIGPROCMASK => "rt_sigprocmask",
            SYS_CLONE => "clone",
            SYS_WAIT4 => "wait4",
            SYS_SCHED_YIELD => "sched_yield",
            SYS_GETCPU => "getcpu",
            _ => "unknown",
        }
    }
}
