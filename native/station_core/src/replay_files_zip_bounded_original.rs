//! Private, unconnected preparation for bounded Windows ZIP original-body reads.
//! Does not change the ZIP entry point or add a native operation.
use sha2::{Digest, Sha256};
use std::io::{self, Read};

pub(super) enum BoundedZipOriginal {
    Document(Vec<u8>),
    NeedsLargerProjection,
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn json_space(byte: u8) -> bool {
    matches!(byte, b' ' | b'\r' | b'\n' | b'\t')
}

/// Digest exactly the original bytes before handing a bounded candidate to a
/// parser. Only outer JSON whitespace is elided; if the actual document
/// exceeds the existing projector's cap, do not report native completion.
pub(super) fn read_bounded_original(
    reader: impl Read,
    expected_sha: &str,
) -> io::Result<BoundedZipOriginal> {
    const FILE_LIMIT: u64 = 128 * 1024 * 1024;
    const PROJECTION_LIMIT: usize = 1024 * 1024;
    let mut reader = reader.take(FILE_LIMIT + 1);
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 32768];
    let mut total = 0u64;
    let mut body = Vec::<u8>::new();
    let mut started = false;
    let mut exceeded = false;
    let mut significant_end = 0usize;
    let mut pending = 0usize;
    loop {
        let n = reader.read(&mut buf)?;
        if n == 0 {
            break;
        }
        total += n as u64;
        if total > FILE_LIMIT {
            return Err(invalid("回放文件过大"));
        }
        hasher.update(&buf[..n]);
        if exceeded {
            continue;
        }
        for &b in &buf[..n] {
            if json_space(b) {
                if started {
                    pending += 1;
                    if body.len() < PROJECTION_LIMIT {
                        body.push(b);
                    }
                }
                continue;
            }
            if significant_end + pending + 1 > PROJECTION_LIMIT {
                exceeded = true;
                break;
            }
            started = true;
            pending = 0;
            body.push(b);
            significant_end = body.len();
        }
    }
    if format!("{:x}", hasher.finalize()) != expected_sha {
        return Err(invalid("回放报文校验失败"));
    }
    if exceeded {
        return Ok(BoundedZipOriginal::NeedsLargerProjection);
    }
    body.truncate(significant_end);
    Ok(BoundedZipOriginal::Document(body))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn hash(data: &[u8]) -> String {
        format!("{:x}", Sha256::digest(data))
    }

    #[test]
    fn validates_exact_bytes_before_exposing_document() {
        let json = br#"{"report":"normal  spaces"}"#;
        let mut padded = vec![b' '; 17];
        padded.extend_from_slice(json);
        padded.resize(1024 * 1024 + 1, b'\t');
        let actual = read_bounded_original(&padded[..], &hash(&padded)).unwrap();
        assert!(matches!(actual, BoundedZipOriginal::Document(data) if data == json));
        padded[17] = b'!';
        assert_eq!(
            read_bounded_original(&padded[..], &"0".repeat(64)).err().unwrap().to_string(),
            "回放报文校验失败"
        );
    }

    #[test]
    fn does_not_certify_large_meaningful_content() {
        let mut body = br#"{"sourcePayload":{"ordinary":""#.to_vec();
        body.resize(1024 * 1024 + 1, b'x');
        body.extend_from_slice(br#""}}"#);
        assert!(matches!(
            read_bounded_original(&body[..], &hash(&body)).unwrap(),
            BoundedZipOriginal::NeedsLargerProjection,
        ));
    }
}
