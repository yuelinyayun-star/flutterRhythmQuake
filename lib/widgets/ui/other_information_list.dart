import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../state/other_information.dart';

String _time(DateTime? time) =>
    time == null ? '' : DateFormat('MM/dd HH:mm').format(time.toLocal());

/// "Other information" rows above the earthquake list (desktop and phone).
/// Hidden when there is nothing; tapping a row opens its detail page.
class OtherInformationStrip extends StatelessWidget {
  const OtherInformationStrip({
    super.key,
    required this.items,
    this.scale = 1,
    this.maxRows = 3,
  });

  final ValueListenable<List<OtherInformationItem>> items;
  final double scale;
  final int maxRows;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<OtherInformationItem>>(
      valueListenable: items,
      builder: (context, list, _) {
        if (list.isEmpty) return const SizedBox.shrink();
        return Container(
          key: const ValueKey('other-information-strip'),
          margin: EdgeInsets.symmetric(vertical: 4 * scale),
          padding: EdgeInsets.symmetric(vertical: 4 * scale),
          decoration: BoxDecoration(
            color: const Color(0xCC121318),
            borderRadius: BorderRadius.circular(8 * scale),
            border: Border.all(color: const Color(0x21FFFFFF)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(
                  10 * scale,
                  2 * scale,
                  10 * scale,
                  2 * scale,
                ),
                child: Text(
                  '其他情报',
                  style: TextStyle(
                    color: Colors.white54,
                    fontSize: 10 * scale,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              for (final item in list.take(maxRows))
                OtherInformationTile(
                  item: item,
                  scale: scale,
                  list: items is OtherInformationList
                      ? items as OtherInformationList
                      : null,
                ),
              if (list.length > maxRows)
                TextButton(
                  onPressed: () => Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => _OtherInformationAllPage(items: items),
                    ),
                  ),
                  child: Text(
                    '全部 ${list.length} 条',
                    style: TextStyle(fontSize: 11 * scale),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class OtherInformationTile extends StatelessWidget {
  const OtherInformationTile({
    super.key,
    required this.item,
    this.scale = 1,
    this.list,
  });

  final OtherInformationItem item;
  final double scale;

  /// Supplies the "new" mark; opening the detail clears it.
  final OtherInformationList? list;

  @override
  Widget build(BuildContext context) {
    final unseen = list?.unseen;
    if (unseen == null) return _tile(context, false);
    return ValueListenableBuilder<Set<String>>(
      valueListenable: unseen,
      builder: (context, set, _) =>
          _tile(context, set.contains(item.signature)),
    );
  }

  Widget _tile(BuildContext context, bool isNew) {
    final color = Color(item.color);
    return InkWell(
      key: ValueKey('other-information-${item.key}'),
      onTap: () {
        list?.markSeen(item);
        Navigator.of(context).push<void>(
          MaterialPageRoute(
            builder: (_) => OtherInformationDetailPage(item: item),
          ),
        );
      },
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: 10 * scale,
          vertical: 5 * scale,
        ),
        child: Row(
          children: [
            Container(
              padding: EdgeInsets.symmetric(
                horizontal: 6 * scale,
                vertical: 2 * scale,
              ),
              decoration: BoxDecoration(
                color: color.withAlpha(0x33),
                borderRadius: BorderRadius.circular(4 * scale),
                border: Border.all(color: color.withAlpha(0x99)),
              ),
              child: Text(
                item.label,
                style: TextStyle(
                  color: color,
                  fontSize: 10 * scale,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            SizedBox(width: 8 * scale),
            if (isNew) ...[
              Container(
                key: const ValueKey('other-information-new'),
                padding: EdgeInsets.symmetric(horizontal: 4 * scale),
                decoration: BoxDecoration(
                  color: const Color(0xFFFF5252),
                  borderRadius: BorderRadius.circular(3 * scale),
                ),
                child: Text(
                  '新',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 9 * scale,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              SizedBox(width: 6 * scale),
            ],
            Expanded(
              child: Text(
                item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: item.canceled ? Colors.white38 : Colors.white,
                  fontSize: 12 * scale,
                  decoration: item.canceled ? TextDecoration.lineThrough : null,
                ),
              ),
            ),
            SizedBox(width: 6 * scale),
            Text(
              _time(item.time),
              style: TextStyle(color: Colors.white54, fontSize: 10 * scale),
            ),
            Icon(Icons.chevron_right, size: 14 * scale, color: Colors.white38),
          ],
        ),
      ),
    );
  }
}

/// Detail page without a map (plan 3-1): title, tag, time and the text.
class OtherInformationDetailPage extends StatelessWidget {
  const OtherInformationDetailPage({super.key, required this.item});

  final OtherInformationItem item;

  @override
  Widget build(BuildContext context) {
    final color = Color(item.color);
    return Scaffold(
      backgroundColor: const Color(0xFF0B0C10),
      appBar: AppBar(
        backgroundColor: const Color(0xFF121318),
        foregroundColor: Colors.white,
        title: Text(item.label, style: const TextStyle(fontSize: 16)),
      ),
      body: SelectionArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
          children: [
            Text(
              item.title,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: color.withAlpha(0x33),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    item.canceled ? '${item.label}（取消）' : item.label,
                    style: TextStyle(color: color, fontSize: 12),
                  ),
                ),
                if (item.time != null)
                  Text(
                    DateFormat('yyyy/MM/dd HH:mm').format(item.time!.toLocal()),
                    style: const TextStyle(color: Colors.white60, fontSize: 12),
                  ),
                if (item.source.isNotEmpty)
                  Text(
                    item.source,
                    style: const TextStyle(color: Colors.white38, fontSize: 12),
                  ),
              ],
            ),
            for (final (heading, text) in item.sections)
              if (text.trim().isNotEmpty) ...[
                const SizedBox(height: 16),
                if (heading.isNotEmpty) ...[
                  Text(
                    heading,
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                ],
                Text(
                  text.trim(),
                  style: const TextStyle(
                    color: Color(0xFFE2E8F0),
                    fontSize: 14,
                    height: 1.6,
                  ),
                ),
              ],
          ],
        ),
      ),
    );
  }
}

class _OtherInformationAllPage extends StatelessWidget {
  const _OtherInformationAllPage({required this.items});

  final ValueListenable<List<OtherInformationItem>> items;

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: const Color(0xFF0B0C10),
    appBar: AppBar(
      backgroundColor: const Color(0xFF121318),
      foregroundColor: Colors.white,
      title: const Text('其他情报', style: TextStyle(fontSize: 16)),
    ),
    body: ValueListenableBuilder<List<OtherInformationItem>>(
      valueListenable: items,
      builder: (context, list, _) => ListView(
        children: [
          for (final item in list)
            OtherInformationTile(
              item: item,
              list: items is OtherInformationList
                  ? items as OtherInformationList
                  : null,
            ),
        ],
      ),
    ),
  );
}
