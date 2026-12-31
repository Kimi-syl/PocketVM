# PocketVM Android kernel: self-built in Rust

Decision (2026-12-31): do not depend on low-star external UML kernel repos.
Build our own, in Rust, sized against the 100MB base long-term cap
(KimiOS kernel .text is 207KiB; a userspace kernel must stay a small
fraction of the cap, zero-dependency crate, no bundled foreign kernel).

## Options ranked

1. **Rust userspace kernel/host process (chosen).** Guest = native arm64
   processes forked from the Android host app process. Syscalls are
   intercepted (seccomp user-notification preferred, ptrace fallback) and
   answered by our Rust kernel core: VFS, fd table, console, process
   table, uname/brk/mmap bookkeeping. This is the proot/UML idea rebuilt
   as our own code, without proot's path-translation hacks: guest paths
   resolve inside our VFS, guest never sees host filesystem.
   Pros: native-speed compute, no JIT/W^X problem (guest code is native
   arm64, Android already allows executing it from nativeLibraryDir),
   incremental — Alpine busybox needs a few dozen syscalls, not a full
   kernel. Cons: syscall coverage is the long tail (futex, signals,
   clone/fork semantics, epoll, sockets); phantom-process killer caps
   guest process count (~32, Android 12+); per-OEM seccomp variance.
2. **Rust UML port.** Reimplement Linux ARCH=um in Rust. Months of work
   to reach what option 1 gets incrementally, and guest would still need
   a real kernel image + drivers. Rejected for slice 1; revisit only if
   guest needs namespaces/Docker inside.
3. **KimiOS bare-metal kernel reuse.** 207KiB Rust kernel is real, but it
   targets QEMU virt bare metal: no Linux ABI, no Android host drivers,
   no musl/glibc userspace. Wrong layer for running Alpine on a phone.
   Its size discipline and syscall-table style carry over; code does not.

## Slice 1 (this PR): compile-tested core, no boot claim

`rust-kernel/` crate `pocketvm-kernel`, zero dependencies:
- `syscall.rs` AArch64 syscall numbers + errno + dispatch types
- `kernel.rs` process table + dispatch: write/read/openat/close/brk/
  uname/getpid/uid/gid/getrandom/exit, ENOSYS for the rest
- `vfs.rs` in-memory guest VFS + fd table (ext4 rootfs backing = later)
- `console.rs` bounded console ring buffers for terminal bridge
- `guest.rs` ELF64/AArch64 loader plan (segments, PT_INTERP musl ld)
- `android.rs` legal launch plan (libpocketvm-kernel.so in
  nativeLibraryDir, rootfs.ext4 in filesDir, intercept mode)
- C ABI `pocketvm_kernel_*` for JNI/native layer

## Next slice to actually boot Alpine userspace

1. Supervisor: fork guest init from host, install seccomp-notify filter
   (fallback ptrace SYSEMU), copy guest memory with process_vm_readv.
2. Seed VFS from Alpine arm64 rootfs tar (busybox + musl) into filesDir;
   exec `/bin/busybox sh` via loader plan + PT_INTERP.
3. Syscall tranche 2: mmap/munmap/mprotect bookkeeping, futex,
   clone/fork/wait4, rt_sigaction, ioctl(TCGETS/TIOCGWINSZ), poll/epoll
   stubs, clock_gettime, getrandom from Android.
4. Proof gate on Kimi's Note 11 (Snapdragon 680): boot marker,
   `uname -a` shows pocketvm-rust, `echo hi > /tmp/x && cat /tmp/x`,
   clean exit. Then networking (passt-style userspace TCP or slirp in
   Rust) and `apk add`.

Blockers: OEM seccomp-notify availability (test on device, from app
process not run-as), phantom-process killer, 16KB-page devices,
signal delivery semantics, guest threading (clone + futex correctness).
