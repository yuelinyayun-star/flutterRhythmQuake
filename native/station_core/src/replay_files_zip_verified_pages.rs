//! Isolated building block for larger ZIP sourcePayload views.
//! Not registered with the owner or compiled by the current acceptance build.
use std::io::{self, Read, Seek, SeekFrom};
use std::ops::Range;

const MAX_MEMBER: u64 = 128 * 1024 * 1024;
const MAX_PAGE: usize = 64 * 1024;

pub(super) struct ReadOnlyReportPages<R> {
    reader: R,
    span: Range<u64>,
}

impl<R: Read + Seek> ReadOnlyReportPages<R> {
    /// The eventual owner will create this only from the bounds of the
    /// verified payload inside its own immutable scratch file handle.
    pub(super) fn from_verified_span(reader: R, file_len: u64, span: Range<u64>) -> io::Result<Self> {
        if file_len > MAX_MEMBER || span.start > span.end || span.end > file_len {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "Invalid report span"));
        }
        Ok(Self { reader, span })
    }

    pub(super) fn read_page(&mut self, offset: u64, limit: usize) -> io::Result<Vec<u8>> {
        let size = self.span.end - self.span.start;
        if limit == 0 || limit > MAX_PAGE || offset > size {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "Invalid report page"));
        }
        let n = (size - offset).min(limit as u64) as usize;
        let mut output = vec![0u8; n];
        self.reader.seek(SeekFrom::Start(self.span.start + offset))?;
        self.reader.read_exact(&mut output)?;
        Ok(output)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn bounded_pages_preserve_utf8_bytes_without_exposing_neighbors() {
        let prefix = b"header:";
        let mut data = prefix.to_vec();
        let mut payload = vec![b'a'; MAX_PAGE - 1];
        payload.extend_from_slice("雪".as_bytes());
        data.extend_from_slice(&payload);
        data.extend_from_slice(b":tail");
        let end = (prefix.len() + payload.len()) as u64;
        let mut reader = ReadOnlyReportPages::from_verified_span(
            Cursor::new(&data), data.len() as u64, prefix.len() as u64..end,
        ).unwrap();
        assert!(reader.read_page(0, MAX_PAGE + 1).is_err());
        let mut reconstructed = reader.read_page(0, MAX_PAGE).unwrap();
        reconstructed.extend(reader.read_page(MAX_PAGE as u64, MAX_PAGE).unwrap());
        assert_eq!(reconstructed, payload);
        assert!(reader.read_page(payload.len() as u64, MAX_PAGE).unwrap().is_empty());
    }

    #[test]
    fn truncated_backing_data_fails_instead_of_returning_partial_page() {
        let reader = Cursor::new(b"old");
        let mut view = ReadOnlyReportPages::from_verified_span(reader, 8, 0..8).unwrap();
        assert_eq!(view.read_page(0, 8).unwrap_err().kind(), io::ErrorKind::UnexpectedEof);
    }
}
