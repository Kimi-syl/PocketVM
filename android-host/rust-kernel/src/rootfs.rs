// SPDX-License-Identifier: GPL-2.0-or-later
//! Alpine rootfs seeding into the guest VFS (slice 2).
//!
//! Parses an uncompressed ustar tar (the Android host decompresses
//! alpine-minirootfs-*-aarch64.tar.gz in filesDir, or ships a plain
//! .tar asset) and seeds Vfs nodes: regular files, directories,
//! symlinks. Device nodes / fifos are skipped — guest /dev is ours
//! to synthesize, a tar must not create host devices. Paths are
//! normalized through the VFS escape check; `../` entries are dropped.

use crate::vfs::{normalize, Node, Vfs};

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct SeedReport {
    pub files: usize,
    pub dirs: usize,
    pub symlinks: usize,
    pub skipped: usize,
    pub bytes: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SeedError {
    Truncated,
    BadChecksum,
    BadOctal,
}

fn parse_octal(field: &[u8]) -> Result<u64, SeedError> {
    let s: String = field
        .iter()
        .take_while(|&&b| b != 0 && b != b' ')
        .map(|&b| b as char)
        .collect();
    let s = s.trim();
    if s.is_empty() {
        return Ok(0);
    }
    u64::from_str_radix(s, 8).map_err(|_| SeedError::BadOctal)
}

fn cstr(field: &[u8]) -> String {
    let end = field.iter().position(|&b| b == 0).unwrap_or(field.len());
    String::from_utf8_lossy(&field[..end]).into_owned()
}

/// Seed `vfs` from ustar bytes. Returns counts; malformed tar is an
/// error, individual unsafe entries are skipped and counted.
pub fn seed_from_tar(vfs: &mut Vfs, tar: &[u8]) -> Result<SeedReport, SeedError> {
    let mut report = SeedReport::default();
    let mut off = 0usize;
    loop {
        if off + 512 > tar.len() {
            return if off == tar.len() {
                Ok(report)
            } else {
                Err(SeedError::Truncated)
            };
        }
        let block = &tar[off..off + 512];
        if block.iter().all(|&b| b == 0) {
            break; // end-of-archive
        }
        // checksum: sum of header bytes with chksum field as spaces
        let stored = parse_octal(&block[148..156])?;
        let sum: u64 = block
            .iter()
            .enumerate()
            .map(|(i, &b)| {
                if (148..156).contains(&i) {
                    b' ' as u64
                } else {
                    b as u64
                }
            })
            .sum();
        if stored != sum {
            return Err(SeedError::BadChecksum);
        }
        let name = cstr(&block[0..100]);
        let prefix = cstr(&block[345..500]);
        let full = if prefix.is_empty() {
            name
        } else {
            format!("{prefix}/{name}")
        };
        let size = parse_octal(&block[124..136])? as usize;
        let typeflag = block[156];
        let linkname = cstr(&block[157..257]);
        let data_start = off + 512;
        if data_start + size > tar.len() {
            return Err(SeedError::Truncated);
        }
        let data = &tar[data_start..data_start + size];
        off = data_start + size.div_ceil(512) * 512;

        let guest_path = format!("/{}", full.trim_start_matches("./").trim_start_matches('/'));
        let Some(path) = normalize(&guest_path) else {
            report.skipped += 1;
            continue;
        };
        match typeflag {
            b'5' => {
                vfs.mkdir_p(&path);
                report.dirs += 1;
            }
            b'0' | 0 => {
                vfs.mkdir_p(parent_of(&path));
                if vfs.write_file(&path, data.to_vec()) {
                    report.files += 1;
                    report.bytes += size;
                } else {
                    report.skipped += 1;
                }
            }
            b'2' => {
                vfs.mkdir_p(parent_of(&path));
                vfs.insert_node(&path, Node::Symlink(linkname));
                report.symlinks += 1;
            }
            // hardlink(1): copy target content if already seeded
            b'1' => {
                let target = format!("/{}", linkname.trim_start_matches("./").trim_start_matches('/'));
                match normalize(&target).and_then(|t| vfs.read_file(&t).map(|d| d.to_vec())) {
                    Some(content) => {
                        vfs.mkdir_p(parent_of(&path));
                        vfs.write_file(&path, content);
                        report.files += 1;
                    }
                    None => report.skipped += 1,
                }
            }
            _ => report.skipped += 1, // char/block/fifo/pax headers
        }
    }
    Ok(report)
}

fn parent_of(path: &str) -> &str {
    match path.rfind('/') {
        Some(0) | None => "/",
        Some(i) => &path[..i],
    }
}

/// What a bootable Alpine arm64 rootfs must contain before we exec
/// /bin/sh. Checked after seeding; missing pieces named, not guessed.
pub fn alpine_boot_check(vfs: &Vfs) -> Result<(), Vec<&'static str>> {
    let mut missing = Vec::new();
    if !vfs.exists("/bin/busybox") && !vfs.exists("/bin/sh") {
        missing.push("/bin/busybox or /bin/sh");
    }
    match vfs.read_file("/etc/os-release") {
        Some(data) if String::from_utf8_lossy(data).contains("ID=alpine") => {}
        _ => missing.push("/etc/os-release with ID=alpine"),
    }
    if !vfs.exists("/lib/ld-musl-aarch64.so.1") && !vfs.exists("/lib/libc.musl-aarch64.so.1") {
        missing.push("/lib/ld-musl-aarch64.so.1");
    }
    if missing.is_empty() {
        Ok(())
    } else {
        Err(missing)
    }
}

#[cfg(test)]
pub(crate) fn make_tar(entries: &[(&str, u8, &[u8], &str)]) -> Vec<u8> {
    let mut out = Vec::new();
    for (name, typeflag, data, link) in entries {
        let mut block = [0u8; 512];
        block[..name.len()].copy_from_slice(name.as_bytes());
        block[100..108].copy_from_slice(b"0000644\0");
        block[124..136].copy_from_slice(format!("{:011o}\0", data.len()).as_bytes());
        block[156] = *typeflag;
        block[157..157 + link.len()].copy_from_slice(link.as_bytes());
        block[257..263].copy_from_slice(b"ustar\0");
        block[148..156].copy_from_slice(b"        ");
        let sum: u64 = block.iter().map(|&b| b as u64).sum();
        block[148..156].copy_from_slice(format!("{sum:06o}\0 ").as_bytes());
        out.extend_from_slice(&block);
        out.extend_from_slice(data);
        let pad = (512 - data.len() % 512) % 512;
        out.extend(std::iter::repeat_n(0u8, pad));
    }
    out.extend(std::iter::repeat_n(0u8, 1024));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn seeds_alpine_layout_and_skips_devices_and_escape() {
        let tar = make_tar(&[
            ("bin/", b'5', b"", ""),
            ("bin/busybox", b'0', b"\x7fELF-fake", ""),
            ("bin/sh", b'2', b"", "busybox"),
            ("etc/os-release", b'0', b"NAME=\"Alpine\"\nID=alpine\n", ""),
            ("lib/ld-musl-aarch64.so.1", b'2', b"", "libc.musl-aarch64.so.1"),
            ("dev/console", b'3', b"", ""),
            ("../evil", b'0', b"x", ""),
        ]);
        let mut vfs = Vfs::new();
        let report = seed_from_tar(&mut vfs, &tar).unwrap();
        assert_eq!(report.files, 2);
        assert_eq!(report.symlinks, 2);
        assert_eq!(report.skipped, 2); // device + escape
        assert!(vfs.exists("/bin/sh"));
        assert!(!vfs.exists("/dev/console"));
        assert_eq!(alpine_boot_check(&vfs), Ok(()));
    }

    #[test]
    fn truncated_and_bad_checksum_rejected() {
        let mut vfs = Vfs::new();
        assert_eq!(seed_from_tar(&mut vfs, &[1u8; 100]), Err(SeedError::Truncated));
        let mut tar = make_tar(&[("etc/hostname", b'0', b"x\n", "")]);
        tar[10] ^= 0xff;
        assert_eq!(seed_from_tar(&mut vfs, &tar), Err(SeedError::BadChecksum));
    }

    #[test]
    fn boot_check_names_missing() {
        let vfs = Vfs::new();
        let missing = alpine_boot_check(&vfs).unwrap_err();
        assert_eq!(missing.len(), 3);
    }
}
