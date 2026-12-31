#pragma once
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
/* PocketVM Android host prototype: portable launch-plan logic.
   Android >=10 forbids execve() from app data dir (W^X), so the UML
   kernel and stub must ship as lib*.so in jniLibs and exec from
   nativeLibraryDir; the rootfs image is data in filesDir. */
typedef struct {
  const char *native_lib_dir; /* ApplicationInfo.nativeLibraryDir */
  const char *files_dir;      /* Context.getFilesDir() */
  const char *rootfs_name;    /* e.g. "alpine.ext4" inside files_dir */
  int mem_mb;                 /* guest RAM, 128..4096 */
} pvm_android_config;
/* Writes NUL-separated argv into buf, offsets into argv_off (max 12).
   Returns argc, or -1 on invalid config / small buffer. */
int pvm_android_build_argv(const pvm_android_config *cfg, char *buf,
                           size_t buf_len, size_t *argv_off, size_t max_argc);
const char *pvm_android_version(void);
#ifdef __cplusplus
}
#endif
