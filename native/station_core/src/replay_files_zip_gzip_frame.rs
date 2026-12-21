//! Verified GZIP station frame from an owned ZIP scratch directory.
use flate2::read::MultiGzDecoder;
use sha2::{Digest, Sha256};
use std::io::{self, Read, Seek, SeekFrom};

const LIMIT: usize = 128 * 1024 * 1024;
const PAGE: usize = 1024 * 1024;

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

enum Source<R> {
    Expanded(Vec<u8>),
    Legacy(R),
}
pub(super) struct GzipFrame<R> {
    source: Source<R>,
    count: usize,
    next: usize,
}

impl<R: Read + Seek> GzipFrame<R> {
    pub(super) fn verify(mut original: R, digest: &str) -> io::Result<Self> {
        let mut buffer = [0; 64 * 1024];
        let mut hasher = Sha256::new();
        let mut original_bytes = 0_u64;
        // Existing format checks the original digest before interpreting any
        // GZIP bytes or reporting the stored/expanded size.
        loop {
            let n = original.read(&mut buffer)?;
            if n == 0 { break; }
            hasher.update(&buffer[..n]);
            original_bytes += n as u64;
        }
        if format!("{:x}", hasher.finalize()) != digest {
            return Err(invalid("测站帧校验失败"));
        }
        if original_bytes > LIMIT as u64 {
            return Err(invalid("回放文件过大"));
        }
        original.seek(SeekFrom::Start(0))?;
        let mut expanded = Vec::new();
        let result = MultiGzDecoder::new(&mut original)
            .take(LIMIT as u64 + 1)
            .read_to_end(&mut expanded);
        if expanded.len() > LIMIT {
            return Err(invalid("Station archive too large"));
        }
        // Dart's historical decoder has wider format semantics (e.g. zlib
        // wrapper and certain partial streams). Only fully validated standard
        // GZIP uses Rust's expansion. Give the old decoder the authenticated
        // original through the same pinned handle, not another path read.
        let (source, count) = match result {
            Ok(_) => {
                let count = expanded.len();
                (Source::Expanded(expanded), count)
            }
            Err(_) => (Source::Legacy(original), original_bytes as usize),
        };
        Ok(Self { source, count, next: 0 })
    }

    pub(super) fn descriptor(&self) -> (bool, usize) {
        (matches!(self.source, Source::Expanded(_)), self.count)
    }

    pub(super) fn page(&mut self, offset: usize) -> io::Result<(Vec<u8>, bool)> {
        if offset != self.next || offset >= self.count {
            return Err(invalid("Invalid ZIP station frame page"));
        }
        let end = self.count.min(offset.saturating_add(PAGE));
        let bytes = match &mut self.source {
            Source::Expanded(bytes) => bytes[offset..end].to_vec(),
            Source::Legacy(original) => {
                original.seek(SeekFrom::Start(offset as u64))?;
                let mut out = vec![0; end - offset];
                original.read_exact(&mut out)?;
                out
            }
        };
        self.next = end;
        Ok((bytes, end == self.count))
    }
}
