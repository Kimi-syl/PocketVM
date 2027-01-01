//! Android launch integration: where things may legally live/exec.
//! Android >=10 W^X: no execve from app data dir. The Rust kernel/host
//! ships as `libpocketvm-kernel.so` in jniLibs/arm64-v8a (extractNativeLibs),
//! guest rootfs is data in filesDir, guest processes are forked from the
//! host process and intercepted before they can touch host resources.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InterceptMode {
    /// seccomp user-notification: fast, needs kernel >=5.0 + zygote filter
    /// not blocking SECCOMP_RET_USER_NOTIF for untrusted_app. Preferred.
    SeccompNotify,
    /// ptrace PTRACE_SYSEMU/PTRACE_SYSCALL: slower, widely available.
    Ptrace,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LaunchPlan {
    pub kernel_exe: String, // nativeLibraryDir/libpocketvm-kernel.so
    pub rootfs_path: String,
    pub mem_mb: u32,
    pub intercept: InterceptMode,
    pub argv: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LaunchError {
    BadNativeLibDir,
    BadFilesDir,
    BadRootfsName,
    BadMemory,
}

pub fn plan_launch(
    native_lib_dir: &str,
    files_dir: &str,
    rootfs_name: &str,
    mem_mb: u32,
    intercept: InterceptMode,
) -> Result<LaunchPlan, LaunchError> {
    if !native_lib_dir.starts_with('/') || native_lib_dir.contains("..") {
        return Err(LaunchError::BadNativeLibDir);
    }
    if !files_dir.starts_with('/') || files_dir.contains("..") {
        return Err(LaunchError::BadFilesDir);
    }
    if rootfs_name.is_empty()
        || rootfs_name.contains('/')
        || rootfs_name.contains("..")
        || !rootfs_name.ends_with(".ext4")
    {
        return Err(LaunchError::BadRootfsName);
    }
    if !(128..=4096).contains(&mem_mb) {
        return Err(LaunchError::BadMemory);
    }
    let kernel_exe = format!("{native_lib_dir}/libpocketvm-kernel.so");
    let rootfs_path = format!("{files_dir}/{rootfs_name}");
    let mode = match intercept {
        InterceptMode::SeccompNotify => "seccomp-notify",
        InterceptMode::Ptrace => "ptrace",
    };
    let argv = vec![
        kernel_exe.clone(),
        format!("mem={mem_mb}M"),
        format!("rootfs={rootfs_path}"),
        format!("intercept={mode}"),
        "console=fd:0,fd:1".to_string(),
        "init=/bin/sh".to_string(),
    ];
    Ok(LaunchPlan {
        kernel_exe,
        rootfs_path,
        mem_mb,
        intercept,
        argv,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_legal_android_argv() {
        let p = plan_launch(
            "/data/app/dev.kimi.pocketvm/lib/arm64",
            "/data/user/0/dev.kimi.pocketvm/files",
            "alpine.ext4",
            1024,
            InterceptMode::SeccompNotify,
        )
        .unwrap();
        assert!(p.kernel_exe.ends_with("/libpocketvm-kernel.so"));
        assert!(p.argv.iter().any(|a| a == "intercept=seccomp-notify"));
    }

    #[test]
    fn rejects_escape_and_bad_mem() {
        assert_eq!(
            plan_launch(
                "/lib/../etc",
                "/files",
                "a.ext4",
                1024,
                InterceptMode::Ptrace
            ),
            Err(LaunchError::BadNativeLibDir)
        );
        assert_eq!(
            plan_launch("/lib", "/files", "../a.ext4", 1024, InterceptMode::Ptrace),
            Err(LaunchError::BadRootfsName)
        );
        assert_eq!(
            plan_launch("/lib", "/files", "a.ext4", 64, InterceptMode::Ptrace),
            Err(LaunchError::BadMemory)
        );
    }
}
