//! Standard ZIP I/O for Windows and Android. The old codec path is explicit, not an error fallback.
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs::{self, File, OpenOptions},
    io::{self, BufReader, BufWriter, Read, Write},
    path::{Path, PathBuf},
};
use zip::{CompressionMethod, DateTime, System, ZipArchive, ZipWriter, write::FullFileOptions};

const MAX_ENTRY: u64 = 128 * 1024 * 1024;
const MAX_ARCHIVE: u64 = 64 * 1024 * 1024 * 1024;
const MAX_MEMBERS: usize = 1_001_001;
const BAD_MEMBER: &str = "回放压缩包含有无效路径或文件类型";
const BAD_CARDINALITY: &str = "回放压缩包包含重复文件或文件过多";
const BAD_BUDGET: &str = "回放解压大小超过限制";
const BAD_SIZE: &str = "回放文件大小不一致";
const BAD_SHA: &str = "回放文件校验失败";

#[derive(Debug)]
pub enum CandidateError {
    Rejected(&'static str),
    Zip(zip::result::ZipError),
    Io(io::Error),
}
impl From<io::Error> for CandidateError {
    fn from(value: io::Error) -> Self { Self::Io(value) }
}
impl From<zip::result::ZipError> for CandidateError {
    fn from(value: zip::result::ZipError) -> Self { Self::Zip(value) }
}
type Result<T> = std::result::Result<T, CandidateError>;

#[derive(Debug)]
enum Member<'a> {
    Manifest,
    Data { digest: &'a str, folder: &'static str },
}
fn member(name: &str) -> Result<Member<'_>> {
    if name == "manifest.json" { return Ok(Member::Manifest); }
    let rejected = || CandidateError::Rejected(BAD_MEMBER);
    let (folder, leaf) = name.split_once('/').ok_or_else(rejected)?;
    let (folder, stem, frame) = match folder {
        "reports" => ("reports", leaf.strip_suffix(".json").ok_or_else(rejected)?, false),
        "frames" => (
            "frames",
            leaf.strip_suffix(".json").or_else(|| leaf.strip_suffix(".json.gz")).ok_or_else(rejected)?,
            true,
        ),
        _ => return Err(rejected()),
    };
    let mut parts = stem.split('_');
    let prefix = parts.next().ok_or_else(rejected)?;
    if prefix.is_empty() || !prefix.bytes().all(|b| b.is_ascii_digit()) ||
        (!frame && prefix.len() != 4) {
        return Err(rejected());
    }
    if frame && !matches!(parts.next(), Some("nied" | "snet" | "kma" | "cwa" | "seisjs" | "palert" | "lpgm")) {
        return Err(rejected());
    }
    let digest = parts.next().ok_or_else(rejected)?;
    if parts.next().is_some() || digest.len() != 64 ||
        !digest.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {
        return Err(rejected());
    }
    Ok(Member::Data { digest, folder })
}

fn assert_budget(total: &mut u64, size: u64) -> Result<()> {
    let next = total.checked_add(size).filter(|v| *v <= MAX_ARCHIVE && size <= MAX_ENTRY)
        .ok_or(CandidateError::Rejected(BAD_BUDGET))?;
    *total = next;
    Ok(())
}

fn assert_new_root(root: &Path) -> Result<PathBuf> {
    let meta = fs::symlink_metadata(root)?;
    if !meta.file_type().is_dir() || fs::read_dir(root)?.next().transpose()?.is_some() {
        return Err(CandidateError::Rejected("回放转换目录必须为空"));
    }
    Ok(root.canonicalize()?)
}

fn assert_regular_mode(is_file: bool, mode: Option<u32>) -> Result<()> {
    if !is_file || mode.is_some_and(|m| !matches!(m & 0o170000, 0 | 0o100000)) {
        return Err(CandidateError::Rejected(BAD_MEMBER));
    }
    Ok(())
}

fn stream_member(reader: impl Read, output: &mut impl Write, declared: u64) -> Result<String> {
    let mut reader = reader.take(declared + 1);
    let mut buf = [0u8; 64 * 1024];
    let mut bytes = 0_u64;
    let mut hash = Sha256::new();
    loop {
        let n = reader.read(&mut buf)?;
        if n == 0 { break; }
        bytes += n as u64;
        if bytes > declared { return Err(CandidateError::Rejected(BAD_SIZE)); }
        output.write_all(&buf[..n])?;
        hash.update(&buf[..n]);
    }
    if bytes != declared { return Err(CandidateError::Rejected(BAD_SIZE)); }
    output.flush()?;
    Ok(format!("{:x}", hash.finalize()))
}

#[cfg(feature = "replay-zip-legacy-codec-next")]
#[path = "replay_zip_legacy_codec.rs"]
mod legacy_codec;

#[derive(Clone, Copy)]
enum ReadRoute {
    Standard,
    Legacy,
    #[cfg(feature = "replay-zip-legacy-codec-next")]
    RustLegacy(u16),
}

#[cfg(feature = "replay-zip-legacy-codec-next")]
fn legacy_codec_error(error: legacy_codec::CodecError) -> CandidateError {
    match error {
        legacy_codec::CodecError::Io(e) => CandidateError::Io(e),
        _ => CandidateError::Rejected("回放旧压缩成员不匹配"),
    }
}

#[cfg(feature = "replay-zip-legacy-codec-next")]
fn decode_legacy_sha(digest: &str) -> Result<[u8; 32]> {
    let mut bytes = [0u8; 32];
    for (i, value) in bytes.iter_mut().enumerate() {
        *value = u8::from_str_radix(&digest[i * 2..i * 2 + 2], 16)
            .map_err(|_| CandidateError::Rejected(BAD_SHA))?;
    }
    Ok(bytes)
}

fn read_checked_member<R: Read + io::Seek>(
    archive: &mut ZipArchive<R>, i: usize, name: &str, size: u64,
    route: ReadRoute, output: &mut impl Write,
) -> Result<()> {
    match route {
        ReadRoute::Standard => {
            // Preserve the existing ZIP crate local-header and CRC checks.
            let got = stream_member(archive.by_index(i)?, output, size)?;
            if let Member::Data { digest, .. } = member(name)? {
                if got != digest { return Err(CandidateError::Rejected(BAD_SHA)); }
            }
        }
        ReadRoute::Legacy => return Err(CandidateError::Rejected(BAD_MEMBER)),
        #[cfg(feature = "replay-zip-legacy-codec-next")]
        ReadRoute::RustLegacy(method) => {
            // Recheck the positively classified shape before any decoding;
            // change between passes is an I/O/integrity failure, not fallback.
            let mut raw = archive.by_index_raw(i)?;
            let compressed_size = raw.compressed_size();
            let crc32 = raw.crc32();
            if !legacy_codec::ordinary_profile(&mut raw, method, compressed_size, size)
                .map_err(legacy_codec_error)?
            { return Err(CandidateError::Rejected("回放旧压缩成员在读取前发生变化")); }
            drop(raw);
            let raw = archive.by_index_raw(i)?;
            let original_sha256 = match member(name)? {
                Member::Manifest => None,
                Member::Data { digest, .. } => Some(decode_legacy_sha(digest)?),
            };
            legacy_codec::decode(raw, output, legacy_codec::EntryMeta {
                method, compressed_size, expanded_size: size, crc32, original_sha256,
            }).map_err(legacy_codec_error)?;
            output.flush()?;
        }
    }
    Ok(())
}

/// Extraction only into a newly owned, empty scratch directory. Do not call
/// the crate's generic recursive extractor; only these application members can
/// be created. The caller owns scratch cleanup after any error.
pub fn extract_standard_candidate(input: &Path, scratch: &Path) -> Result<bool> {
    let root = assert_new_root(scratch)?;
    let src = File::open(input)?;
    if !src.metadata()?.is_file() {
        return Err(CandidateError::Rejected(BAD_MEMBER));
    }
    let mut archive = ZipArchive::new(BufReader::new(src))?;
    if archive.has_duplicate_names() || archive.len() > MAX_MEMBERS {
        return Err(CandidateError::Rejected(BAD_CARDINALITY));
    }
    // Require consistency of ordinary headers, rather than weakening the
    // parser to make rare legacy discrepancies pass.
    archive.validate_header_consistency()?;
    let mut seen = HashSet::new();
    let mut total = 0u64;
    let mut legacy = false;
    let mut members = Vec::with_capacity(archive.len());
    for i in 0..archive.len() {
        // A raw entry is used for metadata only. No raw compressed contents
        // are consumed, no password is supplied, and flags do not get changed.
        let (name, size, route) = {
            #[allow(unused_mut)] let mut info = archive.by_index_raw(i)?;
            assert_regular_mode(info.is_file(), info.unix_mode())?;
            let name = std::str::from_utf8(info.name_raw()).map_err(|_| CandidateError::Rejected(BAD_MEMBER))?.to_owned();
            member(&name)?;
            if info.name()?.as_ref() != name {
                return Err(CandidateError::Rejected(BAD_MEMBER));
            }
            if !seen.insert(name.to_owned()) {
                return Err(CandidateError::Rejected(BAD_CARDINALITY));
            }
            assert_budget(&mut total, info.size())?;
            if info.encrypted() {
                return Err(CandidateError::Rejected("不支持加密回放压缩包"));
            }
            let route = match info.compression() {
                CompressionMethod::STORE | CompressionMethod::DEFLATE => ReadRoute::Standard,
                CompressionMethod::BZIP2 | CompressionMethod::LZMA | CompressionMethod::ZSTD => {
                    #[cfg(feature = "replay-zip-legacy-codec-next")]
                    {
                        let method = match info.compression() {
                            CompressionMethod::BZIP2 => 12,
                            CompressionMethod::LZMA => 14,
                            _ => 93,
                        };
                        let compressed = info.compressed_size();
                        let expanded = info.size();
                        if legacy_codec::ordinary_profile(&mut info, method, compressed, expanded)
                            .map_err(legacy_codec_error)?
                        { ReadRoute::RustLegacy(method) } else { ReadRoute::Legacy }
                    }
                    #[cfg(not(feature = "replay-zip-legacy-codec-next"))]
                    { ReadRoute::Legacy }
                }
                CompressionMethod::XZ => {
                    #[cfg(feature = "replay-zip-xz95-next")]
                    { ReadRoute::RustLegacy(95) }
                    #[cfg(not(feature = "replay-zip-xz95-next"))]
                    { ReadRoute::Legacy }
                },
                _ => return Err(CandidateError::Rejected("不支持的回放 ZIP 压缩方法")),
            };
            legacy |= matches!(route, ReadRoute::Legacy);
            (name.to_owned(), info.size(), route)
        };
        members.push((name, size, route));
    }
    // First verify every admitted legacy-codec member completely into a discard
    // sink, before creating any outputs. Static profile refusal can select
    // legacy, but an I/O/decoder/size/CRC/SHA failure below cannot do so.
    #[cfg(feature = "replay-zip-legacy-codec-next")]
    if !legacy {
        for (i, (name, size, route)) in members.iter().enumerate() {
            if matches!(route, ReadRoute::RustLegacy(_)) {
                read_checked_member(&mut archive, i, name, *size, *route, &mut io::sink())?;
            }
        }
    }
    if legacy {
        // A recognized old method does not exempt normal members of a mixed
        // package from Rust's CRC, original filename SHA and size checks.
        for (i, (name, size, route)) in members.into_iter().enumerate() {
            if !matches!(route, ReadRoute::Legacy) {
                read_checked_member(&mut archive, i, &name, size, route, &mut io::sink())?;
            }
        }
        return Ok(false);
    }
    for (i, (name, size, route)) in members.into_iter().enumerate() {
        let leaf = member(&name)?;
        if let Member::Data { folder, .. } = &leaf {
            let directory = root.join(folder);
            match fs::create_dir(&directory) {
                Ok(()) => (),
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => (),
                Err(e) => return Err(e.into()),
            }
            if !fs::symlink_metadata(&directory)?.file_type().is_dir() ||
                directory.canonicalize()? != directory {
                return Err(CandidateError::Rejected(BAD_MEMBER));
            }
        }
        let path = root.join(&name);
        let mut output = BufWriter::new(OpenOptions::new().write(true).create_new(true).open(&path)?);
        read_checked_member(&mut archive, i, &name, size, route, &mut output)?;
    }
    Ok(true)
}

/// The existing host computes these values using the same FileStat and
/// local calendar that fed its original writer. No timezone inference here.
#[derive(Clone, Copy)]
pub struct LegacyMetadata {
    pub dos_time: DateTime,
    pub modified_epoch_low32: u32,
    pub external_attributes: u32,
    pub creator_system: System,
}

pub struct ExportMember {
    pub source: PathBuf,
    pub name: String,
    pub legacy: Option<LegacyMetadata>,
}

/// Writes exact inner files in caller order; this isolated container writer is
/// not claimed byte-identical to the established ZIP writer. It never creates
/// encrypted entries or replaces an existing output.
fn write_candidate_internal(
    pending: &Path,
    files: impl Iterator<Item = Result<ExportMember>>,
    planned_sizes: Option<&[u64]>,
) -> Result<()> {
    let output = OpenOptions::new().write(true).create_new(true).open(pending)?;
    let mut zip = ZipWriter::new(BufWriter::new(output));
    let mut seen = HashSet::new();
    let mut total = 0u64;
    let mut count = 0;
    for (i, entry) in files.enumerate() {
        count += 1;
        let entry = entry?;
        if i >= MAX_MEMBERS {
            return Err(CandidateError::Rejected(BAD_CARDINALITY));
        }
        let leaf = member(&entry.name)?;
        if !seen.insert(entry.name.clone()) {
            return Err(CandidateError::Rejected(BAD_CARDINALITY));
        }
        if !fs::symlink_metadata(&entry.source)?.file_type().is_file() {
            return Err(CandidateError::Rejected(BAD_MEMBER));
        }
        let file = File::open(&entry.source)?;
        let size = file.metadata()?.len();
        if planned_sizes.is_some_and(|sizes| sizes.get(i).copied() != Some(size)) {
            return Err(CandidateError::Rejected("移动回放导出期间成员大小发生变化"));
        }
        assert_budget(&mut total, size)?;
        let mut options = if entry.name.ends_with(".gz") {
            FullFileOptions::default().compression_method(CompressionMethod::STORE)
        } else {
            FullFileOptions::default().compression_method(CompressionMethod::DEFLATE)
                .compression_level(Some(1))
        };
        if let Some(meta) = entry.legacy {
            // Preserve normal-file attributes exactly, never smuggle a file as
            // a directory, symlink, device, or other unexpected ZIP object.
            assert_regular_mode(true, Some(meta.external_attributes >> 16))?;
            if meta.external_attributes & 0x10 != 0 {
                return Err(CandidateError::Rejected(BAD_MEMBER));
            }
            options = options.last_modified_time(meta.dos_time)
                .external_attributes(meta.external_attributes)
                .system(meta.creator_system)
                .with_extended_timestamp(Some(meta.modified_epoch_low32), None, None)?;
        }
        zip.start_file(&entry.name, options)?;
        let digest = stream_member(file, &mut zip, size)?;
        if let Member::Data { digest: expected, .. } = leaf {
            if digest != expected { return Err(CandidateError::Rejected(BAD_SHA)); }
        }
    }
    if planned_sizes.is_some_and(|sizes| sizes.len() != count) {
        return Err(CandidateError::Rejected("移动回放导出期间成员清单发生变化"));
    }
    let mut archive = zip.finish()?;
    archive.flush()?;
    archive.get_ref().sync_all()?;
    Ok(())
}

type WriterRow = (String, String, (u16, u8, u8, u8, u8, u8), u32, u32);

fn writer_rows(descriptor: File) -> impl Iterator<Item = Result<ExportMember>> {
    serde_json::Deserializer::from_reader(BufReader::new(descriptor))
        .into_iter::<WriterRow>().map(|row| {
            let (source, name, (y,m,d,h,min,s), epoch, attrs) = row.map_err(|_| CandidateError::Rejected("无效的回放导出成员清单"))?;
            let source = PathBuf::from(source);
            if !source.is_absolute() { return Err(CandidateError::Rejected(BAD_MEMBER)); }
            let dos_time = DateTime::from_date_and_time(y,m,d,h,min,s)
                .map_err(|_| CandidateError::Rejected("回放文件修改时间无效"))?;
            Ok(ExportMember { source, name, legacy: Some(LegacyMetadata {
                dos_time, modified_epoch_low32: epoch, external_attributes: attrs,
                creator_system: System::from(0),
            }) })
        })
}

#[cfg(windows)]
pub fn write_from_manifest(pending: &Path, staging: &Path) -> Result<()> {
    let descriptor = File::open(staging.join("zip-members.ndjson"))?;
    write_candidate_internal(pending, writer_rows(descriptor), None)
}

#[cfg(target_os = "android")]
#[repr(u8)]
pub enum MobileZipWrite {
    LegacyBudget = 0,
    Written = 1,
    LegacyName = 2,
}

/// A private host-generated descriptor may contain previously exported names
/// outside the Rust reader's ordinary grammar. Admit a one-component archive
/// member to the old writer only; never treat traversal, drive paths, or
/// unsafe path syntax as a compatibility signal.
#[cfg(target_os = "android")]
fn is_safe_host_export_name(name: &str) -> bool {
    if name == "manifest.json" { return true; }
    let Some((folder, leaf)) = name.split_once('/') else { return false; };
    matches!(folder, "reports" | "frames") &&
        !leaf.is_empty() && leaf != "." && leaf != ".." &&
        !leaf.chars().any(|c| matches!(c, '/' | '\\' | ':') || c.is_control())
}

/// Both preflight estimates refer to the regular unencrypted app format only:
/// fixed headers, UTF-8 ASCII names, no comments, and raw DEFLATE level 1.
/// The conservative expansion dominates Archive 4.6.0 compressBound as
/// well as zlib-rs 0.6.8 general and fast-path bounds for these member sizes.
/// No bytes are compressed or emitted to decide whether this route can run.
#[cfg(target_os = "android")]
pub fn write_mobile_proven(pending: &Path, staging: &Path, cap: u64) -> Result<MobileZipWrite> {
    use std::io::{Seek, SeekFrom};
    if cap < 22 || cap > MAX_ENTRY {
        return Err(CandidateError::Rejected("移动回放导出限额无效"));
    }
    let mut descriptor = File::open(staging.join("zip-members.ndjson"))?;
    let mut old_bound = 22_u64; // ZIP32 EOCD
    let mut new_bound = 22_u64;
    let mut sizes = Vec::new();
    let mut legacy = None;
    for (index, row) in writer_rows(descriptor.try_clone()?).enumerate() {
        let row = row?;
        if !is_safe_host_export_name(&row.name) {
            return Err(CandidateError::Rejected(BAD_MEMBER));
        }
        if row.name.len() > u16::MAX as usize || member(&row.name).is_err() {
            // Such names are outside the proof, not rejected by the new writer.
            // Old export decides their result even if its own ZIP name limit
            // is exceeded. No compression or output has started.
            legacy = Some(MobileZipWrite::LegacyName);
        }
        // Even after selecting the legacy writer, validate the remaining
        // descriptor names before allowing any case through that branch.
        if legacy.is_some() { continue; }
        if index >= MAX_MEMBERS {
            legacy = Some(MobileZipWrite::LegacyBudget);
            continue;
        }
        if !fs::symlink_metadata(&row.source)?.file_type().is_file() {
            return Err(CandidateError::Rejected(BAD_MEMBER));
        }
        let size = fs::metadata(&row.source)?.len();
        // Cap inputs before arithmetic; oversize member validity is independently
        // enforced by the existing exporter and cannot be sent to compatibility.
        if size > MAX_ENTRY {
            return Err(CandidateError::Rejected(BAD_SIZE));
        }
        let name = row.name.len() as u64;
        let deflated = !row.name.ends_with(".gz");
        let payload_bound = if deflated {
            size + ((size + 7) >> 3) + ((size + 63) >> 6) + 64
        } else { size };
        // Local 30, central 46, central UT 9, name appears in both.
        // Old Archive applies a 16-byte descriptor only to Deflate.
        old_bound += 85 + 2 * name + payload_bound + if deflated { 16 } else { 0 };
        // The new seek writer adds a 9-byte local UT and no descriptor.
        new_bound += 94 + 2 * name + payload_bound;
        if index == 0xffff {
            // Either writer may append a ZIP64 EOCD and locator for member count.
            old_bound += 56 + 20;
            new_bound += 56 + 20;
        }
        if old_bound > cap || new_bound > cap {
            // Not evidence of failure: preserve the original writer for this
            // legitimate size-ambiguous case, before touching the destination.
            legacy = Some(MobileZipWrite::LegacyBudget);
            continue;
        }
        sizes.push(size);
    }
    if let Some(route) = legacy { return Ok(route); }
    descriptor.seek(SeekFrom::Start(0))?;
    write_candidate_internal(pending, writer_rows(descriptor), Some(&sizes))?;
    if fs::metadata(pending)?.len() > cap {
        return Err(CandidateError::Rejected("移动回放压缩结果超出已核实限额"));
    }
    Ok(MobileZipWrite::Written)
}
