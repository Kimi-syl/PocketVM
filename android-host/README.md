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

Next: drop in static-bionic arm64 UML kernel+stub (16KB-page aligned),
copy rootfs asset to filesDir, foreground service execs argv from
`pvm_android_build_argv()`, bridge console, gate on boot marker string.

Build host test: `cmake -S native -B build && cmake --build build && ctest --test-dir build`
APK build needs Android SDK/Gradle (not verified in this slice).
