package tech.rhythmquake.eew_notifications;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodChannel;

public final class EewNotificationsPlugin implements FlutterPlugin {
    private MethodChannel channel;

    @Override
    public void onAttachedToEngine(FlutterPluginBinding binding) {
        channel = new MethodChannel(binding.getBinaryMessenger(), "flutterrhythmquake/eew_notification");
        channel.setMethodCallHandler((call, result) -> {
            if (!"show".equals(call.method)) {
                result.notImplemented();
                return;
            }
            try {
                EewNotification.show(binding.getApplicationContext(), call.arguments());
                result.success(null);
            } catch (RuntimeException error) {
                result.error("eew_notification", error.getMessage(), null);
            }
        });
    }

    @Override
    public void onDetachedFromEngine(FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
        channel = null;
    }
}
