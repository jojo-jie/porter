//! Exclusive streaming transfers. Swift owns the final local publish.
use crate::wire::{Attributes, Wire};
use anyhow::{Context, Result, ensure};
use std::{
    fs::File,
    fs::{FileTimes, OpenOptions, Permissions},
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    path::Path,
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, UNIX_EPOCH},
};

// Only discard an incomplete download if the path still names the file we created.
struct PartialDownload<'a> {
    path: &'a Path,
    file: File,
    complete: bool,
}

impl Drop for PartialDownload<'_> {
    fn drop(&mut self) {
        if !self.complete
            && let Ok(opened) = self.file.metadata()
            && let Ok(current) = self.path.symlink_metadata()
            && (opened.dev(), opened.ino()) == (current.dev(), current.ino())
        {
            let _ = std::fs::remove_file(self.path);
        }
    }
}

fn open_source(path: &Path, size: u64) -> Result<(File, std::fs::Metadata, Attributes)> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let meta = file.metadata()?;
    ensure!(meta.is_file() && meta.len() == size, "local source changed");
    Ok((
        file,
        meta.clone(),
        Attributes {
            size,
            mode: meta.mode() & 0o777,
            atime: meta.atime().try_into()?,
            mtime: meta.mtime().try_into()?,
        },
    ))
}

async fn verify(
    wire: &Wire,
    temp: &str,
    digest: [u8; 32],
    attrs: Attributes,
    stop: &AtomicBool,
) -> Result<()> {
    ensure!(
        wire.lstat(temp).await?.matches(attrs)
            && wire
                .read(temp, attrs, tokio::io::sink(), &|_| {}, stop)
                .await?
                == digest
            && wire.lstat(temp).await?.matches(attrs),
        "remote temporary file changed"
    );
    Ok(())
}

pub enum Outcome {
    Completed,
    CleanupWarning(String),
    Cancelled,
}

#[allow(clippy::too_many_arguments)]
pub async fn transfer(
    wire: &Wire,
    upload: bool,
    local: &Path,
    remote: &str,
    size: u64,
    stop: &AtomicBool,
    published: impl Fn(),
    progress: impl Fn(u64),
) -> Result<Outcome> {
    if stop.load(Ordering::Acquire) {
        return Ok(Outcome::Cancelled);
    }
    if !upload {
        let attrs = wire.lstat(remote).await?;
        ensure!(attrs.size == size, "remote source size changed");
        if stop.load(Ordering::Acquire) {
            return Ok(Outcome::Cancelled);
        }
        // Swift gives us a private staging directory and publishes only on success.
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(local)?;
        let mut partial = PartialDownload {
            path: local,
            file,
            complete: false,
        };
        let mut target = tokio::fs::File::from_std(partial.file.try_clone()?);
        let read = wire.read(remote, attrs, &mut target, &progress, stop).await;
        if stop.load(Ordering::Acquire) {
            return Ok(Outcome::Cancelled);
        }
        read?;
        ensure!(
            wire.lstat(remote).await?.matches(attrs),
            "remote source changed"
        );
        if stop.load(Ordering::Acquire) {
            return Ok(Outcome::Cancelled);
        }
        let file = target.into_std().await;
        file.set_times(
            FileTimes::new()
                .set_accessed(UNIX_EPOCH + Duration::from_secs(attrs.atime.into()))
                .set_modified(UNIX_EPOCH + Duration::from_secs(attrs.mtime.into())),
        )?;
        file.set_permissions(Permissions::from_mode(attrs.mode & 0o777))?;
        partial.complete = true;
        return Ok(Outcome::Completed);
    }
    ensure!(wire.supports_link() && size > 0, "unsupported upload");
    let (file, before, attrs) = open_source(local, size)?;
    let mut source = tokio::fs::File::from_std(file);
    let prefix = &remote[..remote.rfind('/').map_or(0, |i| i + 1)];
    let temp = format!("{prefix}.porter-{:032x}", rand::random::<u128>());
    // OPEN is exclusive with mode 0600. Never adopt or remove a path after
    // an ambiguous create, write, close, or failed readback.
    let digest = wire
        .upload(&temp, &mut source, attrs, &progress, stop)
        .await
        .with_context(|| format!("请检查远端暂存文件 {temp}"))?;
    let after = source.metadata().await?;
    ensure!(
        after.len() == size
            && before.modified()? == after.modified()?
            && before.mode() == after.mode()
            && before.ctime() == after.ctime()
            && before.ctime_nsec() == after.ctime_nsec(),
        "local source changed; 请检查远端暂存文件 {temp}"
    );
    if !stop.load(Ordering::Acquire) {
        verify(wire, &temp, digest, attrs, stop)
            .await
            .with_context(|| format!("暂存校验失败，已保留 {temp}"))?;
    }
    let publication = if stop.load(Ordering::Acquire) {
        Ok(Outcome::Cancelled)
    } else {
        wire.link(&temp, remote).await.map(|()| {
            published();
            Outcome::Completed
        })
    };
    // LINK acknowledgement is independent of cleanup. Never requeue an
    // acknowledged publish just because its temporary name changed.
    let cleanup = async {
        verify(wire, &temp, digest, attrs, stop).await?;
        wire.remove(&temp).await
    }
    .await;
    if let Err(e) = cleanup {
        let warning = format!("请检查远端暂存文件 {temp} ({e:#})");
        // Only an acknowledged LINK can turn cleanup failure into a warning.
        let outcome = publication.context(warning.clone())?;
        ensure!(matches!(outcome, Outcome::Completed), warning);
        return Ok(Outcome::CleanupWarning(warning));
    }
    publication
}
