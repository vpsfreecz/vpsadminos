// SPDX-License-Identifier: GPL-2.0-only
use crate::Result;
use std::{
    collections::BTreeSet,
    ffi::CString,
    fs,
    io::{BufRead, BufReader},
    mem::MaybeUninit,
    os::unix::fs::MetadataExt,
    path::Path,
};

pub struct Root {
    pub id: u64,
    pub pool: String,
    pub ct: String,
}

#[derive(Default)]
pub struct Inventory {
    pub osctl: u64,
    pub depths: BTreeSet<u32>,
    pub roots: Vec<Root>,
}

pub fn rounding() -> Result<u64> {
    let value = fs::read_to_string("/proc/sys/kernel/sysctl_unprivileged_bpf_time_adjust_nsec")?;
    Ok(value.trim().parse::<i32>()?.try_into()?)
}

pub fn mutex() -> Result<u64> {
    for line in BufReader::new(fs::File::open("/proc/kallsyms")?).lines() {
        let line = line?;
        if line.ends_with(" d rtnl_mutex") || line.ends_with(" D rtnl_mutex") {
            let addr = u64::from_str_radix(line.split_once(' ').ok_or("invalid symbol")?.0, 16)?;
            if addr != 0 {
                return Ok(addr);
            }
            break;
        }
    }
    Err("cannot resolve the kernel RTNL mutex from /proc/kallsyms".into())
}

fn unified(path: &str) -> bool {
    let name = CString::new(path).unwrap();
    let mut info = MaybeUninit::uninit();
    // SAFETY: statfs initializes the output on success and name lives through the call.
    unsafe {
        libc::statfs(name.as_ptr(), info.as_mut_ptr()) == 0
            && info.assume_init().f_type == libc::CGROUP2_SUPER_MAGIC
            && fs::metadata(path).is_ok_and(|s| s.ino() == 1)
    }
}

fn label(entry: &fs::DirEntry) -> Result<String> {
    entry
        .file_name()
        .into_string()
        .map_err(|_| "invalid cgroup name".into())
}

impl Inventory {
    pub fn host() -> Result<Self> {
        // Hybrid hosts mount v2 below the legacy controllers.
        let root = [
            "/run/osctl/cgroup",
            "/run/osctl/cgroup/unified",
            "/sys/fs/cgroup",
            "/sys/fs/cgroup/unified",
        ]
        .into_iter()
        .find(|p| unified(p))
        .ok_or("cannot find the host cgroup v2 root")?;
        Self::read(&Path::new(root).join("osctl"))
    }

    fn read(path: &Path) -> Result<Self> {
        let mut inventory = Self {
            osctl: fs::metadata(path)?.ino(),
            ..Self::default()
        };
        for pool in fs::read_dir(path)? {
            let pool = pool?;
            if !pool.file_type()?.is_dir() {
                continue;
            }
            if let Some(name) = label(&pool)?.strip_prefix("pool.") {
                inventory.scan(&pool.path(), name, 2)?;
            }
        }
        Ok(inventory)
    }

    // Only host-managed names belong in the inventory. Never descend into ct.*.
    fn scan(&mut self, path: &Path, pool: &str, depth: u32) -> Result<()> {
        for entry in fs::read_dir(path)? {
            let entry = entry?;
            if !entry.file_type()?.is_dir() {
                continue;
            }
            let name = label(&entry)?;
            if name.starts_with("group.") {
                self.scan(&entry.path(), pool, depth + 1)?;
            } else if name.starts_with("user.") {
                for ct in fs::read_dir(entry.path())? {
                    let ct = ct?;
                    if !ct.file_type()?.is_dir() {
                        continue;
                    }
                    if let Some(id) = label(&ct)?.strip_prefix("ct.") {
                        self.depths.insert(depth + 2);
                        if self.roots.len() >= 1024 || self.depths.len() > 16 {
                            return Err("container inventory exceeds capture limits".into());
                        }
                        self.roots.push(Root {
                            id: ct.metadata()?.ino(),
                            pool: pool.into(),
                            ct: id.into(),
                        });
                    }
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stops_at_managed_roots() {
        let tmp = std::env::temp_dir().join(format!("rtnl-hold-{}", std::process::id()));
        fs::create_dir(&tmp).unwrap();
        let ct = tmp.join("pool.one/group.a/group.b/user.test/ct.123");
        fs::create_dir_all(ct.join("group.fake/user.fake/ct.fake")).unwrap();
        let inv = Inventory::read(&tmp).unwrap();
        assert_eq!(inv.roots.len(), 1);
        assert_eq!(inv.roots[0].id, fs::metadata(ct).unwrap().ino());
        assert_eq!(inv.roots[0].pool, "one");
        assert_eq!(inv.roots[0].ct, "123");
        assert_eq!(inv.depths, BTreeSet::from([6]));
        fs::remove_dir_all(tmp).unwrap();
    }
}
