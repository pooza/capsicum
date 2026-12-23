import 'package:flutter/material.dart';

import '../../service/compose_draft_store.dart';
import '../util/relative_time.dart';

/// 退避してある書きかけを選ぶシート (#1480)。選ばれた置き場の名前を返す。
///
/// 投稿バーから広げた・共有したなど、本文が入った状態で投稿フォームを開いたとき、
/// 先にあった書きかけは上書きせずにここへ移してある（[ComposeDraftStore.stashed]）。
Future<String?> showStashedDraftsSheet(
  BuildContext context, {
  required List<StashedComposeDraft> drafts,
  required Future<void> Function(String slot) onDelete,
}) => showModalBottomSheet<String>(
  context: context,
  showDragHandle: true,
  builder: (context) => _StashedDraftsSheet(drafts: drafts, onDelete: onDelete),
);

/// 一覧に出す 1 行。本文が無ければ CW、それも無ければ中身の種類を言う。
String stashedDraftTitle(ComposeDraft draft) {
  final text = draft.text.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (text.isNotEmpty) return text;
  final cw = draft.cwText.trim();
  if (cw.isNotEmpty) return cw;
  return draft.attachmentCount > 0 ? '（添付だけ）' : '（本文なし）';
}

class _StashedDraftsSheet extends StatefulWidget {
  const _StashedDraftsSheet({required this.drafts, required this.onDelete});

  final List<StashedComposeDraft> drafts;
  final Future<void> Function(String slot) onDelete;

  @override
  State<_StashedDraftsSheet> createState() => _StashedDraftsSheetState();
}

class _StashedDraftsSheetState extends State<_StashedDraftsSheet> {
  late final _drafts = [...widget.drafts];

  Future<void> _delete(StashedComposeDraft entry) async {
    setState(() => _drafts.remove(entry));
    await widget.onDelete(entry.slot);
    if (mounted && _drafts.isEmpty) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          for (final entry in _drafts)
            ListTile(
              key: ValueKey(entry.slot),
              title: Text(
                stashedDraftTitle(entry.draft),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: switch (entry.draft.savedAt) {
                final savedAt? => Text(formatRelativeTime(savedAt)),
                null => null,
              },
              trailing: IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: '削除',
                onPressed: () => _delete(entry),
              ),
              onTap: () => Navigator.pop(context, entry.slot),
            ),
        ],
      ),
    );
  }
}
