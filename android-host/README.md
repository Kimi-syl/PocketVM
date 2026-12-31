# PocketVM Android host (prototype)

Smallest Android slice: portable native launch-plan library + app skeleton.
Does NOT boot a guest yet: no UML kernel/rootfs binaries are bundled.

Why this shape (stock arm64 Android, no root):
- Android >=10 W^X: no execve() from app data dir. UML kernel + stub must
  ship as `libvmlinux.so`/`libstub.so` in `jniLibs/arm64-v8a/` with
  `extractNativeLibs=true`, exec from `nativeLibraryDir`.
- UML memfd stub is refused under `untrusted_app`; pass
  `stub_exe=<nativeLibraryDir>/libstub.so`.
- Rootfs ext4 image is data in `filesDir` (guest-loaded, never host-exec).
- ptrace/seccomp stacking is allowed; phantom-process killer (~32 child
  processes, Android 12+) is the main practical limit for many guest procs.

Kernel direction changed 2026-12-31: no low-star external UML kernel.
Self-built Rust userspace kernel instead — see ARCHITECTURE.md and
`rust-kernel/` (syscall dispatch, VFS, console, ELF loader plan, Android
launch plan; 11 host tests pass; release .so ~422KB vs 100MB base cap).
Next: seccomp-notify/ptrace supervisor + Alpine rootfs seeding, gate on
boot marker + `uname -a` on device. Guest does NOT boot yet.

Build host test: `cmake -S native -B build && cmake --build build && ctest --test-dir build`
APK build needs Android SDK/Gradle (not verified in this slice).
