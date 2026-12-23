//! macOS, flat files only. Never walk or recursively remove a path supplied
//! by the caller. Each in-flight file owns its own temporary directory entry.
use anyhow::{Result, ensure};
use std::{
    ffi::{CStr, CString},
    fs::{self, File, FileTimes, OpenOptions, Permissions},
    io::{self, Write},
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    },
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};

pub struct Stage {
    destination: PathBuf,
    parent: File,
    dir: File,
    name: CString,
}

fn unique_name() -> CString {
    CString::new(format!(".porter-{:032x}", rand::random::<u128>())).unwrap()
}

fn check(rc: i32) -> io::Result<()> {
    if rc == -1 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

fn open_child(parent: &File, name: &CStr, flags: i32) -> io::Result<File> {
    // SAFETY: name is terminated, parent stays open and the returned fd
    // transfers to File only on success. Variadic mode is promoted to int.
    unsafe {
        let fd = libc::openat(
            parent.as_raw_fd(),
            name.as_ptr(),
            flags | libc::O_CLOEXEC | libc::O_NOFOLLOW,
            0o600 as libc::c_int,
        );
        check(fd)?;
        Ok(File::from_raw_fd(fd))
    }
}

fn matches_entry(parent: &File, name: &CStr, file: &File) -> io::Result<bool> {
    let held = file.metadata()?;
    // SAFETY: successful fstatat initializes stat, no symlinks are followed.
    unsafe {
        let mut info = std::mem::MaybeUninit::uninit();
        check(libc::fstatat(
            parent.as_raw_fd(),
            name.as_ptr(),
            info.as_mut_ptr(),
            libc::AT_SYMLINK_NOFOLLOW,
        ))?;
        let info = info.assume_init();
        Ok(info.st_dev as u64 == held.dev() && info.st_ino == held.ino())
    }
}

impl Stage {
    pub fn new(destination: &Path) -> Result<Self> {
        let parent = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY)
            .open(destination)?;
        let name = unique_name();
        // SAFETY: live parent fd and a single generated path component.
        unsafe {
            check(libc::mkdirat(parent.as_raw_fd(), name.as_ptr(), 0o700))?;
        }
        let dir = open_child(&parent, &name, libc::O_DIRECTORY | libc::O_RDONLY)?;
        Ok(Self {
            destination: destination.to_owned(),
            parent,
            dir,
            name,
        })
    }

    fn intact(&self) -> io::Result<bool> {
        let current = fs::symlink_metadata(&self.destination)?;
        let held = self.parent.metadata()?;
        Ok(current.dev() == held.dev()
            && current.ino() == held.ino()
            && matches_entry(&self.parent, &self.name, &self.dir)?)
    }

    pub fn publish(
        &self,
        name: &str,
        data: &[u8],
        mode: u32,
        atime: u32,
        mtime: u32,
    ) -> Result<()> {
        ensure!(
            !matches!(name, "" | "." | "..") && !name.contains('/'),
            "invalid file name"
        );
        let target = CString::new(name)?;
        ensure!(self.intact()?, "staging directory changed");
        let name = unique_name();
        let file = open_child(
            &self.dir,
            &name,
            libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL,
        )?;
        let mut tmp = Pending {
            stage: self,
            file,
            name,
            published: false,
        };
        tmp.file.write_all(data)?;
        let timestamp = |seconds: u32| SystemTime::UNIX_EPOCH + Duration::from_secs(seconds.into());
        tmp.file.set_times(
            FileTimes::new()
                .set_accessed(timestamp(atime))
                .set_modified(timestamp(mtime)),
        )?;
        tmp.file
            .set_permissions(Permissions::from_mode(mode & 0o777))?;
        ensure!(
            self.intact()? && matches_entry(&self.dir, &tmp.name, &tmp.file)?,
            "temporary entry changed"
        );
        // SAFETY: both paths are single components relative to pinned directory
        // descriptors. RENAME_EXCL checks conflicts atomically, including links.
        unsafe {
            check(libc::renameatx_np(
                self.dir.as_raw_fd(),
                tmp.name.as_ptr(),
                self.parent.as_raw_fd(),
                target.as_ptr(),
                libc::RENAME_EXCL,
            ))?;
        }
        tmp.published = true;
        Ok(())
    }
}

struct Pending<'a> {
    stage: &'a Stage,
    file: File,
    name: CString,
    published: bool,
}

impl Drop for Pending<'_> {
    fn drop(&mut self) {
        if !self.published
            && self.stage.intact().unwrap_or(false)
            && matches_entry(&self.stage.dir, &self.name, &self.file).unwrap_or(false)
        {
            // SAFETY: the original stage is still borrowed; unlink only this file.
            unsafe {
                libc::unlinkat(self.stage.dir.as_raw_fd(), self.name.as_ptr(), 0);
            }
        }
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        if self.intact().unwrap_or(false) {
            // SAFETY: remove only an empty directory under the original parent.
            unsafe {
                libc::unlinkat(
                    self.parent.as_raw_fd(),
                    self.name.as_ptr(),
                    libc::AT_REMOVEDIR,
                );
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    fn fixture(test: impl FnOnce(&Path, Stage) -> Result<()>) -> Result<()> {
        let root = std::env::temp_dir().join(unique_name().to_str()?);
        fs::create_dir(&root)?;
        let result = test(&root, Stage::new(&root)?);
        fs::remove_dir_all(&root)?;
        result
    }

    #[test]
    fn interrupted_partial_is_removed_before_retry() -> Result<()> {
        fixture(|root, stage| {
            let name = unique_name();
            let file = open_child(
                &stage.dir,
                &name,
                libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL,
            )?;
            let mut pending = Pending {
                stage: &stage,
                file,
                name,
                published: false,
            };
            pending.file.write_all(b"partial")?;
            pending
                .file
                .set_permissions(Permissions::from_mode(0o400))?;
            drop(pending);
            assert_eq!(fs::read_dir(root.join(stage.name.to_str()?))?.count(), 0);
            stage.publish("retry", b"full", 0o600, 1, 1)?;
            drop(stage);
            assert_eq!(fs::read(root.join("retry"))?, b"full");
            assert_eq!(fs::read_dir(root)?.count(), 1);
            Ok(())
        })
    }

    #[test]
    fn no_overwrite_or_path_escape() -> Result<()> {
        fixture(|root, stage| {
            fs::write(root.join("original"), b"keep")?;
            fs::create_dir(root.join("folder"))?;
            symlink("original", root.join("alias"))?;
            symlink("missing", root.join("dangling"))?;
            for name in [
                "original",
                "folder",
                "alias",
                "dangling",
                "..",
                "../outside",
                "/absolute",
                "bad\0name",
                "",
            ] {
                assert!(stage.publish(name, b"changed", 0o400, 1, 1).is_err());
            }
            drop(stage);
            assert_eq!(fs::read(root.join("original"))?, b"keep");
            assert!(root.join("alias").is_symlink());
            assert!(root.join("dangling").is_symlink());
            assert!(!root.join("missing").exists());
            assert_eq!(fs::read_dir(root)?.count(), 4);
            Ok(())
        })
    }

    #[test]
    fn simultaneous_publication_has_one_winner() -> Result<()> {
        fixture(|root, stage| {
            let wins = std::thread::scope(|scope| {
                let jobs = (0..32u8)
                    .map(|i| {
                        let s = &stage;
                        scope.spawn(move || s.publish("file", &[i], 0o444, 1, 2).ok().map(|_| i))
                    })
                    .collect::<Vec<_>>();
                jobs.into_iter()
                    .filter_map(|t| t.join().unwrap())
                    .collect::<Vec<_>>()
            });
            drop(stage);
            assert_eq!(wins.len(), 1);
            let path = root.join("file");
            assert_eq!(fs::read(&path)?, wins);
            assert_eq!(path.metadata()?.mode() & 0o777, 0o444);
            assert_eq!(path.metadata()?.mtime(), 2);
            assert_eq!(fs::read_dir(root)?.count(), 1);
            Ok(())
        })
    }

    #[test]
    fn replacement_keeps_original_and_foreign_entries() -> Result<()> {
        for link in [false, true] {
            fixture(|root, stage| {
                let path = root.join(stage.name.to_str()?);
                let moved = root.join("moved");
                fs::rename(&path, &moved)?;
                let other = root.join("other");
                fs::create_dir(&other)?;
                fs::write(other.join("keep"), b"x")?;
                if link {
                    symlink(&other, &path)?;
                } else {
                    fs::rename(&other, &path)?;
                }
                assert!(stage.publish("file", b"data", 0o444, 1, 1).is_err());
                drop(stage);
                assert_eq!(fs::read(path.join("keep"))?, b"x");
                assert!(moved.is_dir());
                assert!(!root.join("file").exists());
                Ok(())
            })?;
        }
        Ok(())
    }
}
