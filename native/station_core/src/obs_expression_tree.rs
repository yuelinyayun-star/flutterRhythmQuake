//! Windows OBS AST instruction plan for already decoded JSON maps.
//! Map indices preserve opaque host JSON values and exact Dart formatting.
use serde_json::{json, Value};

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn orders_extra_children_and_enforces_depth_before_leaves() {
        let op = json!(OPERATION);
        let shape = json!({"maps":[{"kind":op,"arguments":[1,null,2,3]}, {}, {}, {}]});
        let result = compile(&shape).unwrap();
        assert_eq!(result["instructions"], json!([
            {"instruction":"leaf","node":1},{"instruction":"leaf","node":2},
            {"instruction":"leaf","node":3},{"instruction":"apply","node":0,"arity":3}
        ]));
        let mut maps: Vec<_> = (0..17).map(|i| json!({"kind":OPERATION,"arguments":[i+1]})).collect();
        maps.push(json!({}));
        let result = compile(&json!({"maps":maps})).unwrap();
        assert_eq!(result["instructions"][0],json!({"instruction":"null"}));
        assert_eq!(result["instructions"].as_array().unwrap().len(),18);
    }
}

const MAX_DEPTH: usize = 16;
const OPERATION: [u64;9] = [111,112,101,114,97,116,105,111,110];

fn visit(table: &[Value], index: usize, depth: usize, output: &mut Vec<Value>) -> Result<(),String> {
    if depth > MAX_DEPTH {
        output.push(json!({"instruction":"null"}));
        return Ok(());
    }
    let row = table.get(index).ok_or("Invalid OBS AST node handle")?;
    let is_operation = row["kind"].as_array().is_some_and(|units| {
        units.len() == OPERATION.len() &&
            units.iter().zip(OPERATION).all(|(unit,ch)| unit.as_u64() == Some(ch))
    });
    if !is_operation {
        output.push(json!({"instruction":"leaf","node":index}));
        return Ok(());
    }
    let children = row["arguments"].as_array().ok_or("Missing OBS AST argument slots")?;
    let mut arity = 0;
    for item in children {
        if let Some(child) = item.as_u64().and_then(|id| usize::try_from(id).ok()) {
            // The incoming JSON decodes to an acyclic tree. The transport adds
            // every child after its parent. Reject forged ancestor references.
            if child <= index || child >= table.len() { return Err("Invalid OBS AST child handle".into()); }
            visit(table,child,depth+1,output)?;
            arity += 1;
        } else if !item.is_null() {
            return Err("Invalid OBS AST argument slot".into());
        }
    }
    output.push(json!({"instruction":"apply","node":index,"arity":arity}));
    Ok(())
}

pub(super) fn compile(root: &Value) -> Result<Value,String> {
    let table = root["maps"].as_array().ok_or("Missing OBS AST input maps")?;
    let mut output = Vec::new();
    if !table.is_empty() {
        visit(table,0,0,&mut output)?;
    }
    Ok(json!({"instructions":output}))
}