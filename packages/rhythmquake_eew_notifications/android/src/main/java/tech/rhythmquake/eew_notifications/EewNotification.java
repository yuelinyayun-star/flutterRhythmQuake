package tech.rhythmquake.eew_notifications;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.os.Build;
import android.view.View;
import android.widget.RemoteViews;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;

public final class EewNotification {
    private static final String CHANNEL = "rhythmquake_background";
    private static final AtomicInteger nextId = new AtomicInteger();

    private EewNotification() {}

    public static void show(Context context, Map<?, ?> frame) {
        String title = text(frame, "title");
        String place = text(frame, "place");
        boolean canceled = Boolean.TRUE.equals(frame.get("canceled"));
        String parameters = text(frame, "parameters");
        String maximum = text(frame, "maximum");
        String intensity = maximum.equals("—") ? "" :
            join(" ", text(frame, "maximumLabel"), maximum);
        String local = text(frame, "local");
        String locationEstimate = local.equals("—") ? "" :
            join(" ", text(frame, "localLabel"), local);

        String summary = canceled ? "本次地震预警已取消" :
            join("  ·  ", place, intensity.isEmpty() ? parameters : intensity);
        String detail = canceled ? summary : parameters;

        RemoteViews compact = new RemoteViews(context.getPackageName(), R.layout.rq_eew_notification_compact);
        setText(compact, R.id.rq_eew_title, title);
        setText(compact, R.id.rq_eew_summary, canceled ? summary : place);
        setText(compact, R.id.rq_eew_intensity,
            canceled ? "" : (intensity.isEmpty() ? parameters : intensity));

        RemoteViews expanded = new RemoteViews(context.getPackageName(), R.layout.rq_eew_notification_expanded);
        setText(expanded, R.id.rq_eew_title, title);
        setText(expanded, R.id.rq_eew_place, place);
        setText(expanded, R.id.rq_eew_summary, detail);
        setText(expanded, R.id.rq_eew_intensity, canceled ? "" : intensity);
        setText(expanded, R.id.rq_eew_local, canceled ? "" : locationEstimate);
        setText(expanded, R.id.rq_eew_time, text(frame, "time"));

        Number accent = frame.get("accent") instanceof Number ? (Number) frame.get("accent") : null;
        boolean showAccent = !canceled && !intensity.isEmpty() && accent != null;
        expanded.setViewVisibility(R.id.rq_eew_intensity_row,
            canceled || intensity.isEmpty() ? View.GONE : View.VISIBLE);
        expanded.setViewVisibility(R.id.rq_eew_accent, showAccent ? View.VISIBLE : View.GONE);
        if (showAccent) expanded.setInt(R.id.rq_eew_accent, "setBackgroundColor", accent.intValue());

        Notification.Builder builder = Build.VERSION.SDK_INT >= 26
            ? new Notification.Builder(context, CHANNEL) : new Notification.Builder(context);
        builder.setSmallIcon(R.drawable.rq_eew_notification_icon)
            .setContentTitle(title)
            .setContentText(summary)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setAutoCancel(true)
            .setShowWhen(false)
            .setPriority(canceled ? Notification.PRIORITY_HIGH : Notification.PRIORITY_MAX)
            .setDefaults(Notification.DEFAULT_SOUND | (canceled ? 0 : Notification.DEFAULT_VIBRATE))
            .setStyle(new Notification.DecoratedCustomViewStyle())
            .setCustomContentView(compact)
            .setCustomHeadsUpContentView(compact)
            .setCustomBigContentView(expanded);
        if (showAccent) {
            builder.setColor(accent.intValue());
        }
        Intent launch = context.getPackageManager().getLaunchIntentForPackage(context.getPackageName());
        if (launch != null) {
            builder.setContentIntent(PendingIntent.getActivity(
                context, 0, launch, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
            ));
        }
        context.getSystemService(NotificationManager.class)
            .notify("rhythmquake_eew", nextId.incrementAndGet(), builder.build());
    }

    private static String text(Map<?, ?> frame, String key) {
        Object value = frame.get(key);
        return value instanceof String ? ((String) value).trim() : "";
    }

    private static String join(String separator, String first, String second) {
        if (first.isEmpty()) return second;
        if (second.isEmpty()) return first;
        return first + separator + second;
    }

    private static void setText(RemoteViews views, int id, String value) {
        views.setTextViewText(id, value);
        views.setViewVisibility(id, value.isEmpty() ? View.GONE : View.VISIBLE);
    }
}
