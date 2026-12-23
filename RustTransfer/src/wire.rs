//! Small SFTP v3 subset for the streaming engine. A handle is an opaque SSH
//! string (length + bytes), never a filename or UTF-8 value.
use anyhow::{Context, Result, ensure};
use futures::{StreamExt, stream, stream::FuturesOrdered};
use sha2::{Digest, Sha256};
use std::sync::atomic::{AtomicBool, Ordering};
use std::{collections::HashMap, io::Read, sync::Mutex, time::Duration};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::{mpsc, oneshot},
    time::timeout,
};

const INIT: u8 = 1;
const VERSION: u8 = 2;
const OPEN: u8 = 3;
const CLOSE: u8 = 4;
const READ: u8 = 5;
const WRITE: u8 = 6;
const LSTAT: u8 = 7;
const FSETSTAT: u8 = 10;
const REMOVE: u8 = 13;
const FSTAT: u8 = 8;
const EXTENDED: u8 = 200;
const STATUS: u8 = 101;
const HANDLE: u8 = 102;
const DATA: u8 = 103;
const ATTRS: u8 = 105;
const LIMIT: usize = 256 * 1024;
const WAIT: Duration = Duration::from_secs(15);
const CHUNK: usize = 32 * 1024;

pub const SMALL_FILE: u64 = 256 * 1024;

fn depth(size: u64) -> usize {
    if size > SMALL_FILE { 16 } else { 2 }
}

fn put_u32(out: &mut Vec<u8>, value: u32) {
    out.extend(value.to_be_bytes());
}
fn put_string(out: &mut Vec<u8>, bytes: &[u8]) {
    put_u32(out, bytes.len() as u32);
    out.extend_from_slice(bytes);
}
fn number(bytes: &mut &[u8]) -> Result<u32> {
    let mut buf = [0; 4];
    Read::read_exact(bytes, &mut buf)?;
    Ok(u32::from_be_bytes(buf))
}
fn string<'a>(bytes: &mut &'a [u8]) -> Result<&'a [u8]> {
    let size = number(bytes)? as usize;
    let (value, rest) = bytes.split_at_checked(size).context("short SFTP string")?;
    *bytes = rest;
    Ok(value)
}

async fn packet(reader: &mut (impl AsyncRead + Unpin)) -> Result<Vec<u8>> {
    let n = reader.read_u32().await? as usize;
    ensure!((5..=LIMIT).contains(&n), "invalid SFTP packet size {n}");
    let mut buf = vec![0; n];
    reader.read_exact(&mut buf).await?;
    Ok(buf)
}

// Preserve explicit server rejections separately from lost replies.
#[derive(Debug)]
pub struct Status(pub u32);
impl std::fmt::Display for Status {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "SFTP status {}", self.0)
    }
}
impl std::error::Error for Status {}

type Reply = oneshot::Sender<Vec<u8>>;
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Attributes {
    pub size: u64,
    pub mode: u32,
    pub atime: u32,
    pub mtime: u32,
}

pub struct Wire {
    link: bool,
    tx: mpsc::Sender<(u8, Vec<u8>, Reply)>,
}

impl Wire {
    pub async fn new<T: AsyncRead + AsyncWrite + Unpin + Send + 'static>(
        mut stream: T,
    ) -> Result<Self> {
        let link = timeout(WAIT, async {
            stream.write_all(&[0, 0, 0, 5, INIT, 0, 0, 0, 3]).await?;
            stream.flush().await?;
            let response = packet(&mut stream).await?;
            ensure!(
                response[0] == VERSION && number(&mut &response[1..])? == 3,
                "SFTP v3 required"
            );
            let mut rest = &response[5..];
            let mut supported = false;
            while !rest.is_empty() {
                let name = string(&mut rest)?;
                let version = string(&mut rest)?;
                supported |= name == b"hardlink@openssh.com" && version == b"1";
            }
            Ok::<_, anyhow::Error>(supported)
        })
        .await??;
        let (tx, mut rx) = mpsc::channel::<(u8, Vec<u8>, Reply)>(64);
        tokio::spawn(async move {
            let (mut reader, mut writer) = tokio::io::split(stream);
            let pending = Mutex::new(HashMap::<u32, Reply>::new());
            // Independent loops: never cancel a partial read when a new request
            // arrives. Terminate both on I/O failure, dropping all pending replies.
            let write = async {
                let mut id = 0u32;
                while let Some((kind, body, reply)) = rx.recv().await {
                    if reply.is_closed() {
                        continue;
                    }
                    id = id.checked_add(1).context("SFTP request id exhausted")?;
                    let mut frame = Vec::with_capacity(body.len() + 9);
                    put_u32(&mut frame, (body.len() + 5) as u32);
                    frame.push(kind);
                    put_u32(&mut frame, id);
                    frame.extend(body);
                    pending.lock().unwrap().insert(id, reply);
                    writer.write_all(&frame).await?;
                    writer.flush().await?;
                }
                Ok::<_, anyhow::Error>(())
            };
            let read = async {
                loop {
                    let frame = packet(&mut reader).await?;
                    let id = number(&mut &frame[1..])?;
                    let reply = pending
                        .lock()
                        .unwrap()
                        .remove(&id)
                        .context("unknown SFTP request id")?;
                    let _ = reply.send(frame);
                }
                #[allow(unreachable_code)]
                Ok::<_, anyhow::Error>(())
            };
            tokio::select! {
                _=write=>{},
                _=read=>{},
            }
        });
        Ok(Self { tx, link })
    }

    async fn request(&self, kind: u8, body: Vec<u8>, expected: u8) -> Result<Vec<u8>> {
        ensure!(body.len() <= LIMIT - 5);
        let frame = timeout(WAIT, async {
            let (tx, rx) = oneshot::channel();
            self.tx
                .send((kind, body, tx))
                .await
                .context("SFTP session closed")?;
            Ok::<_, anyhow::Error>(rx.await?)
        })
        .await
        .context("SFTP request timed out")??;
        let mut payload = &frame[5..];
        if frame[0] == STATUS {
            let code = number(&mut payload)?;
            if code != 0 {
                return Err(Status(code)).with_context(|| format!("SFTP operation {kind}"));
            }
        }
        ensure!(frame[0] == expected, "unexpected SFTP packet {}", frame[0]);
        Ok(payload.to_vec())
    }

    async fn status(&self, kind: u8, body: Vec<u8>) -> Result<()> {
        self.request(kind, body, STATUS).await?;
        Ok(())
    }

    async fn open(&self, path: &str, flags: u32) -> Result<Vec<u8>> {
        let mut body = Vec::new();
        put_string(&mut body, path.as_bytes());
        put_u32(&mut body, flags);
        if flags & 8 != 0 {
            put_u32(&mut body, 4);
            put_u32(&mut body, 0o600);
        } else {
            put_u32(&mut body, 0);
        }
        let encoded = self.request(OPEN, body, HANDLE).await?;
        let mut bytes = &encoded[..];
        ensure!(
            string(&mut bytes)?.len() <= 256 && bytes.is_empty(),
            "invalid handle"
        );
        // Retain the original length prefix as well as every byte of the handle.
        Ok(encoded)
    }

    pub fn supports_link(&self) -> bool {
        self.link
    }

    async fn attrs(&self, kind: u8, body: Vec<u8>) -> Result<Attributes> {
        let response = self.request(kind, body, ATTRS).await?;
        let mut b = &response[..];
        let flags = number(&mut b)?;
        ensure!(
            flags & 13 == 13,
            "SFTP server omitted size, mode or timestamps"
        );
        let size = (u64::from(number(&mut b)?) << 32) | u64::from(number(&mut b)?);
        if flags & 2 != 0 {
            number(&mut b)?;
            number(&mut b)?;
        }
        let mode = number(&mut b)?;
        ensure!(mode & 0o170000 == 0o100000, "expected a regular file");
        Ok(Attributes {
            size,
            mode: mode & 0o7777,
            atime: number(&mut b)?,
            mtime: number(&mut b)?,
        })
    }

    pub async fn lstat(&self, path: &str) -> Result<Attributes> {
        let mut body = Vec::new();
        put_string(&mut body, path.as_bytes());
        self.attrs(LSTAT, body).await
    }

    pub async fn upload(
        &self,
        path: &str,
        mut source: impl AsyncRead + Unpin,
        attrs: Attributes,
        progress: &impl Fn(u64),
        stop: &AtomicBool,
    ) -> Result<[u8; 32]> {
        let handle = self.open(path, 0x2a).await?;
        let result = async {
            let mut hash = Sha256::new();
            let mut pending = FuturesOrdered::new();
            let mut offset = 0;
            while offset < attrs.size || !pending.is_empty() {
                while offset < attrs.size && pending.len() < depth(attrs.size) {
                    ensure!(!stop.load(Ordering::Acquire), "upload cancelled");
                    let len = (attrs.size - offset).min(CHUNK as u64) as usize;
                    let mut body = handle.clone();
                    body.extend(offset.to_be_bytes());
                    put_u32(&mut body, len as u32);
                    let start = body.len();
                    body.resize(start + len, 0);
                    source.read_exact(&mut body[start..]).await?;
                    hash.update(&body[start..]);
                    pending.push_back(async move {
                        self.status(WRITE, body).await?;
                        Ok::<_, anyhow::Error>(len as u64)
                    });
                    offset += len as u64;
                }
                if let Some(bytes) = pending.next().await {
                    progress(bytes?);
                }
            }
            let mut body = handle.clone();
            for n in [12, attrs.mode, attrs.atime, attrs.mtime] {
                put_u32(&mut body, n);
            }
            self.status(FSETSTAT, body).await?;
            Ok::<[u8; 32], anyhow::Error>(hash.finalize().into())
        }
        .await;
        let close = self.status(CLOSE, handle).await;
        let digest = result?;
        close?;
        Ok(digest)
    }

    async fn read_range(&self, handle: &[u8], offset: u64, len: usize) -> Result<Vec<u8>> {
        let mut data = Vec::with_capacity(len);
        // Short DATA replies are legal. Fill just this range without overlapping the next.
        while data.len() < len {
            let mut body = handle.to_vec();
            body.extend((offset + data.len() as u64).to_be_bytes());
            put_u32(&mut body, (len - data.len()) as u32);
            let response = self.request(READ, body, DATA).await?;
            let mut payload = &response[..];
            let chunk = string(&mut payload)?;
            ensure!(
                !chunk.is_empty() && chunk.len() <= len - data.len() && payload.is_empty(),
                "invalid SFTP read"
            );
            data.extend_from_slice(chunk);
        }
        Ok(data)
    }

    pub async fn read(
        &self,
        path: &str,
        expected: Attributes,
        mut target: impl AsyncWrite + Unpin,
        progress: &impl Fn(u64),
        stop: &AtomicBool,
    ) -> Result<[u8; 32]> {
        let handle = self.open(path, 1).await?;
        let result = async {
            let mut hash = Sha256::new();
            // buffered preserves offset order even when the server replies out of order.
            let mut chunks = stream::iter((0..expected.size).step_by(CHUNK))
                .map(|offset| {
                    let len = (expected.size - offset).min(CHUNK as u64) as usize;
                    self.read_range(&handle, offset, len)
                })
                .buffered(depth(expected.size));
            while let Some(chunk) = chunks.next().await {
                ensure!(!stop.load(Ordering::Acquire), "read cancelled");
                let chunk = chunk?;
                target.write_all(&chunk).await?;
                hash.update(&chunk);
                progress(chunk.len() as u64);
            }
            target.flush().await?;
            let actual = self.attrs(FSTAT, handle.clone()).await?;
            ensure!(actual.matches(expected), "SFTP file changed during read");
            Ok::<[u8; 32], anyhow::Error>(hash.finalize().into())
        }
        .await;
        let close = self.status(CLOSE, handle).await;
        let digest = result?;
        close?;
        Ok(digest)
    }

    pub async fn link(&self, from: &str, to: &str) -> Result<()> {
        let mut body = Vec::new();
        put_string(&mut body, b"hardlink@openssh.com");
        put_string(&mut body, from.as_bytes());
        put_string(&mut body, to.as_bytes());
        self.status(EXTENDED, body).await
    }

    pub async fn remove(&self, path: &str) -> Result<()> {
        let mut body = Vec::new();
        put_string(&mut body, path.as_bytes());
        self.status(REMOVE, body).await
    }
}

impl Attributes {
    // Reading can update atime.
    pub fn matches(self, other: Self) -> bool {
        self.size == other.size && self.mode == other.mode && self.mtime == other.mtime
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{DuplexStream, duplex};

    async fn fixture() -> (Wire, DuplexStream) {
        let (client, mut server) = duplex(8192);
        server
            .write_all(&[0, 0, 0, 5, VERSION, 0, 0, 0, 3])
            .await
            .unwrap();
        let wire = Wire::new(client).await.unwrap();
        assert_eq!(packet(&mut server).await.unwrap(), [INIT, 0, 0, 0, 3]);
        (wire, server)
    }

    async fn respond(server: &mut DuplexStream, request: &[u8], kind: u8, payload: &[u8]) {
        let mut frame = Vec::new();
        put_u32(&mut frame, 5 + payload.len() as u32);
        frame.push(kind);
        frame.extend(&request[1..5]);
        frame.extend(payload);
        server.write_all(&frame).await.unwrap();
    }

    #[tokio::test]
    async fn cancellation_preserves_inflight_failure_and_stops_next_item() {
        use crate::transfer::{Outcome, transfer};
        use std::sync::atomic::{AtomicBool, Ordering};

        let (wire, mut server) = fixture().await;
        let stop = AtomicBool::new(false);
        let download = || {
            transfer(
                &wire,
                false,
                "/unused".as_ref(),
                "/missing",
                1,
                &stop,
                || panic!(),
                |_| {},
            )
        };
        let mock = async {
            let request = packet(&mut server).await.unwrap();
            assert_eq!(request[0], LSTAT);
            stop.store(true, Ordering::Release);
            respond(&mut server, &request, STATUS, &[0, 0, 0, 2]).await;
        };
        let (failed, ()) = tokio::join!(download(), mock);
        assert!(failed.is_err());
        drop(server);
        assert!(matches!(download().await, Ok(Outcome::Cancelled)));
    }

    #[tokio::test]
    async fn overlapping_requests_can_complete_out_of_order() {
        let (wire, mut server) = fixture().await;
        let mock = async {
            let a = packet(&mut server).await.unwrap();
            let b = packet(&mut server).await.unwrap();
            for request in [b, a] {
                let code = if request[0] == REMOVE { 0 } else { 4 };
                respond(&mut server, &request, STATUS, &[0, 0, 0, code]).await;
            }
        };
        let (deleted, linked, ()) = tokio::join!(wire.remove("/a"), wire.link("/b", "/c"), mock);
        assert!(deleted.is_ok());
        assert!(linked.is_err());
    }

    #[tokio::test]
    async fn failed_exclusive_open_does_not_delete_existing_file() {
        let (wire, mut server) = fixture().await;
        let mock = async {
            let open = packet(&mut server).await.unwrap();
            assert_eq!(open[0], OPEN);
            assert_eq!(
                &open[open.len() - 12..],
                &[0, 0, 0, 0x2a, 0, 0, 0, 4, 0, 0, 1, 128]
            );
            respond(&mut server, &open, STATUS, &[0, 0, 0, 4]).await;
        };
        let attrs = Attributes {
            size: 1,
            mode: 0o600,
            atime: 0,
            mtime: 0,
        };
        let stop = AtomicBool::new(false);
        let (upload, ()) =
            tokio::join!(wire.upload("/taken", &[1][..], attrs, &|_| {}, &stop), mock);
        assert!(upload.is_err());

        drop(wire);
        assert!(packet(&mut server).await.is_err());
    }

    #[tokio::test]
    async fn binary_handle_and_chunk_offsets() {
        let (wire, mut server) = fixture().await;
        assert!(!wire.supports_link());
        let mock = async {
            let open = packet(&mut server).await.unwrap();
            let mut handle = vec![];
            put_string(&mut handle, &(0..=255).collect::<Vec<u8>>());
            respond(&mut server, &open, HANDLE, &handle).await;
            let mut first = None;
            for (i, kind) in [WRITE, WRITE, FSETSTAT, CLOSE].into_iter().enumerate() {
                let req = packet(&mut server).await.unwrap();
                assert_eq!(req[0], kind);
                assert!(req[5..].starts_with(&handle));
                if kind == WRITE {
                    let p = 5 + handle.len();
                    assert_eq!(&req[p..p + 8], &((i * CHUNK) as u64).to_be_bytes());
                    let chunk = string(&mut &req[p + 8..]).unwrap();
                    assert_eq!(chunk.len(), if i == 0 { CHUNK } else { 1 });
                }
                // Withhold the first ACK until a second WRITE is in flight.
                if i == 0 {
                    first = Some(req);
                    continue;
                }
                if let Some(earlier) = first.take() {
                    respond(&mut server, &req, STATUS, &[0; 4]).await;
                    respond(&mut server, &earlier, STATUS, &[0; 4]).await;
                    continue;
                }
                respond(&mut server, &req, STATUS, &[0; 4]).await;
            }
        };
        let data = vec![7; CHUNK + 1];
        let progress = std::cell::Cell::new(0u64);
        let update = |n| progress.set(progress.get() + n);
        let attrs = Attributes {
            size: data.len() as u64,
            mode: 0o600,
            atime: 1,
            mtime: 2,
        };
        let stop = AtomicBool::new(false);
        let (result, ()) =
            tokio::join!(wire.upload("/item", &data[..], attrs, &update, &stop), mock);
        result.unwrap();
        assert_eq!(progress.get(), attrs.size);
    }

    #[tokio::test]
    async fn streamed_read_reorders_replies_and_completes_short_ranges() {
        let (wire, mut server) = fixture().await;
        let attrs = Attributes {
            size: CHUNK as u64 + 1,
            mode: 0o600,
            atime: 0,
            mtime: 0,
        };
        let mock = async {
            let open = packet(&mut server).await.unwrap();
            respond(&mut server, &open, HANDLE, &[0, 0, 0, 1, 42]).await;
            let first = packet(&mut server).await.unwrap();
            let second = packet(&mut server).await.unwrap();
            assert_eq!(second[0], READ);
            assert_eq!(&second[10..18], &(CHUNK as u64).to_be_bytes());
            respond(&mut server, &second, DATA, &[0, 0, 0, 1, 3]).await;
            respond(&mut server, &first, DATA, &[0, 0, 0, 1, 1]).await;
            let tail = packet(&mut server).await.unwrap();
            assert_eq!(&tail[10..18], &1u64.to_be_bytes());
            assert_eq!(&tail[18..], &((CHUNK - 1) as u32).to_be_bytes());
            let mut bytes = vec![];
            put_string(&mut bytes, &vec![2; CHUNK - 1]);
            respond(&mut server, &tail, DATA, &bytes).await;
            let stat = packet(&mut server).await.unwrap();
            assert_eq!(stat[0], FSTAT);
            let mut meta = vec![];
            for field in [13, 0, attrs.size as u32, 0o100600, 0, 0] {
                put_u32(&mut meta, field);
            }
            respond(&mut server, &stat, ATTRS, &meta).await;
            let close = packet(&mut server).await.unwrap();
            respond(&mut server, &close, STATUS, &[0; 4]).await;
        };
        let mut output = vec![];
        let stop = AtomicBool::new(false);
        let (result, ()) =
            tokio::join!(wire.read("/item", attrs, &mut output, &|_| {}, &stop), mock);
        let mut expected = vec![2; CHUNK];
        expected[0] = 1;
        expected.push(3);
        assert_eq!(output, expected);
        assert_eq!(result.unwrap()[..], Sha256::digest(&expected)[..]);
    }

    #[tokio::test]
    async fn link_requires_exact_supported_version() {
        for (version, expected) in [(b"1", true), (b"2", false)] {
            let (client, mut server) = duplex(4096);
            let mut response = vec![VERSION, 0, 0, 0, 3];
            put_string(&mut response, b"hardlink@openssh.com");
            put_string(&mut response, version);
            server.write_u32(response.len() as u32).await.unwrap();
            server.write_all(&response).await.unwrap();
            assert_eq!(Wire::new(client).await.unwrap().supports_link(), expected);
        }
    }
}
