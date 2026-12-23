//! Small SFTP v3 subset for the 4 KiB benchmark. A handle is an opaque SSH
//! string (length + bytes), never a filename or UTF-8 value.
use anyhow::{Context, Result, ensure};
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
const MKDIR: u8 = 14;
const RMDIR: u8 = 15;
const STAT: u8 = 17;
const EXTENDED: u8 = 200;
const STATUS: u8 = 101;
const HANDLE: u8 = 102;
const DATA: u8 = 103;
const ATTRS: u8 = 105;
const LIMIT: usize = 256 * 1024;
const WAIT: Duration = Duration::from_secs(15);
const FILE_SIZE: usize = 4096;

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
    pub mtime: Option<u32>,
}

pub struct Wire {
    tx: mpsc::Sender<(u8, Vec<u8>, Reply)>,
}

impl Wire {
    pub async fn new<T: AsyncRead + AsyncWrite + Unpin + Send + 'static>(
        mut stream: T,
    ) -> Result<Self> {
        timeout(WAIT, async {
            stream.write_all(&[0, 0, 0, 5, INIT, 0, 0, 0, 3]).await?;
            stream.flush().await?;
            let response = packet(&mut stream).await?;
            ensure!(
                response[0] == VERSION && number(&mut &response[1..])? == 3,
                "SFTP v3 required"
            );
            Ok::<_, anyhow::Error>(())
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
                result=write=>if let Err(err)=result{eprintln!("SFTP writer: {err}")},
                result=read=>if let Err(err)=result{eprintln!("SFTP reader: {err}")},
            }
        });
        Ok(Self { tx })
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
                let msg = string(&mut payload).unwrap_or_default();
                return Err(Status(code)).with_context(|| {
                    format!("SFTP operation {kind}: {}", String::from_utf8_lossy(msg))
                });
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
        put_u32(&mut body, 0);
        let encoded = self.request(OPEN, body, HANDLE).await?;
        let mut bytes = &encoded[..];
        ensure!(
            string(&mut bytes)?.len() <= 256 && bytes.is_empty(),
            "invalid handle"
        );
        // Retain the original length prefix as well as every byte of the handle.
        Ok(encoded)
    }

    pub async fn upload(
        &self,
        path: &str,
        data: Vec<u8>,
        mode: u32,
        atime: u32,
        mtime: u32,
        cleanup: &mut Option<Vec<u8>>,
    ) -> Result<()> {
        ensure!((1..=FILE_SIZE).contains(&data.len()));
        let handle = self.open(path, 0x02 | 0x08 | 0x20).await?; // WRITE | CREAT | EXCL

        let result = async {
            let mut body = handle.clone();
            body.extend(0u64.to_be_bytes());
            put_string(&mut body, &data);
            let write = self.status(WRITE, body).await;
            let staged = if write.is_err() {
                // Tag only the original handle. Require acknowledged metadata
                // for the tag too, so cleanup never falls back to bytes alone.
                let tag = rand::random::<[u8; 32]>();
                let mut mark = handle.clone();
                mark.extend(0u64.to_be_bytes());
                put_string(&mut mark, &tag);
                if self.status(WRITE, mark).await.is_err() {
                    return write;
                }
                tag.to_vec()
            } else {
                data
            };
            let mut attrs = handle.clone();
            for value in [0x04 | 0x08, mode & 0o777, atime, mtime] {
                put_u32(&mut attrs, value);
            }
            let metadata = self.status(FSETSTAT, attrs).await;
            if metadata.is_ok() {
                *cleanup = Some(staged);
            }
            write.and(metadata)
        }
        .await;
        let close = self.status(CLOSE, handle).await;
        // Even a known-created name can be replaced after OPEN. The caller
        // owns staging verification and cleanup for both success and failure.
        result.and(close)
    }

    pub async fn mkdir(&self, path: &str) -> Result<()> {
        let mut body = Vec::new();
        put_string(&mut body, path.as_bytes());
        put_u32(&mut body, 0x04); // SSH_FILEXFER_ATTR_PERMISSIONS
        put_u32(&mut body, 0o700);
        self.status(MKDIR, body).await
    }

    pub async fn rmdir(&self, path: &str) -> Result<()> {
        let mut body = Vec::new();
        put_string(&mut body, path.as_bytes());
        self.status(RMDIR, body).await
    }

    pub async fn lstat(&self, path: &str) -> Result<Attributes> {
        let mut body = Vec::new();
        put_string(&mut body, path.as_bytes());
        let attrs = self.request(LSTAT, body, ATTRS).await?;
        let mut bytes = &attrs[..];
        let flags = number(&mut bytes)?;
        ensure!(flags & 5 == 5, "missing size or mode");
        let size = (u64::from(number(&mut bytes)?) << 32) | u64::from(number(&mut bytes)?);
        if flags & 2 != 0 {
            number(&mut bytes)?;
            number(&mut bytes)?;
        }
        let mode = number(&mut bytes)?;
        let mtime = if flags & 8 != 0 {
            number(&mut bytes)?;
            Some(number(&mut bytes)?)
        } else {
            None
        };
        Ok(Attributes { size, mode, mtime })
    }

    pub async fn is_dir(&self, path: &str) -> Result<bool> {
        Ok(self.lstat(path).await?.mode & 0o170000 == 0o040000)
    }

    // This is a contents check, not an atomic identity guarantee. SFTP v3
    // does not offer unlink-by-handle. Use only in a private staging area.
    pub async fn verify(
        &self,
        path: &str,
        data: &[u8],
        Attributes { size, mode, .. }: Attributes,
    ) -> Result<bool> {
        ensure!(data.len() <= FILE_SIZE);
        if size != data.len() as u64 || mode & 0o170000 != 0o100000 {
            return Ok(false);
        }
        if data.is_empty() {
            return Ok(false);
        }
        let handle = self.open(path, 1).await?;
        let mut read = handle.clone();
        read.extend(0u64.to_be_bytes());
        put_u32(&mut read, data.len() as u32 + 1);
        // Queue the last READ before CLOSE on the same FIFO channel. SFTP
        // orders operations on this handle. Drain both replies even on error.
        let (response, close) = tokio::join!(
            biased;
            self.request(READ, read, DATA),
            self.status(CLOSE, handle),
        );
        close?;
        Ok(string(&mut &response?[..])? == data)
    }

    pub async fn download(&self, path: &str) -> Result<(Vec<u8>, u32, u32, u32)> {
        let mut body = Vec::new();
        put_string(&mut body, path.as_bytes());
        let attrs = self.request(STAT, body, ATTRS).await?;
        let mut bytes = &attrs[..];
        let flags = number(&mut bytes)?;
        ensure!(flags & 0x0d == 0x0d, "missing size, mode or times");
        ensure!(
            number(&mut bytes)? == 0 && number(&mut bytes)? == FILE_SIZE as u32,
            "expected 4 KiB"
        );
        if flags & 2 != 0 {
            number(&mut bytes)?;
            number(&mut bytes)?;
        }
        let mode = number(&mut bytes)?;
        let atime = number(&mut bytes)?;
        let mtime = number(&mut bytes)?;
        let handle = self.open(path, 1).await?;
        let mut read = handle.clone();
        read.extend(0u64.to_be_bytes());
        put_u32(&mut read, FILE_SIZE as u32);
        let data = self.request(READ, read, DATA).await;
        let close = self.status(CLOSE, handle).await;
        let data = data?;
        close?;
        let contents = string(&mut &data[..])?;
        ensure!(contents.len() == FILE_SIZE, "short SFTP read");
        Ok((contents.to_vec(), mode, atime, mtime))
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
    async fn binary_handle_roundtrips_all_bytes_on_write_setstat_and_close() {
        let (wire, mut server) = fixture().await;
        let mut created = None;
        let upload = wire.upload("/item", vec![42; FILE_SIZE], 0o600, 1, 2, &mut created);
        let mock = async {
            let open = packet(&mut server).await.unwrap();
            assert_eq!(open[0], OPEN);
            let mut handle = vec![];
            put_string(&mut handle, &(0..=255).collect::<Vec<u8>>());
            respond(&mut server, &open, HANDLE, &handle).await;
            for kind in [WRITE, FSETSTAT, CLOSE] {
                let request = packet(&mut server).await.unwrap();
                assert_eq!(request[0], kind);
                assert!(request[5..].starts_with(&handle));
                respond(&mut server, &request, STATUS, &[0; 4]).await;
            }
        };
        let (result, ()) = tokio::join!(upload, mock);
        result.unwrap();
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
            assert_eq!(&open[open.len() - 8..open.len() - 4], &[0, 0, 0, 0x2a]);
            respond(&mut server, &open, STATUS, &[0, 0, 0, 4]).await;
        };
        let mut created = None;
        let (upload, ()) = tokio::join!(
            wire.upload("/taken", vec![0; FILE_SIZE], 0, 1, 2, &mut created),
            mock
        );
        assert!(upload.is_err());
        assert!(created.is_none());
        drop(wire);
        assert!(packet(&mut server).await.is_err());
    }

    #[tokio::test]
    async fn failed_write_closes_without_deleting_by_path() {
        let (wire, mut server) = fixture().await;
        let mock = async {
            let open = packet(&mut server).await.unwrap();
            let handle = [0, 0, 0, 2, 0xff, 0];
            respond(&mut server, &open, HANDLE, &handle).await;
            for (index, kind) in [WRITE, WRITE, FSETSTAT, CLOSE].into_iter().enumerate() {
                let request = packet(&mut server).await.unwrap();
                assert_eq!(request[0], kind);
                assert!(request[5..].starts_with(&handle));
                respond(
                    &mut server,
                    &request,
                    STATUS,
                    &[0, 0, 0, if index == 0 { 4 } else { 0 }],
                )
                .await;
            }
        };
        let mut created = None;
        let (upload, ()) = tokio::join!(
            wire.upload("/temp", vec![0; FILE_SIZE], 0, 1, 2, &mut created),
            mock
        );
        assert!(upload.is_err());
        assert_eq!(created.unwrap().len(), 32);
        drop(wire);
        assert!(packet(&mut server).await.is_err());
    }

    #[tokio::test]
    async fn private_stage_mkdir_and_rmdir() {
        let (wire, mut server) = fixture().await;
        let mock = async {
            for kind in [MKDIR, RMDIR] {
                let request = packet(&mut server).await.unwrap();
                assert_eq!(request[0], kind);
                let mut body = &request[5..];
                assert_eq!(string(&mut body).unwrap(), b"/private");
                if kind == MKDIR {
                    assert_eq!(number(&mut body).unwrap(), 4);
                    assert_eq!(number(&mut body).unwrap(), 0o700);
                }
                assert!(body.is_empty());
                respond(&mut server, &request, STATUS, &[0; 4]).await;
            }
        };
        let ops = async {
            wire.mkdir("/private").await.unwrap();
            wire.rmdir("/private").await.unwrap()
        };
        tokio::join!(ops, mock);
    }

    #[tokio::test]
    async fn verify_rejects_links_and_wrong_bytes() {
        let (wire, mut server) = fixture().await;
        let mock = async {
            for (mode, size) in [
                (0o040700, 0),
                (0o120777, 0),
                (0o120777, 2),
                (0o040700, 2),
                (0o100600, 0),
                (0o100600, 2),
                (0o100600, 2),
            ] {
                let stat = packet(&mut server).await.unwrap();
                assert_eq!(stat[0], LSTAT);
                let mut attrs = vec![];
                for field in [7, 0, size, 501, 20, mode] {
                    put_u32(&mut attrs, field);
                }
                respond(&mut server, &stat, ATTRS, &attrs).await;
                if mode != 0o100600 || size == 0 {
                    continue;
                }
                let req = packet(&mut server).await.unwrap();
                assert_eq!(req[0], OPEN);
                let handle = [0, 0, 0, 1, 0xff];
                respond(&mut server, &req, HANDLE, &handle).await;
                let req = packet(&mut server).await.unwrap();
                assert_eq!(req[0], READ);
                let close = packet(&mut server).await.unwrap();
                assert_eq!(close[0], CLOSE);
                respond(&mut server, &close, STATUS, &[0; 4]).await;
                respond(&mut server, &req, DATA, &[0, 0, 0, 2, 1, 2]).await;
            }
        };
        async fn verify(wire: &Wire, path: &str, bytes: &[u8]) -> Result<bool> {
            wire.verify(path, bytes, wire.lstat(path).await?).await
        }
        let ops = async {
            assert!(wire.is_dir("/dir").await.unwrap());
            assert!(!wire.is_dir("/link").await.unwrap());
            assert!(!verify(&wire, "/link", &[1, 2]).await.unwrap());
            assert!(!verify(&wire, "/dir", &[1, 2]).await.unwrap());
            assert!(!verify(&wire, "/empty", &[]).await.unwrap());
            assert!(!verify(&wire, "/replaced", &[1, 3]).await.unwrap());
            assert!(verify(&wire, "/owned", &[1, 2]).await.unwrap());
        };
        tokio::join!(ops, mock);
    }
}
