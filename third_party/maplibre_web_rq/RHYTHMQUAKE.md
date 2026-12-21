# RhythmQuake Web wind adapter

Based on maplibre_web 0.4.1 (upstream BSD license in LICENSE). The application uses the pinned MapLibre GL JS runtime already shipped in web/vendor/maplibre. The only plugin code addition is a public, nullable StyleControllerWeb.customLayerMap getter (exported by lib/maplibre_web.dart): it refers to this style's own map, not a global map, and is null once replaced/disposed. The package manifest omits upstream workspace resolution so it can be used as a path dependency.

The app-side weatherWind slot, animation and GL custom layer live outside the adapter. tool/test_gfs_wind_web.mjs exercises the actual MapLibre GL JS instance and reads rendered pixels in headless Chromium. Set CHROME_EXECUTABLE to a local Chromium/Edge executable if the Windows default is unavailable.
