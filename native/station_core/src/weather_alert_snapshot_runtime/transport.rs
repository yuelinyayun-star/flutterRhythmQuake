//! Ordinary alarmMap HTTP GETs over the existing station-core reactor.
//! Redirects and timeout/application lifecycle belong to the weather owner.

use crate::http_transport;
use std::{ffi::CString, ptr, slice};
use url::{Position, Url};

pub(super) const USER_AGENT: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
const HEADERS: &str = concat!(
    "User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36\r\n",
    "Accept: application/json, text/plain, */*\r\n",
    "Accept-Encoding: gzip\r\n",
);
const ENDPOINT_PATH: &str = "/api/v1/traffic/alarm/alarmMap";
const MAX_REDIRECTS: usize = 5;
type Post = unsafe extern "C" fn(i64, *mut http_transport::DartObject) -> bool;

struct Transfer {
    id: u64,
    target: Url,
    followed: Vec<Url>,
    location: Option<String>,
    duplicate_location: bool,
    code: Option<u16>,
    expected_length: Option<Result<u64, ()>>,
    received_length: u64,
    body: Vec<u8>,
}
impl Drop for Transfer {
    fn drop(&mut self) {
        http_transport::rq_http_release(self.id);
    }
}

pub(super) struct Transport {
    entry: Url,
    loopback_only: bool,
    channel: i64,
    post: Post,
    client: u64,
    transfer: Option<Transfer>,
}

pub(super) struct Response {
    pub status: Option<u16>,
    pub body: Vec<u8>,
}

impl Transport {
    pub(super) fn new(loopback_port: u16, channel: i64, post: Post) -> Self {
        let entry = if loopback_port == 0 {
            format!("https://forecast.weather.com.cn{ENDPOINT_PATH}")
        } else {
            format!("http://127.0.0.1:{loopback_port}{ENDPOINT_PATH}")
        };
        Self {
            entry: Url::parse(&entry).expect("fixed alarmMap URL"),
            loopback_only: loopback_port != 0,
            channel,
            post,
            client: 0,
            transfer: None,
        }
    }

    pub(super) fn start(&mut self) -> bool {
        self.cancel();
        self.begin(self.entry.clone(), Vec::new())
    }

    pub(super) fn cancel(&mut self) {
        self.transfer.take(); // releases one HTTP reactor session
    }

    fn begin(&mut self, target: Url, followed: Vec<Url>) -> bool {
        let Some(host) = target
            .host_str()
            .map(|h| h.trim_start_matches('[').trim_end_matches(']'))
        else {
            return false;
        };
        let Some(port) = target.port_or_known_default() else {
            return false;
        };
        if target.scheme() != "http" && target.scheme() != "https"
            || target.username() != ""
            || target.password().is_some()
            || self.loopback_only
                && (host != "127.0.0.1"
                    || port != self.entry.port_or_known_default().unwrap()
                    || target.scheme() != "http")
        {
            return false;
        }
        if self.client == 0 {
            let agent = CString::new(USER_AGENT).unwrap();
            // SAFETY: existing native transport copies the C string synchronously.
            self.client = unsafe { http_transport::rq_http_client_open(agent.as_ptr().cast()) };
            if self.client == 0 {
                return false;
            }
        }
        let (Ok(host_str), Ok(path), Ok(headers)) = (
            CString::new(host),
            CString::new(&target[Position::BeforePath..Position::AfterQuery]),
            CString::new(HEADERS),
        ) else {
            return false;
        };
        let secure = target.scheme() == "https";
        let flags = u32::from(secure);
        #[cfg(windows)]
        let flags = flags | windows_proxy_flags(host, secure, self.loopback_only);
        // SAFETY: all strings are NUL-terminated and borrowed for the call;
        // the existing ABI copies them and the callback token is not a pointer.
        let id = unsafe {
            http_transport::rq_http_open(
                self.client,
                host_str.as_ptr().cast(),
                path.as_ptr().cast(),
                c"GET".as_ptr().cast(),
                headers.as_ptr().cast(),
                ptr::null(),
                0,
                u32::from(port),
                flags,
                self.channel,
                self.post,
            )
        };
        if id == 0 {
            return false;
        }
        self.transfer = Some(Transfer {
            id,
            target,
            followed,
            location: None,
            duplicate_location: false,
            code: None,
            expected_length: None,
            received_length: 0,
            body: Vec::new(),
        });
        true
    }

    pub(super) fn drain(&mut self) -> Option<Response> {
        let transfer = self.transfer.as_mut()?;
        let finished = loop {
            let (mut len, mut kind, mut code, mut chunk) = (0, 0, 0, ptr::null_mut());
            // SAFETY: all output pointers are valid for the call.
            let data = unsafe {
                http_transport::rq_http_take(
                    transfer.id,
                    &mut len,
                    &mut kind,
                    &mut code,
                    &mut chunk,
                )
            };
            if data.is_null() {
                return None;
            }
            // SAFETY: the ABI gives us len bytes owned by chunk until release.
            let bytes = unsafe { slice::from_raw_parts(data, len) };
            match kind {
                1 => {
                    if let Ok(headers) = std::str::from_utf8(bytes) {
                        let mut lines = headers.lines();
                        transfer.code = lines
                            .next()
                            .and_then(|line| line.split_ascii_whitespace().nth(1))
                            .and_then(|status| status.parse().ok());
                        // WinHTTP can expose a plain EOF for a short body.
                        // Reject it before it can look like malformed JSON,
                        // which the old list logic treats as a real empty snapshot.
                        let mut transfer_encoded = false;
                        let mut transport_decompressed = false;
                        for (key, value) in lines.filter_map(|line| line.split_once(':')) {
                            let value = value.trim();
                            if key.eq_ignore_ascii_case("location") {
                                transfer.duplicate_location |= transfer.location.is_some();
                                transfer.location = Some(value.to_owned());
                            } else if key.eq_ignore_ascii_case("content-length") {
                                let length = value.parse::<u64>().map_err(|_| ());
                                transfer.expected_length = Some(match transfer.expected_length {
                                    Some(existing) if existing != length => Err(()),
                                    _ => length,
                                });
                            } else if key.eq_ignore_ascii_case("transfer-encoding") {
                                transfer_encoded = true;
                            } else if cfg!(windows)
                                && key.eq_ignore_ascii_case("content-encoding")
                                && value == "gzip"
                            {
                                // Shared WinHTTP decoder preserves the compressed
                                // Content-Length in headers, but yields decoded chunks.
                                transport_decompressed = true;
                            }
                        }
                        if transfer_encoded || transport_decompressed {
                            transfer.expected_length = None;
                        }
                    }
                }
                // Same decompressed end-of-stream body the old Dart HTTP get
                // returns. Avoid keeping non-200 bodies that no consumer uses.
                2 => {
                    transfer.received_length = transfer.received_length.saturating_add(len as u64);
                    if transfer.code == Some(200) {
                        transfer.body.extend_from_slice(bytes);
                    }
                }
                _ => {}
            }
            // SAFETY: ownership was returned by rq_http_take and is released once.
            unsafe { http_transport::rq_http_chunk_release(chunk) };
            match kind {
                3 => break true,
                4 => break false,
                _ => {}
            }
        };
        let mut transfer = self.transfer.take().unwrap();
        let finished = finished
            && transfer.expected_length.is_none_or(|expected| {
                expected.is_ok_and(|length| length == transfer.received_length)
            });
        if finished && matches!(transfer.code, Some(301 | 302 | 303 | 307 | 308)) {
            if !transfer.duplicate_location && transfer.followed.len() < MAX_REDIRECTS {
                if let Some(mut destination) = transfer
                    .location
                    .as_ref()
                    .and_then(|location| transfer.target.join(location).ok())
                {
                    destination.set_fragment(None);
                    if !transfer.followed.contains(&destination) {
                        transfer.followed.push(destination.clone());
                        let followed = std::mem::take(&mut transfer.followed);
                        drop(transfer);
                        if self.begin(destination, followed) {
                            return None;
                        }
                        return Some(Response {
                            status: None,
                            body: vec![],
                        });
                    }
                }
            }
            return Some(Response {
                status: None,
                body: vec![],
            });
        }
        Some(Response {
            status: if finished { transfer.code } else { None },
            body: std::mem::take(&mut transfer.body),
        })
    }
}

impl Drop for Transport {
    fn drop(&mut self) {
        self.cancel();
        if self.client != 0 {
            http_transport::rq_http_client_close(self.client);
        }
    }
}

#[cfg(windows)]
fn windows_proxy_flags(host: &str, secure: bool, loopback_only: bool) -> u32 {
    // The old Dart IO path explicitly detects a per-scheme environment proxy,
    // not Windows PAC. Opt into the shared env route only for that setting.
    // Never select the shared transport's unrelated P-Alert TLS exception.
    if loopback_only || host == "palert.earth.sinica.edu.tw" {
        return 0;
    }
    let keys = if secure {
        ["https_proxy", "HTTPS_PROXY"]
    } else {
        ["http_proxy", "HTTP_PROXY"]
    };
    if keys
        .iter()
        .find_map(|key| std::env::var(key).ok())
        .is_some_and(|value| !value.is_empty())
    {
        8
    } else {
        0
    }
}
