//! Isolated next-stage building blocks for large ZIP report contents.
//! Not wired into any default. The authenticated reader must search for this
//! range with a streaming JSON parser; byte substring matching is not valid.
use std::io::{self, Read, Seek, SeekFrom};
use std::ops::Range;

#[path = "replay_files_zip_verified_pages.rs"]
mod pages;
#[path = "replay_files_zip_bounded_original.rs"]
mod authentication;
#[path = "replay_files_zip_payload_span.rs"]
mod spans;

/// Isolated closed candidate: one owned immutable backing stream, original SHA
/// first. Only expose a uniquely identified JSON object as bounded pages.
/// A None result delegates to untouched legacy handling, never native success.
pub(super) fn authenticated_view<R: Read + Seek>(
    mut reader: R,
    file_len: u64,
    checksum: &str,
) -> io::Result<Option<LargeZipPayload<R>>> {
    reader.seek(SeekFrom::Start(0))?;
    authentication::read_bounded_original(&mut reader, checksum)?;
    if reader.stream_position()? != file_len {
        return Ok(None);
    }
    let span = match spans::locate_payload(&mut reader, file_len) {
        Ok(spans::PayloadSpan::UniqueObject(span)) => span,
        Ok(spans::PayloadSpan::Compatibility) => return Ok(None),
        Err(error) if error.kind() == io::ErrorKind::InvalidData => return Ok(None),
        Err(error) => return Err(error),
    };
    LargeZipPayload::from_authenticated_object(reader, file_len, span).map(Some)
}

/// For a meaningful payload, keep its exact bytes out of the FFI descriptor.
/// Prefix/suffix are bounded independently of the payload's extent.
pub(super) fn authenticated_skeleton<R: Read + Seek>(
    mut reader: R, length: u64, sha: &str,
) -> io::Result<Option<(Vec<u8>, LargeZipPayload<R>)>> {
    const CP: u64 = 1024 * 1024;
    const PLACEHOLDER: &[u8] = br#"{"paged":true}"#;
    reader.seek(SeekFrom::Start(0))?;
    authentication::read_bounded_original(&mut reader, sha)?;
    if reader.stream_position()? != length {
        return Ok(None);
    }
    let span = match spans::locate_payload(&mut reader, length) {
        Ok(spans::PayloadSpan::UniqueObject(span)) if span.end - span.start > CP => span,
        Ok(_) => return Ok(None),
        Err(error) if error.kind() == io::ErrorKind::InvalidData => return Ok(None),
        Err(error) => return Err(error),
    };
    let suffix = length - span.end;
    if span.start + suffix + PLACEHOLDER.len() as u64 > CP {
        return Ok(None);
    }
    let mut skeleton = vec![0u8; span.start as usize];
    reader.seek(SeekFrom::Start(0))?;
    reader.read_exact(&mut skeleton)?;
    skeleton.extend_from_slice(PLACEHOLDER);
    let offset = skeleton.len();
    skeleton.resize(offset + suffix as usize, 0);
    reader.seek(SeekFrom::Start(span.end))?;
    reader.read_exact(&mut skeleton[offset..])?;
    let pages = LargeZipPayload::from_authenticated_object(reader, length, span)?;
    Ok(Some((skeleton, pages)))
}

pub(super) struct LargeZipPayload<R> {
    pages: pages::ReadOnlyReportPages<R>,
    pub(super) byte_length: u64,
}

impl<R: Read + Seek> LargeZipPayload<R> {
    pub(super) fn from_authenticated_object(
        reader: R,
        file_length: u64,
        unique_payload_object: Range<u64>,
    ) -> io::Result<Self> {
        let byte_length = unique_payload_object.end.checked_sub(unique_payload_object.start)
            .filter(|n| *n >= 2)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "Invalid payload object"))?;
        let mut pages = pages::ReadOnlyReportPages::from_verified_span(
            reader, file_length, unique_payload_object,
        )?;
        if pages.read_page(0, 1)? != b"{" || pages.read_page(byte_length - 1, 1)? != b"}" {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "Invalid payload object"));
        }
        Ok(Self { pages, byte_length })
    }

    pub(super) fn original_bytes(&mut self, start: u64, max: usize) -> io::Result<Vec<u8>> {
        self.pages.read_page(start, max)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn digest_error_precedes_syntax_or_legacy_fallback() {
        use sha2::{Digest, Sha256};
        let broken = br#"{"sourcePayload":{"a":}"#;
        let error = authenticated_view(
            Cursor::new(&broken[..]), broken.len() as u64, &"0".repeat(64),
        ).err().unwrap();
        assert_eq!(error.to_string(), "回放报文校验失败");
        let digest = format!("{:x}", Sha256::digest(broken));
        assert!(authenticated_view(
            Cursor::new(&broken[..]), broken.len() as u64, &digest,
        ).unwrap().is_none());
    }

    #[test]
    fn preserves_large_payload_bytes_including_number_and_string_lexemes() {
        let prefix = br#"{"sourcePayload":"#;
        let mut payload = br#"{"value":1.20e-3,"text":"#.to_vec();
        payload.push(b'"');
        payload.extend_from_slice("雪".repeat(400_000).as_bytes());
        payload.extend_from_slice(br#""}"#);
        let mut wire = prefix.to_vec();
        wire.extend_from_slice(&payload);
        wire.push(b'}');
        let range = prefix.len() as u64..(prefix.len() + payload.len()) as u64;
        let mut view = LargeZipPayload::from_authenticated_object(
            Cursor::new(&wire), wire.len() as u64, range,
        ).unwrap();
        assert!(view.byte_length > 1024 * 1024);
        let mut actual = Vec::new();
        while (actual.len() as u64) < view.byte_length {
            actual.extend(view.original_bytes(actual.len() as u64, 64 * 1024).unwrap());
        }
        assert_eq!(actual, payload);
    }
}


/// Read-only exact bytes of the original report, independent of whether its
/// source supports a typed Rust projection. An owned handle is held after
/// verifying the complete original digest, prior to any JSON decoding.
pub(super) struct RawZipOriginal<R> {
    pages: pages::ReadOnlyReportPages<R>,
    len: u64,
    offset: u64,
}

impl<R: Read + Seek> RawZipOriginal<R> {
    pub(super) fn authenticate(mut reader: R, len: u64, checksum: &str) -> io::Result<Self> {
        reader.seek(SeekFrom::Start(0))?;
        authentication::read_bounded_original(&mut reader, checksum)?;
        if reader.stream_position()? != len {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "回放报文校验失败"));
        }
        let pages = pages::ReadOnlyReportPages::from_verified_span(reader, len, 0..len)?;
        Ok(Self { pages, len, offset: 0 })
    }

    pub(super) fn next(&mut self, offset: u64) -> io::Result<(Vec<u8>, bool)> {
        if offset != self.offset || offset >= self.len {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "Invalid ZIP report page"));
        }
        let page = self.pages.read_page(offset, 64 * 1024)?;
        self.offset += page.len() as u64;
        Ok((page, self.offset == self.len))
    }
}
