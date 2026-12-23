// The app sends bounded, hex-encoded paths over stdin. Only OpenSSH options
// and a host alias cross argv. No path is passed to a shell.
mod transfer;
mod wire;

use anyhow::{Context, Result, ensure};
use futures::{StreamExt, stream};
use std::{
    io::{Read, Write},
    path::PathBuf,
    process::{ExitCode, Stdio},
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};
use tokio::{
    io::AsyncReadExt,
    process::Command,
    signal::unix::{SignalKind, signal},
    time::timeout,
};
use transfer::Outcome;
use wire::Wire;

struct Item {
    local: PathBuf,
    remote: String,
    size: u64,
}

fn path(hex: &str) -> Result<String> {
    ensure!(
        !hex.is_empty() && hex.len() <= 32768 && hex.len().is_multiple_of(2) && hex.is_ascii(),
        "invalid path"
    );
    let bytes = (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16))
        .collect::<Result<Vec<_>, _>>()?;
    let name = String::from_utf8(bytes)?;
    ensure!(!name.contains(['\0', '\r', '\n']), "invalid path");
    Ok(name)
}

fn parse(input: &str) -> Result<Vec<Item>> {
    ensure!(input.ends_with('\n'), "incomplete input");
    let mut items = Vec::new();
    for line in input.lines() {
        let mut fields = line.split('\t');
        let size = fields.next().context("missing size")?.parse()?;
        let local = PathBuf::from(path(fields.next().context("missing local")?)?);
        let remote = path(fields.next().context("missing remote")?)?;
        ensure!(
            fields.next().is_none()
                && items.len() < 128
                && size <= i64::MAX as u64
                && local.is_absolute()
                && local.file_name().is_some()
                && !matches!(remote.rsplit('/').next(), None | Some("" | "." | "..")),
            "invalid transfer"
        );
        items.push(Item {
            local,
            remote,
            size,
        });
    }
    ensure!(!items.is_empty(), "empty batch");
    Ok(items)
}

fn report(kind: &str, i: usize, detail: &str) {
    let text: String = detail.chars().take(512).collect();
    let hex: String = text.bytes().map(|b| format!("{b:02x}")).collect();
    println!("{kind} {i} {hex}");
}

async fn batch(wire: &Wire, items: &[Item], upload: bool, width: usize, stop: &AtomicBool) {
    // Limit aggregate in-flight data even at 32-way file concurrency.
    let large = &tokio::sync::Semaphore::new(4);
    let work = stream::iter(
        items
            .iter()
            .enumerate()
            .take_while(|_| !stop.load(Ordering::Acquire)),
    )
    .map(|(i, item)| async move {
        let _permit = if item.size > wire::SMALL_FILE {
            Some(large.acquire().await.expect("semaphore stays open"))
        } else {
            None
        };
        let result = transfer::transfer(
            wire,
            upload,
            &item.local,
            &item.remote,
            item.size,
            stop,
            || {
                println!("ACK {i}");
                let _ = std::io::stdout().flush();
            },
            |delta| eprintln!("P {i} {delta}"),
        )
        .await;
        match result {
            Ok(Outcome::Completed) => println!("OK {i}"),
            Ok(Outcome::CleanupWarning(warn)) => report("WARN", i, &warn),
            Ok(Outcome::Cancelled) => println!("CANCEL {i}"),
            Err(e) => report("ERR", i, &format!("{e:#}")),
        }
        let _ = std::io::stdout().flush();
    })
    .buffer_unordered(width);
    work.collect::<Vec<_>>().await;
}

async fn run() -> Result<ExitCode> {
    let mut args = std::env::args().skip(1);
    let upload = match args.next().as_deref() {
        Some("upload") => true,
        Some("download") => false,
        _ => anyhow::bail!("invalid direction"),
    };
    let width = args.next().context("missing width")?.parse()?;
    ensure!((1..=32).contains(&width), "invalid concurrency");
    let ssh: Vec<_> = args.collect();
    ensure!(
        ssh.len() >= 4
            && ssh[ssh.len() - 4..ssh.len() - 2] == ["-s", "--"]
            && ssh.last().unwrap() == "sftp",
        "invalid subsystem"
    );
    let mut input = String::new();
    std::io::stdin()
        .take(9 * 1024 * 1024)
        .read_to_string(&mut input)?;
    let items = parse(&input)?;
    let mut term = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let cancelled = async {
        tokio::select! {_=term.recv()=>(),_=interrupt.recv()=>()}
    };
    tokio::pin!(cancelled);
    let mut child = Command::new("/usr/bin/ssh")
        .args(ssh)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    // Never mix server banners or SSH diagnostics with the result stream.
    let mut err = child.stderr.take().unwrap();
    let diagnostics = tokio::spawn(async move {
        let mut buf = [0; 4096];
        let mut output = Vec::new();
        while let Ok(n) = err.read(&mut buf).await {
            if n == 0 {
                break;
            }
            output.extend_from_slice(&buf[..n]);
            if output.len() > 8192 {
                output.drain(..output.len() - 8192);
            }
        }
        output
    });
    let stream = tokio::io::join(child.stdout.take().unwrap(), child.stdin.take().unwrap());
    let wire = tokio::select! {
        _=&mut cancelled=>return Ok(ExitCode::from(130)),
        result=Wire::new(stream)=>match result{
            Ok(wire)=>wire,
            Err(e)=>{
                let bytes=timeout(Duration::from_millis(250),diagnostics).await.ok().and_then(Result::ok).unwrap_or_default();
                anyhow::bail!("SSH/SFTP: {e:#} {}",String::from_utf8_lossy(&bytes).trim());
            }
        }
    };
    if upload && !wire.supports_link() {
        println!("FALLBACK");
        return Ok(ExitCode::from(78));
    }
    let stop = AtomicBool::new(false);
    let work = batch(&wire, &items, upload, width, &stop);
    tokio::pin!(work);
    let code = tokio::select! {
        _=&mut cancelled=>{
            stop.store(true,Ordering::Release);
            let _=timeout(Duration::from_secs(2),work).await;
            ExitCode::from(130)
        }
        _=&mut work=>ExitCode::SUCCESS
    };
    let _ = child.kill().await;
    Ok(code)
}

#[tokio::main(worker_threads = 2)]
async fn main() -> ExitCode {
    match run().await {
        Ok(code) => code,
        Err(e) => {
            report("ERR", 0, &format!("{e:#}"));
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn input_is_bounded_and_literal() {
        let input = "0\t2f61\t242728292a20\n";
        assert_eq!(parse(input).unwrap()[0].remote, "$'()* ");
        assert!(parse(&input.repeat(129)).is_err());
        for bad in [
            "1\t61\t61\n",
            "1\t2f61\t00\n",
            "0\t2f61\t2e2e\n",
            "9223372036854775808\t2f61\t61\n",
            "1\t2f61\t61",
        ] {
            assert!(parse(bad).is_err());
        }
    }
}
