//! Isolated op50 legacy ZIP body for admitted 12/14/93 profiles only.
use bzip2::bufread::BzDecoder;
use crc32fast::Hasher as Crc32;
use lzma_rust2::LzmaReader;
use sha2::{Digest, Sha256};
use std::io::{self, BufRead, BufReader, Read, Write};

const ENTRY_MAX: u64 = 128 * 1024 * 1024;
// 128-MiB effective history + maximum pinned literal probability model
 // (lc+lp<=12, (2*0x300)<<12 bytes) + fixed reader overhead.
const LZMA_STORAGE_KIB: u32 = 128 * 1024 + 6 * 1024 + 16;
const CHUNK: usize = 64 * 1024;

pub struct EntryMeta {
    pub method: u16, pub compressed_size: u64, pub expanded_size: u64,
    pub crc32: u32, pub original_sha256: Option<[u8; 32]>,
}
#[derive(Debug)]
pub enum CodecError { Io(io::Error), OutsideOrdinaryShape, InvalidBody }
impl From<io::Error> for CodecError { fn from(e: io::Error) -> Self { Self::Io(e) } }
type Result<T> = std::result::Result<T, CodecError>;

/// Four-byte read-ahead is replayed into the same stream type.
struct Front<R> { inner: R, prefix: [u8; 4], at: usize, end: usize }
impl<R: BufRead> Front<R> {
    fn new(inner: R) -> Self { Self { inner, prefix: [0; 4], at: 0, end: 0 } }
    fn refill_prefix(&mut self) -> io::Result<()> {
        let mut bytes = [0; 4]; let mut n = 0;
        while n < bytes.len() {
            let read = self.read(&mut bytes[n..])?;
            if read == 0 { break; }
            n += read;
        }
        self.prefix = bytes; self.at = 0; self.end = n;
        Ok(())
    }
    // A partial matching magic is an attempted but truncated next member in Dart.
    fn bzip_next(&mut self) -> io::Result<bool> {
        self.refill_prefix()?;
        let head = &self.prefix[..self.end];
        if head.is_empty() { return Ok(false); }
        if head.len() < 4 && b"BZh".starts_with(head) {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "truncated Bzip2 member"));
        }
        Ok(bzip_prefix(head))
    }
}
impl<R: BufRead> Read for Front<R> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        let bytes = self.fill_buf()?;
        let n = bytes.len().min(out.len());
        out[..n].copy_from_slice(&bytes[..n]);
        self.consume(n);
        Ok(n)
    }
}
impl<R: BufRead> BufRead for Front<R> {
    fn fill_buf(&mut self) -> io::Result<&[u8]> {
        if self.at < self.end { Ok(&self.prefix[self.at..self.end]) }
        else { self.inner.fill_buf() }
    }
    fn consume(&mut self, n: usize) {
        if self.at < self.end { self.at += n; }
        else { self.inner.consume(n); }
    }
}
struct ArchiveBzip<R: BufRead> { part: Option<BzDecoder<Front<R>>> }
impl<R: BufRead> ArchiveBzip<R> {
    fn new(input: R) -> Result<Self> {
        let mut front = Front::new(input);
        if !front.bzip_next()? { return Err(CodecError::InvalidBody); }
        Ok(Self { part: Some(BzDecoder::new(front)) })
    }
}
impl<R: BufRead> Read for ArchiveBzip<R> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        if out.is_empty() { return Ok(0); }
        while let Some(ref mut part) = self.part {
            let n = part.read(out)?;
            if n != 0 { return Ok(n); }
            let Some(complete) = self.part.take() else { return Ok(0); };
            let mut front = complete.into_inner();
            if front.bzip_next()? { self.part = Some(BzDecoder::new(front)); }
        }
        Ok(0)
    }
}
fn bzip_prefix(bytes: &[u8]) -> bool {
    bytes.len() >= 4 && &bytes[..3] == b"BZh" && (b'1'..=b'9').contains(&bytes[3])
}

struct LzmaHeader { properties: u16, byte: u8, declared_dictionary: u32 }
fn lzma_header(wire: &mut impl Read, compressed: u64, expanded: u64) -> Result<Option<LzmaHeader>> {
    if compressed < 9 { return Err(CodecError::InvalidBody); }
    let mut prefix = [0u8; 9];
    wire.read_exact(&mut prefix)?;
    let properties = u16::from_le_bytes([prefix[2], prefix[3]]);
    if properties < 5 { return Err(CodecError::InvalidBody); }
    if u64::from(properties) + 4 > compressed { return Err(CodecError::InvalidBody); }
    let byte = prefix[4];
    let declared = u32::from_le_bytes([prefix[5], prefix[6], prefix[7], prefix[8]]).max(4096);
    // Archive accepts the full u32 declaration, enforces distance < declared,
    // and allocates history while producing at most expanded bytes. No preset
    // dictionary: distances beyond the whole plaintext cannot occur.
    if byte >= 225 { return Err(CodecError::InvalidBody); }
    if expanded > ENTRY_MAX { return Err(CodecError::OutsideOrdinaryShape); }
    let plaintext_history = (expanded as u32).max(4096);
    // The opt-in constructor enforces declared distance independently of rounding.
    let dictionary = declared.min(plaintext_history);
    if !lzma_rust2::lzma_get_memory_usage_by_props(dictionary, byte)
        .is_ok_and(|need| need <= LZMA_STORAGE_KIB)
    { return Ok(None); }
    Ok(Some(LzmaHeader { properties, byte, declared_dictionary: declared }))
}

/// The existing checked ZIP parser bounds raw bytes to the central-directory
/// compressed extent. Only magic is peeked; every later frame and skippable
/// span is consumed by the mature streaming decoder under the original
/// 128-MiB Zstd window gate and the existing expanded-entry budget.
#[cfg(feature = "replay-zip-xz95-next")]
#[path = "replay_zip_xz95.rs"]
mod xz95;

pub fn ordinary_profile(raw: impl Read, method: u16, compressed: u64, expanded: u64) -> Result<bool> {
    #[cfg(feature = "replay-zip-xz95-next")]
    if method == 95 { return Ok(expanded <= ENTRY_MAX); }
    if expanded > ENTRY_MAX { return Err(CodecError::OutsideOrdinaryShape); }
    let mut input = raw.take(compressed);
    match method {
        12 => {
            // Archive's first stream is mandatory: _decodeStream returns
            // false on bad magic; ZipFile turns false into ArchiveException.
            // Non-matching bytes are ignored only after one complete stream.
            if compressed < 4 { return Err(CodecError::InvalidBody); }
            let mut header = [0u8; 4]; input.read_exact(&mut header)?;
            if !bzip_prefix(&header) { return Err(CodecError::InvalidBody); }
            Ok(true)
        }
        14 => Ok(lzma_header(&mut input, compressed, expanded)?.is_some()),
        93 => {
            // Old Zstd rejects empty, short and non-frame input; a recognized
            // skippable frame can still legitimately expand to zero bytes.
            if compressed < 4 { return Err(CodecError::InvalidBody); }
            let mut header = [0u8; 4]; input.read_exact(&mut header)?;
            let magic = u32::from_le_bytes(header);
            if magic != 0xFD2F_B528 && !(0x184D_2A50..=0x184D_2A5F).contains(&magic) {
                return Err(CodecError::InvalidBody);
            }
            Ok(true)
        }
        _ => Ok(false),
    }
}

pub fn decode<R: Read, W: Write>(raw: R, output: &mut W, meta: EntryMeta) -> Result<()> {
    if meta.expanded_size > ENTRY_MAX {
        return Err(CodecError::OutsideOrdinaryShape);
    }
    let mut wire = BufReader::with_capacity(CHUNK, raw.take(meta.compressed_size));
    let mut decoder: Box<dyn Read + '_> = match meta.method {
        #[cfg(feature = "replay-zip-xz95-next")]
        95 => Box::new(xz95::decoder(&mut wire)?),
        12 => Box::new(ArchiveBzip::new(&mut wire)?),
        14 => {
            let h = lzma_header(&mut wire, meta.compressed_size, meta.expanded_size)?
                .ok_or(CodecError::OutsideOrdinaryShape)?;
            // Archive reads all declared property bytes but uses only the
            // first five for filters; consume the remainder without allocation.
            let mut extra = (&mut wire).take(u64::from(h.properties - 5));
            io::copy(&mut extra, &mut io::sink())?;
            if extra.limit() != 0 { return Err(CodecError::InvalidBody); }
            drop(extra);
            Box::new(LzmaReader::new_with_props_exact_distance(
                &mut wire, meta.expanded_size, h.byte, h.declared_dictionary,
            )?)
        }
        93 => {
            let mut z = zstd::stream::read::Decoder::with_buffer(&mut wire)?;
            z.window_log_max(27)?;
            Box::new(z)
        }
        _ => return Err(CodecError::OutsideOrdinaryShape),
    };
    let mut buffered = [0u8; CHUNK]; let mut crc = Crc32::new();
    let mut sha = Sha256::new(); let mut expanded = 0u64;
    loop {
        let available = (meta.expanded_size - expanded + 1).min(CHUNK as u64) as usize;
        let n = decoder.read(&mut buffered[..available])?;
        if n == 0 { break; }
        expanded += n as u64;
        if expanded > meta.expanded_size { return Err(CodecError::InvalidBody); }
        let data = &buffered[..n]; crc.update(data); sha.update(data); output.write_all(data)?;
    }
    #[cfg(feature = "replay-zip-xz95-next")]
    if meta.method == 95 {
        drop(decoder);
        // All XZ streams and legal padding must consume the entire declared
        // raw ZIP member, including when the underlying file is truncated.
        if !wire.fill_buf()?.is_empty() || wire.get_ref().limit() != 0 {
            return Err(CodecError::InvalidBody);
        }
    }
    if expanded != meta.expanded_size || crc.finalize() != meta.crc32 ||
        meta.original_sha256.is_some_and(|want| <[u8; 32]>::from(sha.finalize()) != want)
    { return Err(CodecError::InvalidBody); }
    Ok(())
}
