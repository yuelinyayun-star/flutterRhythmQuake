// The public page owns one shared weather instance (event Worker is separate).
export async function initializeWeatherDefaults(base,host=window){
  const failures=host.__rqWeatherCapabilityErrors ??= Object.create(null);
  const module=path=>import(new URL(path,base));
  const report=(feature,error)=>{
    failures[feature]=String(error);
    console.error('Rust Web weather unavailable ['+feature+']',error);
  };
  const guarded=(globalName,work)=>Promise.resolve().then(work).catch(error=>report(globalName,error));
  let shared;
  try{
    const cma=await module('rq_cma_local_weather_wasm.mjs');
    shared=cma.loadStationCoreWasmExports(new URL('rq_station_core.wasm',base),{timeoutMs:15000});
    void shared.catch(()=>{});
  }catch(error){report('shared',error);}
  if(!shared){
    // The existing JMA loader also initializes the exact shared page export.
    await guarded('__rqJmaLocalWeatherWasm',async()=>{
      await (await module('rq_jma_local_weather_wasm.mjs')).initJmaLocalWeatherWasm();
    });
    shared=host.__rqStationCoreWasmExports;
  }
  // Install neutral failed-state descriptors only for the legacy-by-default
  // readers whose typed bridges use ready/error; other modules require absence.
  const local=(globalName,file,fn)=>guarded(globalName,async()=>{
    try{await (await module(file))[fn]();}
    catch(error){host[globalName]={ready:false,error:String(error)};throw error;}
  });
  const common=[
    ['__rqSourceConnectionLifecycleV1','rq_source_connection_lifecycle.mjs','initSourceLifecycle'],
    ['__rqSourceAdmissionV1','rq_source_admission.mjs','initSourceAdmission'],
    ['__rqCwaTownship','rq_cwa_township.mjs','initCwaTownship'],
    ['__rqPageBackground','rq_page_background.mjs','initPageBackground'],
    ['__rqWeatherMapPolicy','rq_weather_map_policy_wasm.mjs','bindWeatherMapPolicy'],
    ['__rqWeatherHourlyOwnerWasm','rq_weather_hourly_owner_wasm.mjs','initWeatherHourlyOwnerWasm'],
    ['__rqWeatherAlertMapWasm','rq_weather_alert_map_wasm.mjs','initWeatherAlertMapWasm'],
    ['__rqWeatherAlertDetailWasm','rq_weather_alert_detail_wasm.mjs','initWeatherAlertDetailWasm'],
    ['__rqChinaLocalAlertWasm','rq_china_local_alert_wasm.mjs','initChinaLocalAlertWasm'],
    ['__rqJmaWebDirectoryWasm','rq_jma_web_directory_wasm.mjs','initJmaWebDirectoryWasm'],
    ['__rqEmscCatalogWasm','rq_emsc_catalog_wasm.mjs','initEmscCatalogWasm'],
    ['__rqCmaLiveImageryWasm','rq_cma_live_imagery_wasm.mjs','initCmaLiveImageryWasm'],
    ['__rqGlobalTemperatureWasm','rq_global_temperature_wasm.mjs','initGlobalTemperatureWasm'],
    ['__rqNsmcLiveWasm','rq_nsmc_live_wasm.mjs','initNsmcLiveWasm'],
    ['__rqFanWebCloudWasm','rq_fan_web_cloud_wasm.mjs','initFanWebCloudWasm'],
    ['__rqGfsWindWasm','rq_gfs_wind_wasm.mjs','initGfsWindWasm'],
    ['__rqGfsWebOwnerWasm','rq_gfs_wind_wasm.mjs','initGfsWebOwnerWasm'],
    ['__rqPrecipStationWasm','rq_precip_station_wasm.mjs','initPrecipStationWasm'],
    ['__rqVolcanoWebOwnerWasm','rq_volcano_web_owner_wasm.mjs','initVolcanoWebOwnerWasm'],
    ['__rqCmaStationMapWasm','rq_cma_station_map_wasm.mjs','initCmaStationMapWasm'],
  ];
  await Promise.all([
    local('__rqJmaLocalWeatherWasm','rq_jma_local_weather_wasm.mjs','initJmaLocalWeatherWasm'),
    local('__rqCmaLocalWeatherWasm','rq_cma_local_weather_wasm.mjs','initCmaLocalWeatherWasm'),
    guarded('__rqWeatherPlaybackWasm',async()=>{
      try {
        await (await module('rq_weather_playback_wasm.mjs')).bindWeatherPlaybackWasm(shared,host);
      } catch(error) {
        host.__rqWeatherPlaybackWasm={ready:false,error:String(error)};
        throw error;
      }
    }),
    ...[['__rqJmaLpgmWasm','lpgm'],['__rqJmaMegaquakeWasm','megaquake']].map(([name,surface])=>guarded(name,async()=>{
      await (await module('rq_jma_public_bulletin_wasm.mjs')).initJmaPublicBulletinWasm(shared,host,surface);
    })),
    guarded('__rqUsgsOfficialCatalogue',async()=>{
      await (await module('rq_usgs_official_catalogue_wasm.mjs')).initUsgsOfficialCatalogue(shared,host);
    }),
    guarded('__rqJma551Catalogue',async()=>{
      await (await module('rq_jma_551_catalogue_wasm.mjs')).initJma551Catalogue(shared,host);
    }),
    guarded('__rqWebCatalogueProjection',async()=>{
      await (await module('rq_web_catalogue_projection_wasm.mjs')).initWebCatalogueProjection(shared,host);
    }),
    guarded('__rqP2p551Live',async()=>{
      await (await module('rq_jma_551_catalogue_wasm.mjs')).initP2p551Live(shared,host);
    }),
    guarded('__rqP2p552Live',async()=>{
      await (await module('rq_jma_551_catalogue_wasm.mjs')).initP2p552Live(shared,host);
    }),
    guarded('__rqBrowserLocation',async()=>{
      const api=await shared;
      host.__rqBrowserLocation=(await module('rq_browser_location.mjs')).createBrowserLocation(api,{navigator:host.navigator,now:()=>Date.now()});
    }),
    guarded('__rqFormalLiveCandidate',async()=>{
      await (await module('rq_formal_live_candidate.mjs')).initFormalLiveCandidate(shared,host);
    }),
    ...common.map(([name,file,fn])=>guarded(name,async()=>{
      await (await module(file))[fn](shared,host);
    })),
  ]);
}
