use std::{env, fs, path::PathBuf};

fn main() {
    // Use the old production FE table as the single data authority during
    // migration. Only table data is copied; Rust owns the runtime lookup.
    const SOURCE: &str = "../../lib/utils/fe_regions.dart";
    println!("cargo:rerun-if-changed={SOURCE}");
    let source = fs::read_to_string(SOURCE).expect("production FE region table");
    let grid = source
        .split_once("final Uint16List _feGrid = Uint16List.fromList([")
        .and_then(|(_, rest)| rest.split_once("]);"))
        .expect("FE grid declaration")
        .0
        .split(',')
        .map(str::trim)
        .filter(|cell| !cell.is_empty())
        .map(|cell| cell.parse::<u16>().expect("numeric FE region ID"))
        .collect::<Vec<_>>();
    let names = source
        .split_once("final List<String> _feNames = [")
        .and_then(|(_, rest)| rest.split_once("];"))
        .expect("FE region names declaration")
        .0
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(|line| {
            line.strip_prefix('\'')
                .and_then(|line| line.strip_suffix("',"))
                .filter(|line| !line.contains(['\\', '\'', '$']))
                .expect("literal FE region name")
        })
        .collect::<Vec<_>>();
    assert_eq!(grid.len(), 180 * 360);
    assert!(grid
        .iter()
        .all(|&id| (1..=names.len()).contains(&(id as usize))));
    const ENGLISH_SOURCE: &str = "../../lib/utils/fe_english_names.dart";
    println!("cargo:rerun-if-changed={ENGLISH_SOURCE}");
    let english_source = fs::read_to_string(ENGLISH_SOURCE).expect("production English FE names");
    let english = english_source
        .split_once("const feEnglishNames = <String>[")
        .and_then(|(_, rest)| rest.split_once("];"))
        .expect("English FE name declaration").0
        .lines().map(str::trim).filter(|line| !line.is_empty())
        .map(|line| line.strip_prefix('"')
            .and_then(|text| text.strip_suffix("\","))
            .filter(|text| !text.contains(['\\', '"', '$']))
            .expect("literal English FE name"))
        .collect::<Vec<_>>();
    assert!(english.len() <= names.len());
    let output = format!(
        "static FE_GRID: [u16; {}] = {:?};\nstatic FE_NAMES: [&str; {}] = {:?};\nstatic FE_ENGLISH: [&str; {}] = {:?};\n",
        grid.len(),
        grid,
        names.len(),
        names,
        english.len(),
        english,
    );
    let path = PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("fe_regions.rs");
    fs::write(path, output).expect("generated Rust FE region table");
    compile_jma_voice_locations();
}

#[path = "src/eew_voice_policy/jma_voice_data.rs"]
mod jma_voice_data;
#[path = "src/eew_voice_policy/jma_voice_table_check.rs"]
mod jma_voice_table_check;

fn compile_jma_voice_locations() {
    // Both build inputs live below src/: native Windows CMake and Android
    // Gradle will invoke Cargo after either changes, including incrementally.
    println!("cargo:rerun-if-changed=src/eew_voice_policy/jma_voice_data.rs");
    println!("cargo:rerun-if-changed=src/eew_voice_policy/jma_voice_table_check.rs");
    let names = jma_voice_data::ROWS;
    jma_voice_table_check::validate(names).expect("valid sorted JMA speech place table");
    let path = PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("jma_voice_locations.rs");
    fs::write(
        path,
        format!("static JMA_VOICE_LOCATIONS: &[(&str, &str)] = &{names:?};\n"),
    )
    .expect("generated Rust JMA speech place table");
}
