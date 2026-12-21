//! Browser source hosts use fixed deployment routes, never an open proxy.
//! Inputs are already normalized URI components. None means unchanged upstream.
pub(crate) fn path(host: &str, path: &str, query: &str) -> Option<String> {
    let append = |prefix: &str, rest: &str| Some(format!("{prefix}{rest}?{query}"));
    let cut = |from: &str, to: &str| path.strip_prefix(from).and_then(|rest| append(to, rest));
    match host {
        "www.lmoni.bosai.go.jp" => cut("/img_svr/", "/api/lmoni/").or_else(||cut("/monitor/data/data/map_img/", "/api/lpgm-image/")),
        "d1.weather.com.cn" => append("/api/china-weather-media",path),
        "img.weather.com.cn" => {
            let rest=path.strip_prefix("/newwebgis/sk/")?;
            let (hour,suffix)=rest.split_once('/')?;
            if hour.len()!=2 || !hour.bytes().all(|c| c.is_ascii_digit()) || hour > "23" || suffix!="p_r.json" {return None}
            append("/api/china-weather-stations/",rest)
        }
        "d4.weather.com.cn" if path=="/geong/v1/api" => append("/api/china-weather-location",path),
        "d3.weather.com.cn" if path=="/webgis_rain_new/webgis/minute" => append("/api/china-weather-minute-rain",path),
        "weather.cma.cn" => cut("/api/","/api/cma-weather/"),
        "www.jma.go.jp" => cut("/bosai/","/api/jma-bosai/"),
        "typhoon.slt.zj.gov.cn" => cut("/Api/","/api/zhejiang-weather/"),
        "forecast.weather.com.cn" => cut("/api/v1/traffic/alarm/","/api/china-weather-alert-list/"),
        "product.weather.com.cn" => cut("/alarm/webdata/","/api/china-weather-alert-detail/"),
        "www.data.jma.go.jp" => cut("/developer/xml/","/api/jma-xml/"),
        "data.nsmc.org.cn" if path.starts_with("/nsmcapi/") || path.starts_with("/NSMCAPI/") => append("/api/nsmc",path),
        _ => None,
    }
}
pub(crate) fn keep_header(name: &str)->bool {
 !name.eq_ignore_ascii_case("user-agent") && !name.eq_ignore_ascii_case("referer")
}
