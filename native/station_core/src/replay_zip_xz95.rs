//! Private ABI witness for the pinned, statically linked 5.8.5 replay decoder.
type Policy = extern "C" fn(u32, u32, u64, u64, u64, u64) -> u32;
unsafe extern "C" {
    fn rq_lzma_replay_stream_decoder(
        stream: *mut liblzma_sys::lzma_stream, memlimit: u64, policy: Policy,
    ) -> liblzma_sys::lzma_ret;
}
extern "C" fn archive46_policy(check: u32, count: u32, a: u64, b: u64, _: u64, _: u64) -> u32 {
    u32::from(matches!(check, 0 | 1 | 4 | 10)
        && (matches!((count, a), (1, 0x21))
            || matches!((count, a, b), (2, 0x04, 0x21))))
}
/// Caller must provide a live, initialized liblzma stream.
pub(super) unsafe fn begin(stream: *mut liblzma_sys::lzma_stream, memlimit: u64) -> liblzma_sys::lzma_ret {
    unsafe { rq_lzma_replay_stream_decoder(stream, memlimit, archive46_policy) }
}

use std::{io::{self, BufRead, Read}, mem, ptr};
use liblzma_sys as sys;
const MAX_MEMORY: u64 = 272 * 1024 * 1024;

pub(super) struct Decoder<R> {
    raw: R,
    stream: sys::lzma_stream,
    ended: bool,
}
fn invalid(code: sys::lzma_ret) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, format!("回放 XZ 校验或解码失败 ({code})"))
}
pub(super) fn decoder<R: BufRead>(raw: R) -> io::Result<Decoder<R>> {
    // SAFETY: the documented LZMA_STREAM_INIT is all zeros/null and the
    // only policy callback is CPU-local Rust, cannot panic, and captures nothing.
    let mut owner = Decoder { raw, stream: unsafe { mem::zeroed() }, ended: false };
    let code = unsafe { begin(&mut owner.stream, MAX_MEMORY) };
    if code != sys::LZMA_OK { return Err(invalid(code)); }
    Ok(owner)
}
impl<R> Drop for Decoder<R> {
    fn drop(&mut self) {
        // SAFETY: this owner has sole ownership of the default-allocated stream.
        unsafe { sys::lzma_end(&mut self.stream) }
    }
}
impl<R: BufRead> Read for Decoder<R> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        if out.is_empty() || self.ended { return Ok(0); }
        loop {
            let input = self.raw.fill_buf()?;
            let input_len = input.len();
            let eof = input.is_empty();
            self.stream.next_in = if eof { ptr::null() } else { input.as_ptr() };
            self.stream.avail_in = input_len;
            self.stream.next_out = out.as_mut_ptr();
            self.stream.avail_out = out.len();
            // SAFETY: valid borrowed input/output for this single call, with
            // their live lengths; code updates the availability fields.
            let step = unsafe { sys::lzma_code(&mut self.stream, if eof { sys::LZMA_FINISH } else { sys::LZMA_RUN }) };
            let consumed = input_len - self.stream.avail_in;
            let wrote = out.len() - self.stream.avail_out;
            self.stream.next_in = ptr::null();
            self.stream.next_out = ptr::null_mut();
            self.stream.avail_in = 0;
            self.stream.avail_out = 0;
            self.raw.consume(consumed);
            match step {
                sys::LZMA_STREAM_END => { self.ended = true; return Ok(wrote); }
                sys::LZMA_OK if wrote != 0 => return Ok(wrote),
                sys::LZMA_OK if consumed != 0 => (),
                _ => return Err(invalid(step)),
            }
        }
    }
}
