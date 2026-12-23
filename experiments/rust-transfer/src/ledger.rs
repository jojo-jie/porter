//! The fixture working directory is the batch boundary. Hold the lock across
//! both directions, including reads, retries, and the final ledger update.
use anyhow::{Context, Result, ensure};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File, OpenOptions},
    io::{ErrorKind, Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::Path,
};

pub fn lock() -> Result<File> {
    lock_dir(Path::new("."))
}

fn lock_dir(dir: &Path) -> Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(dir)?;
    // File::try_lock uses flock(LOCK_EX | LOCK_NB) on macOS. The directory
    // inode is stable even when the manifest is atomically replaced.
    file.try_lock()
        .context("cannot lock batch directory; another transfer may be running")?;
    Ok(file)
}

fn check_file(meta: &fs::Metadata) -> Result<()> {
    ensure!(meta.is_file() && meta.nlink() == 1, "unsafe retry list");
    Ok(())
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Publication {
    pub digest: String,
    // Legacy records lack metadata and cannot establish a successful LINK.
    pub metadata: Option<(u32, u32)>,
}

impl Publication {
    fn parse(record: &str) -> Result<Self> {
        let (hex, metadata) = match record.split_once(':') {
            None => (record, None),
            Some((hex, attrs)) => {
                let (mode, time) = attrs.split_once(':').context("missing upload mtime")?;
                let permissions = u32::from_str_radix(mode, 8)?;
                let mtime = time.parse::<u32>()?;
                ensure!(
                    permissions <= 0o777
                        && mode == format!("{permissions:03o}")
                        && time == mtime.to_string(),
                    "invalid upload metadata"
                );
                (hex, Some((permissions, mtime)))
            }
        };
        ensure!(
            hex.len() == 64 && hex.bytes().all(|b| matches!(b,b'0'..=b'9'|b'a'..=b'f')),
            "invalid upload digest"
        );
        Ok(Self {
            digest: hex.to_owned(),
            metadata,
        })
    }
}

pub type Unconfirmed = BTreeMap<usize, Publication>;

pub fn load_pending(path: &Path, count: usize) -> Result<(BTreeSet<usize>, Unconfirmed)> {
    let f = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    check_file(&f.metadata()?)?;
    // Longest entry is ?4095:<64 hex digits>:777:4294967295 followed by LF.
    const LIMIT: usize = 4096 * 86;
    let mut unconfirmed = Unconfirmed::new();
    let mut text = String::new();
    f.take(LIMIT as u64 + 1).read_to_string(&mut text)?;
    ensure!(
        text.len() <= LIMIT && text.ends_with('\n'),
        "invalid retry list"
    );
    let mut items = BTreeSet::new();
    for line in text.lines() {
        let (index, record) = if let Some(rest) = line.strip_prefix('?') {
            ensure!(path.ends_with("pending-upload"), "unexpected upload record");
            let (index, hex) = rest.split_once(':').context("missing upload digest")?;
            (index, Some(Publication::parse(hex)?))
        } else {
            (line, None)
        };
        let i = index.parse::<usize>()?;
        ensure!(
            i < count && index == i.to_string() && items.insert(i),
            "invalid retry index"
        );
        if let Some(entry) = record {
            unconfirmed.insert(i, entry);
        }
    }
    ensure!(!items.is_empty(), "empty retry list");
    Ok((items, unconfirmed))
}

pub fn save_pending(
    path: &Path,
    pending: &BTreeSet<usize>,
    unconfirmed: &Unconfirmed,
) -> Result<()> {
    ensure!(
        !pending.is_empty() && pending.last().is_some_and(|&i| i < 4096),
        "invalid retry list"
    );
    match fs::symlink_metadata(path) {
        Ok(meta) => check_file(&meta)?,
        Err(e) if e.kind() == ErrorKind::NotFound => (),
        Err(e) => return Err(e.into()),
    }
    let tmp = path.with_extension(format!("{:032x}", rand::random::<u128>()));
    let mut f = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    let result = (|| -> Result<()> {
        for i in pending {
            if let Some(entry) = unconfirmed.get(i) {
                write!(f, "?{i}:{}", entry.digest)?;
                if let Some((mode, mtime)) = entry.metadata {
                    write!(f, ":{mode:03o}:{mtime}")?;
                }
                writeln!(f)?;
            } else {
                writeln!(f, "{i}")?;
            }
        }
        f.sync_all()?;
        fs::rename(&tmp, path)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    fn fixture(test: impl FnOnce(&Path) -> Result<()>) -> Result<()> {
        let root = std::env::temp_dir().join(format!("porter-{:032x}", rand::random::<u128>()));
        fs::create_dir(&root)?;
        let result = test(&root);
        fs::remove_dir_all(&root)?;
        result
    }

    #[test]
    fn directory_lock_survives_manifest_replacement() -> Result<()> {
        fixture(|root| {
            let path = root.join("pending-upload");
            let guard = lock_dir(root)?;
            save_pending(&path, &BTreeSet::from([1, 2]), &Unconfirmed::new())?;
            save_pending(&path, &BTreeSet::from([2]), &Unconfirmed::new())?;
            assert!(lock_dir(root).is_err());
            assert_eq!(load_pending(&path, 3)?.0, BTreeSet::from([2]));
            drop(guard);
            lock_dir(root)?;
            assert_eq!(root.read_dir()?.count(), 1);
            Ok(())
        })
    }

    #[test]
    fn upload_recovery_records_are_strict() -> Result<()> {
        fixture(|root| {
            let path = root.join("pending-upload");
            let hex = "ab".repeat(32);
            let records = (
                BTreeSet::from([1, 4095]),
                Unconfirmed::from([
                    (1, Publication::parse(&hex)?),
                    (
                        4095,
                        Publication {
                            digest: hex.clone(),
                            metadata: Some((0o777, u32::MAX)),
                        },
                    ),
                ]),
            );
            save_pending(&path, &records.0, &records.1)?;
            assert_eq!(load_pending(&path, 4096)?, records);
            assert!(load_pending(&path, 4095).is_err());
            let other = root.join("pending-download");
            fs::copy(&path, &other)?;
            assert!(load_pending(&other, 4096).is_err());
            for bad in [
                &format!("?1:{hex}:777:4294967296"),
                &format!("?1:{hex}:888:1"),
                &format!("?1:{hex}:777"),
                &format!("?1:{hex}:777:1:2"),
                "?0",
                "?1:ab",
                "?1:zz",
                &format!("?01:{hex}"),
                &format!("1\n?1:{hex}"),
                &format!("?2:{hex}0"),
            ] {
                fs::write(&path, format!("{bad}\n"))?;
                assert!(load_pending(&path, 4096).is_err());
            }
            Ok(())
        })
    }

    #[test]
    fn invalid_or_linked_manifest_is_rejected() -> Result<()> {
        fixture(|root| {
            let path = root.join("pending-download");
            for invalid in ["", "0", "0\n0\n", "3\n", "-1\n", "1\n\n", "01\n"] {
                fs::write(&path, invalid)?;
                assert!(load_pending(&path, 3).is_err());
            }
            let other = root.join("other");
            fs::rename(&path, &other)?;
            fs::write(&other, "0\n")?;
            for target in [&other, &root.join("missing")] {
                symlink(target, &path)?;
                assert!(load_pending(&path, 3).is_err());
                assert!(save_pending(&path, &BTreeSet::from([1]), &Unconfirmed::new()).is_err());
                assert_eq!(fs::read_link(&path)?, *target);
                fs::remove_file(&path)?;
            }
            fs::hard_link(&other, &path)?;
            assert!(load_pending(&path, 3).is_err());
            assert!(save_pending(&path, &BTreeSet::from([1]), &Unconfirmed::new()).is_err());
            assert_eq!(fs::read_to_string(&other)?, "0\n");
            Ok(())
        })
    }
}
