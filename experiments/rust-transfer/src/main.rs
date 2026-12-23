// Only run in the disposable fixture created by bench.py.
mod ledger;
mod local;
mod remote;
mod wire;
use ledger::{load_pending, save_pending};
use remote::Remote;

use anyhow::{Context, Result, ensure};
use futures::{StreamExt, stream};
use local::Stage;
use russh::{
    client,
    keys::{self, PrivateKeyWithHashAlg, ssh_key::PublicKey},
};
use std::{
    collections::BTreeSet,
    fs,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use wire::Wire;

struct Fixture(PublicKey);
impl client::Handler for Fixture {
    type Error = russh::Error;
    async fn check_server_key(&mut self, key: &PublicKey) -> Result<bool, Self::Error> {
        Ok(key.key_data() == self.0.key_data())
    }
}

struct Batch<'a> {
    wire: &'a Wire,
    stage: Option<Stage>,
    cleanup: tokio::sync::mpsc::Sender<remote::Artifact>,
    remote: &'a Remote,
    stop: &'a AtomicBool,
}

impl Batch<'_> {
    async fn one(&self, i: usize) -> Result<()> {
        if let Some(stage) = &self.stage {
            let name = format!("item-{i}");
            let path = format!("/{name}");
            let (data, mode, atime, mtime) = self.wire.download(&path).await?;
            ensure!(data.len() == 4096, "unexpected size");
            ensure!(!self.stop.load(Ordering::Acquire), "cancelled");
            return stage.publish(&name, &data, mode, atime, mtime);
        }
        self.remote
            .publish(self.wire, i, self.stop, &self.cleanup)
            .await
    }
}

async fn transfer(
    port: u16,
    pending: &mut BTreeSet<usize>,
    width: usize,
    upload: bool,
    stop: &AtomicBool,
    remote: &Remote,
) -> Result<()> {
    let pin = Fixture(keys::load_public_key("host.pub")?);
    let mut ssh = client::connect(
        Arc::new(client::Config::default()),
        ("127.0.0.1", port),
        pin,
    )
    .await?;
    let key = keys::load_secret_key("client", None)?;
    ensure!(
        ssh.authenticate_publickey("fixture", PrivateKeyWithHashAlg::new(Arc::new(key), None))
            .await?
            .success()
    );
    // Keep stalled verification/REMOVE requests from blocking LINK replies.
    // Both channels share authentication and are opened concurrently.
    let open = || async {
        let ch = ssh.channel_open_session().await?;
        ch.request_subsystem(true, "sftp").await?;
        Wire::new(ch.into_stream()).await
    };
    let (wire, verifier) = if upload {
        match tokio::join!(open(), open()) {
            (Ok(data), Ok(verifier)) => (data, Some(verifier)),
            (Ok(data), Err(_)) | (Err(_), Ok(data)) => (data, None),
            (Err(err), Err(_)) => return Err(err),
        }
    } else {
        (open().await?, None)
    };
    ensure!(!stop.load(Ordering::Acquire), "cancelled");
    if upload {
        remote.start(&wire).await?;
    }
    // On single-channel servers, defer cleanup until every outstanding
    // publication is settled. Reserve one slot per item (max 4096 x 4 KiB).
    let capacity = if upload && verifier.is_none() {
        pending.len()
    } else {
        width
    };
    let (cleanup, rx) = tokio::sync::mpsc::channel(capacity);
    let send = async {
        let batch = Batch {
            cleanup,
            remote,
            wire: &wire,
            stage: if upload {
                None
            } else {
                Some(Stage::new(Path::new("downloads"))?)
            },
            stop,
        };
        let jobs: Vec<_> = pending.iter().copied().collect();
        let mut work = stream::iter(
            jobs.into_iter()
                .take_while(|_| !stop.load(Ordering::Acquire)),
        )
        .map(|i| {
            let batch = &batch;
            async move { (i, batch.one(i).await) }
        })
        .buffer_unordered(width);
        while let Some((i, result)) = work.next().await {
            match result {
                Ok(()) => {
                    pending.remove(&i);
                }
                Err(err) => eprintln!("item-{i}: {err:#}"),
            }
        }
        Ok::<_, anyhow::Error>(())
    };
    if let Some(verifier) = verifier {
        let (sent, cleaned) = tokio::join!(send, remote.finish(&verifier, width, rx));
        sent?;
        cleaned?;
    } else {
        send.await?;
        if upload {
            remote.finish(&wire, width, rx).await?;
        }
    }
    let _ = ssh
        .disconnect(russh::Disconnect::ByApplication, "", "")
        .await;
    Ok(())
}

#[tokio::main(worker_threads = 2)]
async fn main() -> Result<()> {
    let mut args = std::env::args().skip(1);
    let width = args.next().context("missing concurrency")?.parse()?;
    let directions: &[bool] = match args.next().as_deref() {
        None => &[true, false],
        Some("upload") => &[true],
        Some("download") => &[false],
        _ => anyhow::bail!("expected upload or download"),
    };
    let retry = match args.next().as_deref() {
        None => false,
        Some("--retry") => true,
        _ => anyhow::bail!("expected --retry"),
    };
    let _lock = ledger::lock()?;
    let port = fs::read_to_string("port")?.trim().parse()?;
    let count = fs::read_to_string("count")?.trim().parse()?;
    ensure!(args.next().is_none() && (1..=32).contains(&width) && (1..=4096).contains(&count));
    let stop = AtomicBool::new(false);
    let mut interrupt = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt())?;
    for &upload in directions {
        ensure!(!stop.load(Ordering::Acquire), "cancelled");
        let path = Path::new(if upload {
            "pending-upload"
        } else {
            "pending-download"
        });
        let (mut pending, unconfirmed) = if retry {
            load_pending(path, count)?
        } else {
            ensure!(
                matches!(fs::symlink_metadata(path),Err(e) if e.kind()==std::io::ErrorKind::NotFound),
                "unfinished or unsafe batch: use --retry"
            );
            ((0..count).collect(), Default::default())
        };
        let now = Instant::now();
        let remote = Remote::new(unconfirmed);
        let result = {
            let job = transfer(port, &mut pending, width, upload, &stop, &remote);
            tokio::pin!(job);
            tokio::select! {
                biased;
                _=interrupt.recv()=>{
                    stop.store(true,Ordering::Release);
                    tokio::time::timeout(Duration::from_secs(2),job).await
                        .context("cancelled: drain deadline reached").and_then(|r|r)
                }
                result=&mut job=>result,
                _=tokio::time::sleep(Duration::from_secs(600))=>Err(anyhow::anyhow!("batch timed out")),
            }
        };
        let report = remote.report();
        if !pending.is_empty() {
            save_pending(path, &pending, &remote.into_unconfirmed())?;
        } else if retry {
            fs::remove_file(path)?;
        }
        report?;
        result?;
        ensure!(pending.is_empty(), "{} unfinished items", pending.len());
        println!(
            "TIME{} {:.9}",
            if upload { "UP" } else { "DOWN" },
            now.elapsed().as_secs_f64()
        );
    }
    Ok(())
}
