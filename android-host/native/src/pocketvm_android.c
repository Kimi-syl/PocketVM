#include "pocketvm_android.h"
#include <stdio.h>
#include <string.h>
const char *pvm_android_version(void) { return "0.1.0-prototype"; }
static int put(char *buf, size_t len, size_t *used, size_t *off,
               const char *s) {
  size_t n = strlen(s) + 1;
  if (*used + n > len) return -1;
  *off = *used; memcpy(buf + *used, s, n); *used += n; return 0;
}
int pvm_android_build_argv(const pvm_android_config *cfg, char *buf,
                           size_t buf_len, size_t *argv_off, size_t max_argc) {
  if (!cfg || !buf || !argv_off || max_argc < 9) return -1;
  if (!cfg->native_lib_dir || cfg->native_lib_dir[0] != '/') return -1;
  if (!cfg->files_dir || cfg->files_dir[0] != '/') return -1;
  if (!cfg->rootfs_name || strchr(cfg->rootfs_name, '/')) return -1;
  if (cfg->mem_mb < 128 || cfg->mem_mb > 4096) return -1;
  char tmp[1024]; size_t used = 0; int argc = 0;
#define ADD(s) do { if (put(buf, buf_len, &used, &argv_off[argc], (s))) return -1; argc++; } while (0)
  snprintf(tmp, sizeof tmp, "%s/libvmlinux.so", cfg->native_lib_dir); ADD(tmp);
  snprintf(tmp, sizeof tmp, "mem=%dM", cfg->mem_mb); ADD(tmp);
  snprintf(tmp, sizeof tmp, "ubd0=%s/%s", cfg->files_dir, cfg->rootfs_name); ADD(tmp);
  ADD("root=/dev/ubda"); ADD("rw"); ADD("init=/bin/sh");
  ADD("con0=fd:0,fd:1"); ADD("seccomp=on");
  /* memfd stub is refused under untrusted_app; use jniLibs stub. */
  snprintf(tmp, sizeof tmp, "stub_exe=%s/libstub.so", cfg->native_lib_dir); ADD(tmp);
#undef ADD
  return argc;
}
