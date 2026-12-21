#[cfg(target_arch = "wasm32")]
mod web_owner;

use serde_json::json;
#[no_mangle]
pub extern "C" fn rq_jma_volcano_map_http_policy_v1(op:u8,status:i32)->i32{
    match op {0=>1,1=>i32::from(status==200),_=>-1}
}
#[no_mangle]
pub unsafe extern "C" fn rq_jma_volcano_map_http_request_v1(product:u8,out:*mut u8,cap:usize)->isize{
    let suffix=match product {
        0=>"const/volcano_list.json",
        1=>"data/warning.json",
        2=>"data/eruption.json",
        3=>"data/info.json",
        _=>return -1
    };
    let data=json!([format!("https://www.jma.go.jp/bosai/volcano/{suffix}"),20,{
        "Referer":"https://www.jma.go.jp/",
        "User-Agent":"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"
    }]);
    let Ok(bytes)=serde_json::to_vec(&data) else {return -1};
    if !out.is_null()&&cap>=bytes.len() {unsafe{std::ptr::copy_nonoverlapping(bytes.as_ptr(),out,bytes.len());}}
    bytes.len() as isize
}
