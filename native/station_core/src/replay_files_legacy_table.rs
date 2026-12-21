use super::{invalid, legacy_station, Store};
use serde_json::value::RawValue;
use std::{collections::HashSet, io};

const MAX_COST: usize = 2_000_000;

enum Node<'a> {
    Scalar(&'a str),
    List(Vec<usize>),
    Map(Vec<(usize, usize)>),
}
struct Table<'a> {
    nodes: Vec<Node<'a>>,
    roots: Vec<usize>,
}
fn index(raw: &RawValue, costs: &[usize], cost: &mut usize) -> io::Result<usize> {
    let i: usize = serde_json::from_str(raw.get()).map_err(|_| invalid("测站 JSON 引用无效"))?;
    *cost += costs.get(i).ok_or_else(|| invalid("测站 JSON 引用无效"))?;
    if *cost > MAX_COST {
        return Err(invalid("测站 JSON 展开过大"));
    }
    Ok(i)
}
impl<'a> Table<'a> {
    fn decode(fields: &legacy_station::Fields<'a>) -> io::Result<Self> {
        let list = |key| -> io::Result<Vec<&'a RawValue>> {
            serde_json::from_str(
                fields
                    .get(key)
                    .ok_or_else(|| invalid("测站 JSON 索引无效"))?
                    .get(),
            )
            .map_err(|_| invalid("测站 JSON 索引无效"))
        };
        let input = list("nodes")?;
        let roots = list("frames")?;
        let mut costs = Vec::with_capacity(input.len());
        let mut nodes = Vec::with_capacity(input.len());
        for raw in input {
            let mut cost = 1;
            let raw = raw.get();
            let node = match raw.as_bytes().first() {
                Some(b'{') => return Err(invalid("测站 JSON 节点无效")),
                Some(b'[') => {
                    let row: Vec<&RawValue> =
                        serde_json::from_str(raw).map_err(|_| invalid("测站 JSON 节点无效"))?;
                    let tag = row
                        .first()
                        .and_then(|x| serde_json::from_str::<String>(x.get()).ok());
                    match tag.as_deref() {
                        Some("l") => Node::List(
                            row[1..]
                                .iter()
                                .map(|r| index(r, &costs, &mut cost))
                                .collect::<io::Result<_>>()?,
                        ),
                        Some("m") if row.len() % 2 == 1 => {
                            let mut seen = HashSet::with_capacity(row.len() / 2);
                            let mut map = Vec::with_capacity(row.len() / 2);
                            for pair in row[1..].chunks_exact(2) {
                                let k = index(pair[0], &costs, &mut cost)?;
                                let name = match &nodes[k] {
                                    Node::Scalar(raw) => serde_json::from_str::<String>(raw).ok(),
                                    _ => None,
                                }
                                .ok_or_else(|| invalid("测站 JSON 字段无效"))?;
                                if !seen.insert(name) {
                                    return Err(invalid("测站 JSON 字段无效"));
                                }
                                map.push((k, index(pair[1], &costs, &mut cost)?));
                            }
                            Node::Map(map)
                        }
                        _ => return Err(invalid("测站 JSON 节点无效")),
                    }
                }
                _ => Node::Scalar(raw),
            };
            nodes.push(node);
            costs.push(cost);
        }
        // Keep roots as raw ordinals until validating each frame, so an earlier
        // frame error wins over a malformed later root just as in Dart.
        let mut valid_roots = Vec::with_capacity(roots.len());
        for raw in roots {
            let root = index(raw, &costs, &mut 0);
            valid_roots.push(root.unwrap_or(usize::MAX));
        }
        Ok(Self {
            nodes,
            roots: valid_roots,
        })
    }
    fn render(&self, root: usize) -> io::Result<Vec<u8>> {
        enum Work {
            Node(usize),
            Byte(u8),
        }
        let mut work = vec![Work::Node(root)];
        let mut out = Vec::new();
        while let Some(item) = work.pop() {
            match item {
                Work::Byte(ch) => out.push(ch),
                Work::Node(i) => match self
                    .nodes
                    .get(i)
                    .ok_or_else(|| invalid("测站 JSON 引用无效"))?
                {
                    Node::Scalar(s) => out.extend_from_slice(s.as_bytes()),
                    Node::List(values) => {
                        out.push(b'[');
                        work.push(Work::Byte(b']'));
                        for (i, child) in values.iter().enumerate().rev() {
                            work.push(Work::Node(*child));
                            if i != 0 {
                                work.push(Work::Byte(b','));
                            }
                        }
                    }
                    Node::Map(values) => {
                        out.push(b'{');
                        work.push(Work::Byte(b'}'));
                        for (i, (key, value)) in values.iter().enumerate().rev() {
                            work.push(Work::Node(*value));
                            work.push(Work::Byte(b':'));
                            work.push(Work::Node(*key));
                            if i != 0 {
                                work.push(Work::Byte(b','));
                            }
                        }
                    }
                },
            }
            if out.len() > super::LIMIT {
                return Err(invalid("Station archive too large"));
            }
        }
        Ok(out)
    }
    fn frame(&self, prefix: &str, root: usize) -> io::Result<(String, Vec<u8>)> {
        let bytes = self.render(root)?;
        let fields =
            legacy_station::fields(&bytes).map_err(|_| invalid("Invalid station history frame"))?;
        legacy_station::frame(prefix, &fields)
    }
}

/// Validate the whole graph and all roots first, as the old Dart decoder did;
/// then open the immutable native frame writer in original root order. Do not
/// retain all expanded copies at once or introduce a second file writer.
pub(super) fn migrate(
    store: &Store,
    prefix: &str,
    bytes: &[u8],
    allow_single: bool,
) -> io::Result<bool> {
    let decoded = legacy_station::envelope(bytes)?;
    let fields = legacy_station::fields(&decoded)?;
    if !legacy_station::is_table(&fields) {
        if !allow_single {
            return Ok(false);
        }
        let (key, frame) = legacy_station::frame(prefix, &fields)?;
        store.commit_frame(&key, &frame)?;
        return Ok(true);
    }
    let table = Table::decode(&fields)?;
    for &root in &table.roots {
        table.frame(prefix, root)?;
    }
    for &root in &table.roots {
        let (key, frame) = table.frame(prefix, root)?;
        store.commit_frame(&key, &frame)?;
    }
    Ok(true)
}


/// Read a package's compact table in original root order. Only records are
/// expanded, with the existing reference/cost validation and source fields
/// retained. The directory scratch writer is still the import boundary.
pub(crate) fn import_frames(bytes: &[u8]) -> io::Result<Vec<serde_json::Value>> {
    let fields = legacy_station::fields(bytes).map_err(|_| invalid("测站 JSON 索引无效"))?;
    if !legacy_station::is_table(&fields) { return Err(invalid("测站 JSON 索引无效")); }
    let table = Table::decode(&fields)?;
    let mut frames = Vec::new();
    for &root in &table.roots {
        let expanded = table.render(root)?;
        let fields = legacy_station::fields(&expanded)
            .map_err(|_| invalid("回放包结构或事件字段无效"))?;
        let instant = fields.get("receivedAt")
            .and_then(|value| serde_json::from_str::<String>(value.get()).ok())
            .and_then(|value| super::zip_arrivals::import_zoned_micros(&value))
            .ok_or_else(|| invalid("Invalid station history frame"))?;
        if fields.get("originalJson").is_some_and(|v| {
            v.get() != "null" && serde_json::from_str::<legacy_station::Fields>(v.get()).is_err()
        }) {
            return Err(invalid("Invalid station history frame"));
        }
        let (_, frame) = legacy_station::frame_with_instant("inline", &fields, instant)?;
        let frame = String::from_utf8(frame).map_err(|_| invalid("Invalid station history frame"))?;
        frames.push(serde_json::json!({"micros":instant,"frame":frame}));
    }
    Ok(frames)
}
