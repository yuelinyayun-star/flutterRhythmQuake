//! rustc --edition 2021 tools/generate_jma_voice_mirror.rs -o <isolated-exe>
//! <isolated-exe> --check|--write <legacy.g.dart>
#[path="../src/eew_voice_policy/jma_voice_data.rs"]
mod data;
#[path="../src/eew_voice_policy/jma_voice_table_check.rs"]
mod check;
use std::{env,fs,process};
fn dart(s:&str)->String {
    let mut out=String::from("\"");
    for c in s.chars(){if matches!(c,'\\'|'"'|'$'){out.push('\\');}out.push(c);}
    out.push('"');out
}
fn main(){
    let argv:Vec<_>=env::args().collect();
    if argv.len()!=3 || !matches!(argv[1].as_str(),"--check"|"--write"){eprintln!("--check|--write <dart>");process::exit(2);}
    let pairs=data::ROWS;
    check::validate(pairs).expect("valid sorted JMA speech table");
    let mut output=String::from("// GENERATED compatibility mirror, not the data authority. Do not edit.\n// Source: native/station_core/src/eew_voice_policy/jma_voice_data.rs (JMA multilingual dictionary).\n// Only needed while the legacy speech path still reads Dart. See native/station_core/tools/generate_jma_voice_mirror.rs.\nconst jmaVoiceLocations = <String, String>{\n");
    for (ja,zh) in pairs {output+=&format!("  {}: {},\n",dart(ja),dart(zh));}
    output+="};\n";
    if argv[1]=="--write"{fs::write(&argv[2],output).unwrap();}
    else if fs::read_to_string(&argv[2]).unwrap_or_default().replace("\r\n","\n")!=output {
        eprintln!("stale or missing compatibility mirror");process::exit(1);
    }
}