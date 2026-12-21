/// Dart-facing legacy projections and Rust lookup require an exact sorted
/// unique dictionary; reject broken new entries at build time.
pub fn validate(rows: &[(&str, &str)]) -> Result<(), &'static str> {
    if rows.is_empty() {return Err("empty table");}
    let mut previous = None;
    for &(key,value) in rows {
        if key.is_empty() || value.is_empty() || key.chars().chain(value.chars()).any(char::is_control) {
            return Err("empty or control character in JMA name");
        }
        if previous.is_some_and(|p| p>=key) {return Err("duplicate or unordered JMA name");}
        previous=Some(key);
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::validate;
    #[test] fn accepts_exact_pairs(){assert!(validate(&[("A","乙"),("Ｂ","あ")]).is_ok());}
    #[test] fn rejects_invalid(){for x in [&[][..],&[("a","")][..],&[("a","x\n")][..],&[("b","x"),("a","y")][..],&[("a","x"),("a","z")][..]]{assert!(validate(x).is_err());}}
}
