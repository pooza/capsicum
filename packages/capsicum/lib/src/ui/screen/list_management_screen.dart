import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../provider/account_manager_provider.dart';
import '../../provider/list_provider.dart';
import '../../util/action_labels.dart';
import '../../util/exception_scrub.dart';
import '../util/op_error.dart';
import '../widget/bottom_safe_area.dart';
import '../widget/list_settings_dialog.dart';

class ListManagementScreen extends ConsumerWidget {
  const ListManagementScreen({super.key});

  /// 「カスタムフィード」/「リスト」(#1373)。ダイアログや通知はタップの時点の
  /// アカウントで決める。
  static String _label(WidgetRef ref) =>
      listLabelFrom(ref.read(currentAdapterProvider));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final listsAsync = ref.watch(listsProvider);
    final label = listLabelFrom(ref.watch(currentAdapterProvider));

    return Scaffold(
      appBar: AppBar(
        title: Text('$label管理'),
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
        actions: [
          IconButton(
            icon: const Icon(Icons.add),
            tooltip: '新規作成',
            onPressed: () => _showCreateDialog(context, ref),
          ),
        ],
      ),
      body: BottomSafeArea(
        child: listsAsync.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, _) => const Center(child: Text('読み込みに失敗しました')),
          data: (lists) {
            if (lists.isEmpty) {
              return Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.list, size: 48, color: Colors.grey),
                    const SizedBox(height: 16),
                    Text('$labelがありません'),
                    const SizedBox(height: 8),
                    Text(
                      '右上の＋ボタンから$labelを作成できます',
                      style: const TextStyle(color: Colors.grey),
                    ),
                  ],
                ),
              );
            }
            return ListView.separated(
              itemCount: lists.length,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final list = lists[index];
                return ListTile(
                  leading: const Icon(Icons.list),
                  title: Text(list.title),
                  onTap: () => context.push('/lists/members', extra: list),
                  trailing: IconButton(
                    icon: const Icon(Icons.more_horiz),
                    tooltip: '$labelの操作',
                    onPressed: () => _showActionSheet(context, ref, list),
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }

  void _showCreateDialog(BuildContext context, WidgetRef ref) {
    final controller = TextEditingController();
    final label = _label(ref);
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('$labelを作成'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(hintText: '$label名'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('キャンセル'),
          ),
          TextButton(
            onPressed: () {
              final title = controller.text.trim();
              if (title.isEmpty) return;
              Navigator.pop(dialogContext);
              _createList(context, ref, title);
            },
            child: const Text('作成'),
          ),
        ],
      ),
    );
  }

  void _showActionSheet(BuildContext context, WidgetRef ref, PostList list) {
    showModalBottomSheet(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.people),
              title: const Text('メンバー'),
              onTap: () {
                Navigator.pop(sheetContext);
                context.push('/lists/members', extra: list);
              },
            ),
            ListTile(
              leading: const Icon(Icons.edit),
              title: const Text('名前を変更'),
              onTap: () {
                Navigator.pop(sheetContext);
                _showRenameDialog(context, ref, list);
              },
            ),
            // リストの設定 (#1211)。⚠ そのサーバーが持つ項目が無ければ出さない。
            if (list.hasSettings)
              ListTile(
                leading: const Icon(Icons.tune),
                title: const Text('設定'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _showSettings(context, ref, list);
                },
              ),
            ListTile(
              leading: const Icon(Icons.delete, color: Colors.red),
              title: const Text('削除', style: TextStyle(color: Colors.red)),
              onTap: () {
                Navigator.pop(sheetContext);
                _showDeleteDialog(context, ref, list);
              },
            ),
          ],
        ),
      ),
    );
  }

  void _showRenameDialog(BuildContext context, WidgetRef ref, PostList list) {
    final controller = TextEditingController(text: list.title);
    final label = _label(ref);
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('$label名を変更'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(hintText: '$label名'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('キャンセル'),
          ),
          TextButton(
            onPressed: () {
              final title = controller.text.trim();
              if (title.isEmpty || title == list.title) return;
              Navigator.pop(dialogContext);
              _updateList(context, ref, list.id, title);
            },
            child: const Text('変更'),
          ),
        ],
      ),
    );
  }

  /// リストの設定を見て、変える (#1211)。
  Future<void> _showSettings(
    BuildContext context,
    WidgetRef ref,
    PostList list,
  ) async {
    // ⚠ ダイアログを開く前に確定させる（閉じたあとに `ref` を読まない）。
    final messenger = ScaffoldMessenger.of(context);
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null || adapter is! ListSupport) return;
    final label = listLabelFrom(adapter);

    final change = await showListSettingsDialog(context, list);
    if (change == null) return;
    Object? error;
    try {
      await (adapter as ListSupport).updateListSettings(
        list.id,
        repliesPolicy: change.repliesPolicy,
        exclusive: change.exclusive,
        isPublic: change.isPublic,
      );
    } catch (e) {
      debugLogException('List settings update error', e);
      error = e;
    }
    // ⚠ 通信の間に画面を離れていたら、`ref` も SnackBar も触らない（PR #1285 の
    // Codex P2）。破棄済みの `ref` で投げ、成功した変更が失敗の表示に落ちる。
    if (!context.mounted) return;
    if (error == null) {
      ref.invalidate(listsProvider);
      messenger.showSnackBar(
        SnackBar(content: Text('$label「${list.title}」の設定を変更しました')),
      );
    } else {
      messenger.showSnackBar(
        SnackBar(content: Text('設定の変更に失敗しました\n${summarizeOpError(error)}')),
      );
    }
  }

  void _showDeleteDialog(BuildContext context, WidgetRef ref, PostList list) {
    final label = _label(ref);
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('$labelを削除'),
        content: Text('$label「${list.title}」を削除しますか？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('キャンセル'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              _deleteList(context, ref, list);
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('削除'),
          ),
        ],
      ),
    );
  }

  Future<void> _createList(
    BuildContext context,
    WidgetRef ref,
    String title,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null || adapter is! ListSupport) return;
    final label = listLabelFrom(adapter);
    try {
      await (adapter as ListSupport).createList(title);
      ref.invalidate(listsProvider);
      messenger.showSnackBar(SnackBar(content: Text('$label「$title」を作成しました')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('$labelの作成に失敗しました')));
    }
  }

  Future<void> _updateList(
    BuildContext context,
    WidgetRef ref,
    String id,
    String title,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null || adapter is! ListSupport) return;
    final label = listLabelFrom(adapter);
    try {
      await (adapter as ListSupport).updateList(id, title);
      ref.invalidate(listsProvider);
      messenger.showSnackBar(
        SnackBar(content: Text('$label名を「$title」に変更しました')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('$label名の変更に失敗しました')));
    }
  }

  Future<void> _deleteList(
    BuildContext context,
    WidgetRef ref,
    PostList list,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null || adapter is! ListSupport) return;
    final label = listLabelFrom(adapter);
    try {
      await (adapter as ListSupport).deleteList(list.id);
      ref.invalidate(listsProvider);
      messenger.showSnackBar(
        SnackBar(content: Text('$label「${list.title}」を削除しました')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('$labelの削除に失敗しました')));
    }
  }
}
