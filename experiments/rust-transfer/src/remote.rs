// SFTP v3 has no unlink-by-handle. Never recursively sweep a remote path.
// Use only a private batch directory on the isolated fixture server.
use crate::{
    ledger::{Publication, Unconfirmed},
    wire::{Attributes, Status, Wire},
};
use anyhow::{Context, Result, ensure};
use futures::StreamExt;
use sha2::{Digest, Sha256};
use std::sync::Mutex;
use std::{
    fs::OpenOptions,
    io::Write,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    sync::atomic::{AtomicBool, Ordering},
};
use tokio::sync::mpsc;

pub struct Artifact {
    path: String,
    bytes: Vec<u8>,
    mode: u32,
    mtime: u32,
}

pub struct Remote {
    path: String,
    marker: String,
    active: AtomicBool,
    retained: AtomicBool,
    unconfirmed: Mutex<Unconfirmed>,
}

impl Remote {
    pub fn new(unconfirmed: Unconfirmed) -> Self {
        let path = format!("/.porter-{:032x}", rand::random::<u128>());
        Self {
            marker: format!("{path}/.owner-{:032x}", rand::random::<u128>()),
            path,
            active: AtomicBool::new(false),
            retained: AtomicBool::new(false),
            unconfirmed: Mutex::new(unconfirmed),
        }
    }

    pub fn into_unconfirmed(self) -> Unconfirmed {
        self.unconfirmed.into_inner().unwrap()
    }

    pub async fn start(&self, wire: &Wire) -> Result<()> {
        // A lost mkdir reply is ambiguous. Record the path but never adopt it.
        self.active.store(true, Ordering::Release);
        wire.mkdir(&self.path).await?;
        wire.mkdir(&self.marker).await?;
        Ok(())
    }

    async fn target_attrs(wire: &Wire, target: &str) -> Result<Option<Attributes>> {
        match wire.lstat(target).await {
            Ok(attrs) => Ok(Some(attrs)),
            Err(e) if matches!(e.downcast_ref::<Status>(), Some(Status(2))) => Ok(None),
            Err(e) => Err(e),
        }
    }

    // Called only for a previous LINK whose reply was lost. Check again
    // after reading to catch changes in type, permissions, size or mtime.
    async fn reconcile(
        &self,
        wire: &Wire,
        i: usize,
        target: &str,
        data: &[u8],
        prior: &Publication,
    ) -> Result<bool> {
        let Some(attrs) = Self::target_attrs(wire, target).await? else {
            return Ok(false);
        };
        let (mode, mtime) = prior
            .metadata
            .context("legacy record cannot confirm existing target")?;
        ensure!(
            attrs.mode & 0o7777 == mode
                && attrs.mtime == Some(mtime)
                && wire.verify(target, data, attrs).await?
                && wire.lstat(target).await? == attrs,
            "unconfirmed target changed"
        );
        self.unconfirmed.lock().unwrap().remove(&i);
        Ok(true)
    }

    pub async fn publish(
        &self,
        wire: &Wire,
        i: usize,
        stop: &AtomicBool,
        cleanup: &mpsc::Sender<Artifact>,
    ) -> Result<()> {
        let slot = cleanup.reserve().await?;
        ensure!(!stop.load(Ordering::Acquire), "cancelled");
        let name = format!("item-{i}");
        let target = format!("/{name}");
        let data = std::fs::read(&name)?;
        ensure!(data.len() == 4096, "unexpected size");
        let meta = std::fs::metadata(&name)?;
        let mode = meta.mode() & 0o777;
        let mtime = meta.mtime().try_into()?;
        let record = Publication {
            digest: format!("{:x}", Sha256::digest(&data)),
            metadata: Some((mode, mtime)),
        };
        let prior = self.unconfirmed.lock().unwrap().get(&i).cloned();
        if let Some(previous) = &prior {
            ensure!(
                previous.digest == record.digest
                    && (previous.metadata.is_none() || previous.metadata == record.metadata),
                "source changed since publication"
            );
            if self.reconcile(wire, i, &target, &data, previous).await? {
                return Ok(());
            }
            // Absence is only a snapshot. The old LINK may still be running.
            ensure!(!stop.load(Ordering::Acquire), "cancelled");
        }
        let temp = format!("{}/{:032x}", self.path, rand::random::<u128>());
        let mut bytes = None;
        // Overlap the initial check with staging. Never cancel an in-flight
        // upload on a failed check: its handle and cleanup still need draining.
        let check = async {
            if prior.is_none() {
                ensure!(
                    Self::target_attrs(wire, &target).await?.is_none(),
                    "target already exists"
                );
            }
            Ok::<_, anyhow::Error>(())
        };
        let upload = wire.upload(
            &temp,
            data,
            mode,
            meta.atime().try_into()?,
            mtime,
            &mut bytes,
        );
        let (checked, uploaded) = tokio::join!(check, upload);
        let Some(bytes) = bytes else {
            uploaded?;
            anyhow::bail!("missing staged data");
        };
        let item = Artifact {
            path: temp,
            bytes,
            mode,
            mtime,
        };
        if checked.is_ok() && uploaded.is_ok() && !stop.load(Ordering::Acquire) {
            // A rejected entry must never be offered to cleanup, even if a
            // later read of the same pathname happens to match.
            if let Err(error) = self.verify_stage(wire, &item).await {
                self.retained.store(true, Ordering::Release);
                return Err(error);
            }
        }
        let result = async {
            checked?;
            uploaded?;
            ensure!(!stop.load(Ordering::Acquire), "cancelled");
            self.unconfirmed.lock().unwrap().insert(i, record);
            match wire.link(&item.path, &target).await {
                Ok(()) => {
                    self.unconfirmed.lock().unwrap().remove(&i);
                    Ok(())
                }
                Err(e) if e.is::<Status>() => {
                    if let Some(previous) = &prior {
                        // The previous request may have won between LSTAT and LINK.
                        // Keep the original evidence if verification fails or is cancelled.
                        self.unconfirmed.lock().unwrap().insert(i, previous.clone());
                        if self
                            .reconcile(wire, i, &target, &item.bytes, previous)
                            .await?
                        {
                            return Ok(());
                        }
                    } else {
                        self.unconfirmed.lock().unwrap().remove(&i);
                    }
                    Err(e)
                }
                Err(e) => Err(e),
            }
        }
        .await;
        slot.send(item);
        result
    }

    async fn intact(&self, wire: &Wire) -> Result<()> {
        let (dir, marker) = tokio::try_join!(wire.is_dir(&self.path), wire.is_dir(&self.marker))?;
        ensure!(dir && marker, "remote staging directory changed");
        Ok(())
    }

    async fn verify_stage(&self, wire: &Wire, item: &Artifact) -> Result<()> {
        let (_, attrs) = tokio::try_join!(self.intact(wire), wire.lstat(&item.path))?;
        ensure!(
            attrs.mode & 0o7777 == item.mode
                && attrs.mtime == Some(item.mtime)
                && wire.verify(&item.path, &item.bytes, attrs).await?,
            "remote temporary entry changed"
        );
        let (_, after) = tokio::try_join!(self.intact(wire), wire.lstat(&item.path))?;
        ensure!(
            after == attrs,
            "remote temporary entry changed during verification"
        );
        Ok(())
    }

    pub async fn finish(
        &self,
        wire: &Wire,
        width: usize,
        rx: mpsc::Receiver<Artifact>,
    ) -> Result<()> {
        let cleanup = futures::stream::unfold(rx, |mut rx| async move {
            rx.recv().await.map(|item| (item, rx))
        })
        .map(|item| async move {
            self.verify_stage(wire, &item).await?;
            wire.remove(&item.path).await
        })
        .buffer_unordered(width);
        futures::pin_mut!(cleanup);
        let mut failure = None;
        while let Some(result) = cleanup.next().await {
            if let Err(e) = result {
                failure = Some(e);
            }
        }
        if let Some(e) = failure {
            return Err(e);
        }
        // Keep the batch marker with any entry rejected before publication.
        ensure!(
            !self.retained.load(Ordering::Acquire),
            "remote temporary entry retained after failed verification"
        );
        self.intact(wire).await?;
        wire.rmdir(&self.marker).await?;
        wire.rmdir(&self.path).await?;
        self.active.store(false, Ordering::Release);
        Ok(())
    }

    pub fn report(&self) -> Result<()> {
        if !self.active.load(Ordering::Acquire) {
            return Ok(());
        }
        eprintln!("Remote cleanup unconfirmed: {}", self.path);
        let mut file = OpenOptions::new()
            .append(true)
            .create(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open("cleanup-upload")?;
        let meta = file.metadata()?;
        ensure!(meta.is_file() && meta.nlink() == 1, "unsafe cleanup report");
        writeln!(file, "{}", self.path)?;
        file.sync_all().context("writing cleanup report")
    }
}
