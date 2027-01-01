//! PocketVM Android Rust userspace kernel/host — slice 3.
//!
//! Architecture (see ../ARCHITECTURE.md): guest = native arm64 processes
//! forked from the Android host process, syscalls intercepted
//! (seccomp-notify preferred, ptrace fallback) and answered by this crate.
//! No external UML kernel, no low-star kernel repo dependency.
//! Slice 1 is the compile-tested core: syscall dispatch, VFS, console,
//! ELF loader plan, Android launch plan. It does NOT boot Alpine yet.

pub mod android;
pub mod boot;
pub mod console;
pub mod guest;
pub mod kernel;
pub mod memory;
pub mod rootfs;
pub mod supervisor;
pub mod syscall;
pub mod vfs;

pub const VERSION: &str = "0.4.0-rust-kernel-boot-wired";

use std::ffi::{c_char, CString};
use std::sync::OnceLock;

fn version_cstring() -> &'static CString {
    static V: OnceLock<CString> = OnceLock::new();
    V.get_or_init(|| CString::new(VERSION).unwrap())
}

/// C ABI for the Android JNI/native layer.
#[no_mangle]
pub extern "C" fn pocketvm_kernel_version() -> *const c_char {
    version_cstring().as_ptr()
}

#[no_mangle]
pub extern "C" fn pocketvm_kernel_abi_version() -> u32 {
    1
}

/// Create a kernel instance; returns opaque pointer or null.
/// # Safety: caller must pass the pointer to pocketvm_kernel_destroy once.
#[no_mangle]
pub extern "C" fn pocketvm_kernel_create() -> *mut kernel::Kernel {
    Box::into_raw(Box::new(kernel::Kernel::new()))
}

/// # Safety: ptr must come from pocketvm_kernel_create, used once.
#[no_mangle]
pub unsafe extern "C" fn pocketvm_kernel_destroy(ptr: *mut kernel::Kernel) {
    if !ptr.is_null() {
        drop(Box::from_raw(ptr));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn c_abi_create_destroy_null_safe() {
        assert_eq!(pocketvm_kernel_abi_version(), 1);
        let k = pocketvm_kernel_create();
        assert!(!k.is_null());
        unsafe {
            assert_eq!((*k).hostname, "pocketvm");
            pocketvm_kernel_destroy(k);
            pocketvm_kernel_destroy(std::ptr::null_mut());
        }
    }
}

// --- JNI bridge (zero deps): Java_dev_kimi_pocketvm_MainActivity_nativeBoot
// JNIEnv is a pointer to the JNINativeInterface table; NewStringUTF is
// slot 167 in that table (stable JNI ABI). Returns a Java String with
// the boot log, or the visible error log on failure — never fake OK.
type JNIEnv = *mut *const usize;
type JObject = *mut std::ffi::c_void;
type JString = *mut std::ffi::c_void;
#[no_mangle]
pub unsafe extern "C" fn Java_dev_kimi_pocketvm_MainActivity_nativeBoot(
    env: JNIEnv,
    _this: JObject,
) -> JString {
    let text = match boot::run_synthetic_boot() {
        Ok(log) => log,
        Err(log) => log,
    };
    let c = CString::new(text).unwrap_or_else(|_| CString::new("BOOT FAILED: log encoding").unwrap());
    if env.is_null() || (*env).is_null() {
        return std::ptr::null_mut();
    }
    let table = *env;
    let new_string_utf: unsafe extern "C" fn(JNIEnv, *const c_char) -> JString =
        std::mem::transmute(*table.add(167));
    new_string_utf(env, c.as_ptr())
}
