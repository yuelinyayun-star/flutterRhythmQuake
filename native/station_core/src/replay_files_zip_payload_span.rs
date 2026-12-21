//! Standalone scanner for already-authenticated ZIP originals. Not wired.
use serde::Deserialize;
use serde_json::Deserializer;
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom};
use std::ops::Range;

const MAX_FILE: u64 = 128 * 1024 * 1024;
const KEY_LIMIT: usize = 4096;

#[derive(Debug, PartialEq)]
pub(super) enum PayloadSpan {
    UniqueObject(Range<u64>),
    Compatibility,
}

fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "Invalid saved report JSON")
}

struct Cursor<R> {
    input: BufReader<R>,
    at: u64,
}
impl<R: Read> Cursor<R> {
    fn get(&mut self) -> io::Result<Option<u8>> {
        let next = self.input.fill_buf()?.first().copied();
        if next.is_some() {
            self.input.consume(1);
            self.at += 1;
        }
        Ok(next)
    }
    fn peek(&mut self) -> io::Result<Option<u8>> {
        Ok(self.input.fill_buf()?.first().copied())
    }
    fn ws(&mut self) -> io::Result<()> {
        while matches!(self.peek()?, Some(b' ' | b'\t' | b'\r' | b'\n')) {
            self.get()?;
        }
        Ok(())
    }
    fn string(&mut self, mut key: Option<&mut Vec<u8>>) -> io::Result<()> {
        if self.get()? != Some(b'"') {
            return Err(invalid());
        }
        if let Some(buf) = key.as_mut() {
            buf.push(b'"');
        }
        let mut escaped = false;
        loop {
            let byte = self.get()?.ok_or_else(invalid)?;
            if let Some(buf) = key.as_mut() {
                if buf.len() <= KEY_LIMIT {
                    buf.push(byte);
                }
            }
            if !escaped && byte == b'"' {
                return Ok(());
            }
            escaped = !escaped && byte == b'\\';
        }
    }
    fn value(&mut self) -> io::Result<()> {
        match self.peek()? {
            Some(b'"') => self.string(None),
            Some(b'{' | b'[') => {
                self.get()?;
                let mut depth = 1;
                while depth != 0 {
                    match self.peek()?.ok_or_else(invalid)? {
                        b'"' => self.string(None)?,
                        b'{' | b'[' => { self.get()?; depth += 1; }
                        b'}' | b']' => { self.get()?; depth -= 1; }
                        _ => { self.get()?; }
                    }
                }
                Ok(())
            }
            _ => {
                while let Some(b) = self.peek()? {
                    if matches!(b, b',' | b'}' | b']' | b' ' | b'\r' | b'\n' | b'\t') {
                        break;
                    }
                    self.get()?;
                }
                Ok(())
            }
        }
    }
}

/// Verifies JSON as a whole, then scans byte boundaries using the same
/// authenticated immutable handle. This neither accepts duplicate payload
/// keys nor substitutes new semantics; return Compatibility for legacy.
pub(super) fn locate_payload<R: Read + Seek>(file: &mut R, verified_len: u64) -> io::Result<PayloadSpan> {
    if verified_len > MAX_FILE {
        return Ok(PayloadSpan::Compatibility);
    }
    file.seek(SeekFrom::Start(0))?;
    let mut de = Deserializer::from_reader(BufReader::new((&mut *file).take(verified_len)));
    serde::de::IgnoredAny::deserialize(&mut de).map_err(|_| invalid())?;
    de.end().map_err(|_| invalid())?;
    drop(de);
    // A second pass only over the authenticated owned handle, never reopening
    // a path. Caller must enforce SHA before interpreting either result.
    file.seek(SeekFrom::Start(0))?;
    let mut scan = Cursor { input: BufReader::new(file.take(verified_len)), at: 0 };
    scan.ws()?;
    if scan.get()? != Some(b'{') {
        return Ok(PayloadSpan::Compatibility);
    }
    let mut seen_payload = false;
    let mut payload = None;
    loop {
        scan.ws()?;
        if scan.peek()? == Some(b'}') {
            break;
        }
        let mut key = Vec::new();
        scan.string(Some(&mut key))?;
        if key.len() > KEY_LIMIT {
            return Ok(PayloadSpan::Compatibility);
        }
        let key: String = serde_json::from_slice(&key).map_err(|_| invalid())?;
        scan.ws()?;
        if scan.get()? != Some(b':') {
            return Err(invalid());
        }
        scan.ws()?;
        let start = scan.at;
        let object = scan.peek()? == Some(b'{');
        scan.value()?;
        if key == "sourcePayload" {
            if seen_payload {
                return Ok(PayloadSpan::Compatibility);
            }
            seen_payload = true;
            if object {
                payload = Some(start..scan.at);
            }
        }
        scan.ws()?;
        match scan.peek()? {
            Some(b',') => { scan.get()?; }
            Some(b'}') => break,
            _ => return Err(invalid()),
        }
    }
    Ok(payload.map_or(PayloadSpan::Compatibility, PayloadSpan::UniqueObject))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn boundary_payload_preserves_original_json_lexemes_and_spans() {
        for count in [1024 * 1024 - 1, 1024 * 1024, 1024 * 1024 + 1] {
            let mut bytes = br#"{"source\u0050ayload":"#.to_vec();
            let first = bytes.len();
            bytes.extend_from_slice(br#"{"s":"\u96ea \\ \" { } "#);
            bytes.extend(std::iter::repeat_n(b'x', count));
            bytes.extend_from_slice(br#"","v":1e-3}"#);
            let end = bytes.len();
            bytes.extend_from_slice(br#", "after":true}"#);
            assert_eq!(locate_payload(&mut io::Cursor::new(&bytes), bytes.len() as u64).unwrap(),
                PayloadSpan::UniqueObject(first as u64..end as u64));
        }
    }

    #[test]
    fn duplicate_decoded_payload_key_stays_legacy_and_malformed_has_no_span() {
        let duplicate = br#"{"sourcePayload":{"a":1},"source\u0050ayload":{"a":2}}"#;
        assert_eq!(locate_payload(&mut io::Cursor::new(&duplicate[..]), duplicate.len() as u64).unwrap(),
            PayloadSpan::Compatibility);
        let invalid = br#"{"sourcePayload":{"a":1"#;
        assert!(locate_payload(&mut io::Cursor::new(&invalid[..]), invalid.len() as u64).is_err());
    }
}
