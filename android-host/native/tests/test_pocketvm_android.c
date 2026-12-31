#include "pocketvm_android.h"
#include <assert.h>
#include <string.h>
#include <stdio.h>
int main(void) {
  pvm_android_config cfg = {"/data/app/x/lib/arm64", "/data/data/x/files",
                            "alpine.ext4", 512};
  char buf[2048]; size_t off[12];
  int argc = pvm_android_build_argv(&cfg, buf, sizeof buf, off, 12);
  assert(argc == 9);
  assert(strcmp(buf + off[0], "/data/app/x/lib/arm64/libvmlinux.so") == 0);
  assert(strcmp(buf + off[1], "mem=512M") == 0);
  assert(strstr(buf + off[2], "ubd0=/data/data/x/files/alpine.ext4"));
  assert(strstr(buf + off[8], "stub_exe=/data/app/x/lib/arm64/libstub.so"));
  cfg.mem_mb = 64; assert(pvm_android_build_argv(&cfg, buf, sizeof buf, off, 12) == -1);
  cfg.mem_mb = 512; cfg.rootfs_name = "../evil";
  assert(pvm_android_build_argv(&cfg, buf, sizeof buf, off, 12) == -1);
  printf("ok %s argc=%d\n", pvm_android_version(), argc);
  return 0;
}
