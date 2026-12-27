import 'package:flutter/material.dart';

import '../../service/compose_draft_store.dart';
import '../../service/sentry_op_failure.dart';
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
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('書きかけを削除'),
        content: const Text('この書きかけを削除しますか？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('キャンセル'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('削除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await widget.onDelete(entry.slot);
    } catch (e, st) {
      reportOpFailure(
        tagKey: 'compose.op',
        operation: 'draft_delete_stashed',
        error: e,
        stackTrace: st,
      );
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('書きかけを削除できませんでした')));
      }
      return;
    }
    if (!mounted) return;
    setState(() => _drafts.remove(entry));
    // ⚠ 閉じる途中なら、下の画面まで閉じない。
    if (_drafts.isEmpty && (ModalRoute.of(context)?.isCurrent ?? false)) {
      Navigator.pop(context);
    }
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
              subtitle: Text(
                [
                  if (entry.draft.origin case final origin?)
                    origin.startsWith('reply:') ? '返信' : '引用',
                  if (entry.draft.savedAt case final savedAt?)
                    formatRelativeTime(savedAt),
                ].join(' ・ '),
              ),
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
