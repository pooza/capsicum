import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';

import '../../model/account.dart';
import '../../service/sentry_op_failure.dart';

/// 「ブロック」か「ミュート」か（Mastodon はドメインブロック、Misskey は
/// サーバーミュート・#1455）。
String serverBlockVerb(ServerBlockKind kind) => switch (kind) {
  ServerBlockKind.block => 'ブロック',
  ServerBlockKind.mute => 'ミュート',
};

/// 何が起きるか。⚠ ブロックで外れたフォローは、解除しても戻らない。
String serverBlockDescription(ServerBlockSupport support) =>
    switch (support.serverBlockKind) {
      ServerBlockKind.block when support.serverBlockRemovesFollows =>
        'このサーバーの人の投稿と通知が見えなくなり、フォロー関係が外れます。'
            '外れたフォロー関係は、ブロックを解除しても戻りません。',
      ServerBlockKind.block =>
        'このサーバーの人の投稿と通知が見えなくなります。'
            'フォローしている人の投稿と通知は、そのまま見えます。',
      ServerBlockKind.mute => 'このサーバーの人の投稿が、返信やリノートも含めて見えなくなります。',
    };

/// サーバーをブロック / ミュートするダイアログ (#1455)。遮ったらそのホスト名を、
/// やめたら null を返す。[host] を渡すと、そのサーバーに決めて確認だけ取る。
Future<String?> showBlockServerDialog(
  BuildContext context, {
  required Account account,
  required ServerBlockSupport support,
  String? host,
}) => showDialog<String>(
  context: context,
  builder: (_) =>
      BlockServerDialog(account: account, support: support, host: host),
);

class BlockServerDialog extends StatefulWidget {
  const BlockServerDialog({
    super.key,
    required this.account,
    required this.support,
    this.host,
  });

  final Account account;
  final ServerBlockSupport support;
  final String? host;

  @override
  State<BlockServerDialog> createState() => _BlockServerDialogState();
}

class _BlockServerDialogState extends State<BlockServerDialog> {
  final _controller = TextEditingController();
  String? _error;
  bool _sending = false;

  String get _verb => serverBlockVerb(widget.support.serverBlockKind);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_sending) return;
    final host = widget.host ?? normalizeServerHost(_controller.text);
    if (host == null) {
      setState(() => _error = 'サーバーのドメインを入力してください。');
      return;
    }
    final own = widget.account.key.host;
    if (host == (normalizeServerHost(own) ?? own.toLowerCase())) {
      setState(() => _error = '自分のサーバーは$_verbできません。');
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await widget.support.blockServer(host);
      if (!mounted) return;
      // ⚠ 別の画面が上に開いていたら、それを閉じない。
      final route = ModalRoute.of(context);
      if (route != null && route.isCurrent) {
        Navigator.pop(context, host);
      } else if (route != null) {
        Navigator.of(context).removeRoute(route, host);
      }
    } catch (e, st) {
      reportOpFailure(
        tagKey: 'moderation.op',
        operation: 'block_server',
        error: e,
        stackTrace: st,
        account: widget.account,
      );
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = '$_verbに失敗しました。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final host = widget.host;
    final error = _error;
    return PopScope(
      // ⚠ 送信中に閉じても、取り消したことにはならない。
      canPop: !_sending,
      child: AlertDialog(
        scrollable: true,
        title: Text(host == null ? 'サーバーを$_verb' : '$host を$_verbしますか？'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (host == null) ...[
              TextField(
                controller: _controller,
                enabled: !_sending,
                autofocus: true,
                autocorrect: false,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'ドメイン',
                  hintText: 'example.com',
                ),
                onSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: 12),
            ],
            Text(serverBlockDescription(widget.support)),
            if (error != null) ...[
              const SizedBox(height: 8),
              Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: _sending ? null : () => Navigator.pop(context),
            child: const Text('キャンセル'),
          ),
          TextButton(
            onPressed: _sending ? null : _submit,
            child: _sending
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(_verb),
          ),
        ],
      ),
    );
  }
}
