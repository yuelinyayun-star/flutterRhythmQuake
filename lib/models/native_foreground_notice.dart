import 'unified_quake_data.dart';

/// Foreground-only records consumed by the Windows notification port.
/// The Rust owner makes the decision. Transport resolves its existing view
/// inside onBatch, before the token pool can release any report.
enum NativeNoticeKind { eew, information }

/// Existing OS payload, not a widget or a host-provided localized template.
final class NativeWindowsNoticePayload {
  final String title;
  final String subtitle;
  final String body;
  final bool silent;

  const NativeWindowsNoticePayload._(
    this.title,
    this.subtitle,
    this.body,
    this.silent,
  );

  static NativeWindowsNoticePayload? _decode(Object? value) {
    if (value == null) return null;
    final fields = value as Map;
    if (fields['actions'] is! List || (fields['actions'] as List).isNotEmpty) {
      throw const FormatException(
        'Unexpected desktop EEW notification actions',
      );
    }
    return NativeWindowsNoticePayload._(
      fields['title'] as String,
      fields['subtitle'] as String,
      fields['body'] as String,
      fields['silent'] as bool,
    );
  }
}

final class NativeForegroundNotice {
  final int sequence;
  final int actionIndex;
  final int viewToken;
  final UnifiedQuakeData event;
  final bool isUpdate;
  final NativeNoticeKind kind;
  final NativeWindowsNoticePayload? windowsPayload;

  const NativeForegroundNotice._(
    this.sequence,
    this.actionIndex,
    this.viewToken,
    this.event,
    this.isUpdate,
    this.kind,
    this.windowsPayload,
  );

  static List<NativeForegroundNotice> decode(
    Map<String, dynamic> batch,
    Map<int, UnifiedQuakeData> views,
  ) {
    final rows = batch['foregroundNotices'] as List?;
    if (rows == null || rows.isEmpty) return const [];
    final actions = batch['actions'] as List;
    final posts = <NativeForegroundNotice>[];
    for (final row in rows) {
      final index = row['actionIndex'] as int;
      final token = row['viewToken'] as int;
      final update = row['isUpdate'] as bool;
      final sequence = row['sequence'] as int;
      final event = views[token];
      if (row['route'] != 'foreground' ||
          event == null ||
          index < 0 ||
          index >= actions.length ||
          sequence <= 0 ||
          (posts.isNotEmpty &&
              (posts.last.actionIndex >= index ||
                  posts.last.sequence + 1 != sequence))) {
        throw const FormatException('Invalid native foreground intent');
      }
      final action = actions[index] as List;
      if (action.length != 3 ||
          action[0] != 'effects' ||
          action[1] != token ||
          action[2] != update) {
        throw const FormatException('Unbound native foreground intent');
      }
      posts.add(
        NativeForegroundNotice._(
          sequence,
          index,
          token,
          event,
          update,
          NativeNoticeKind.values.byName(row['kind'] as String),
          NativeWindowsNoticePayload._decode(row['windowsPayload']),
        ),
      );
    }
    return List.unmodifiable(posts);
  }
}
