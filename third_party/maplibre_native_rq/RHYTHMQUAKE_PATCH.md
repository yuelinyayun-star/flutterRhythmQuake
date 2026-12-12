Upstream published maplibre_native 0.4.1 (see LICENSE). Two read-only weather raster readiness/viewport helpers in lib/src/style_controller.dart; published package workspace setting removed for local override. No native runtime binary override.

In the isolated Android test build, MaplibreNativeApi uses a SurfaceTexture
on API 29+ when the app manifest explicitly disables Impeller. Other Android
configurations retain SurfaceProducer. AndroidPlugin reads the same decision
via JNI. On the SurfaceTexture path, android_target.dart defers the next
render demand until the post-frame phase of the next Flutter tick, without
delaying first demand or blocking the GPU queue. The same timing applies
before and after finger release. Session shutdown cancels pending work,
including invalidating a post-frame callback already queued for drawing.
A successful present still means submission, not texture consumption or
physical display.
