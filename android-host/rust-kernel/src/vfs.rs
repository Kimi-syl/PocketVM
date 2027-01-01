//! In-memory guest VFS (slice 1). Later slices back this with an ext4
//! rootfs image in filesDir; the path/fd semantics here are the contract.

use std::collections::BTreeMap;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Node {
    File(Vec<u8>),
    Dir,
    Symlink(String),
}

#[derive(Debug, Default)]
pub struct Vfs {
    nodes: BTreeMap<String, Node>,
}

pub fn normalize(path: &str) -> Option<String> {
    if !path.starts_with('/') {
        return None;
    }
    let mut parts: Vec<&str> = Vec::new();
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop()?;
            }
            p => parts.push(p),
        }
    }
    Some(format!("/{}", parts.join("/")))
}

impl Vfs {
    pub fn new() -> Self {
        let mut v = Self::default();
        v.nodes.insert("/".into(), Node::Dir);
        for d in ["/bin", "/etc", "/proc", "/dev", "/tmp", "/home"] {
            v.nodes.insert(d.into(), Node::Dir);
        }
        v
    }

    pub fn write_file(&mut self, path: &str, data: Vec<u8>) -> bool {
        match normalize(path) {
            Some(p) if p != "/" => {
                self.nodes.insert(p, Node::File(data));
                true
            }
            _ => false,
        }
    }

    pub fn read_file(&self, path: &str) -> Option<&[u8]> {
        let p = normalize(path)?;
        match self.nodes.get(&p) {
            Some(Node::File(data)) => Some(data),
            Some(Node::Symlink(target)) => {
                let resolved = if target.starts_with('/') {
                    normalize(target)?
                } else {
                    let parent = p.rsplit_once('/').map(|(a, _)| a).unwrap_or("");
                    normalize(&format!("{parent}/{target}"))?
                };
                match self.nodes.get(&resolved) {
                    Some(Node::File(data)) => Some(data),
                    _ => None,
                }
            }
            _ => None,
        }
    }

    pub fn insert_node(&mut self, path: &str, node: Node) -> bool {
        match normalize(path) {
            Some(p) if p != "/" => { self.nodes.insert(p, node); true }
            _ => false,
        }
    }
    pub fn mkdir_p(&mut self, path: &str) {
        let Some(p) = normalize(path) else { return };
        let mut cur = String::new();
        for part in p.trim_start_matches('/').split('/') {
            if part.is_empty() { continue; }
            cur.push('/'); cur.push_str(part);
            self.nodes.entry(cur.clone()).or_insert(Node::Dir);
        }
    }
    pub fn read_link(&self, path: &str) -> Option<&str> {
        match self.nodes.get(&normalize(path)?) {
            Some(Node::Symlink(t)) => Some(t),
            _ => None,
        }
    }
    pub fn exists(&self, path: &str) -> bool {
        normalize(path).is_some_and(|p| self.nodes.contains_key(&p))
    }

    pub fn list(&self, dir: &str) -> Vec<String> {
        let Some(dir) = normalize(dir) else {
            return Vec::new();
        };
        let prefix = if dir == "/" {
            "/".to_string()
        } else {
            format!("{dir}/")
        };
        let mut out = Vec::new();
        for key in self.nodes.keys() {
            if let Some(rest) = key.strip_prefix(&prefix) {
                if !rest.is_empty() && !rest.contains('/') {
                    out.push(rest.to_string());
                }
            }
        }
        out
    }
}

#[derive(Debug, Clone)]
pub struct OpenFile {
    pub path: String,
    pub pos: usize,
}

#[derive(Debug)]
pub struct FdTable {
    fds: BTreeMap<i32, OpenFile>,
    next: i32,
}

impl Default for FdTable {
    fn default() -> Self {
        Self::new()
    }
}

impl FdTable {
    pub fn new() -> Self {
        Self {
            fds: BTreeMap::new(),
            next: 3, // 0,1,2 = stdin/stdout/stderr console
        }
    }
    pub fn open(&mut self, path: String) -> i32 {
        let fd = self.next;
        self.next += 1;
        self.fds.insert(fd, OpenFile { path, pos: 0 });
        fd
    }
    pub fn get_mut(&mut self, fd: i32) -> Option<&mut OpenFile> {
        self.fds.get_mut(&fd)
    }
    pub fn close(&mut self, fd: i32) -> bool {
        self.fds.remove(&fd).is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize_blocks_escape() {
        assert_eq!(normalize("/etc/../etc/hostname").unwrap(), "/etc/hostname");
        assert_eq!(normalize("/../etc"), None);
        assert_eq!(normalize("relative"), None);
    }

    #[test]
    fn file_roundtrip_and_list() {
        let mut v = Vfs::new();
        assert!(v.write_file("/etc/hostname", b"pocketvm\n".to_vec()));
        assert_eq!(v.read_file("/etc/hostname"), Some(&b"pocketvm\n"[..]));
        assert_eq!(v.list("/etc"), vec!["hostname".to_string()]);
        assert!(v.exists("/bin"));
    }
}
