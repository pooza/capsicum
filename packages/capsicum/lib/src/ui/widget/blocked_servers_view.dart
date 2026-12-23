import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';

import '../../model/account.dart';
import '../../service/sentry_op_failure.dart';
import 'block_server_dialog.dart';

/// ブロック / ミュート中のサーバーの一覧 (#1455)。
///
/// ⚠ [account] ごとに `key` を変えて作り直す（一覧も解除済みの印も、
/// そのアカウントのもの）。
class BlockedServersView extends StatefulWidget {
  const BlockedServersView({
    super.key,
    required this.account,
    required this.support,
  });

  final Account account;
  final ServerBlockSupport support;

  @override
  State<BlockedServersView> createState() => _BlockedServersViewState();
}

class _BlockedServersViewState extends State<BlockedServersView>
    with AutomaticKeepAliveClientMixin {
  final _hosts = <String>[];
  String? _nextCursor;
  bool _loading = true;
  bool _failed = false;

  /// 解除済み。⚠ 行は消さずに描き分ける（ユーザーの一覧と同じ理由）。
  final _released = <String>{};
  final _inFlight = <String>{};

  String get _verb => serverBlockVerb(widget.support.serverBlockKind);

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({String? cursor}) async {
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await widget.support.getBlockedServers(cursor: cursor);
      if (!mounted) return;
      setState(() {
        if (cursor == null) {
          _hosts.clear();
          _released.clear();
        }
        // 読んでいる間に自分で足したサーバーが、二重に並ばないようにする。
        _hosts.addAll(page.hosts.where((h) => !_hosts.contains(h)));
        _nextCursor = page.nextCursor;
        _loading = false;
      });
    } catch (e, st) {
      _report('list_servers', e, st);
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  void _report(String operation, Object error, StackTrace stackTrace) =>
      reportOpFailure(
        tagKey: 'moderation.op',
        operation: operation,
        error: error,
        stackTrace: stackTrace,
        account: widget.account,
      );

  Future<void> _add() async {
    final messenger = ScaffoldMessenger.of(context);
    final host = await showBlockServerDialog(
      context,
      account: widget.account,
      support: widget.support,
    );
    if (host == null) return;
    messenger.showSnackBar(SnackBar(content: Text('$host を$_verbしました')));
    if (!mounted) return;
    setState(() {
      _released.remove(host);
      _hosts
        ..remove(host)
        ..insert(0, host);
    });
  }

  Future<void> _release(String host) async {
    if (!_inFlight.add(host)) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() {});
    var released = false;
    try {
      await widget.support.unblockServer(host);
      released = true;
    } catch (e, st) {
      _report('unblock_server', e, st);
    }
    messenger.showSnackBar(
      SnackBar(
        content: Text(released ? '$host の$_verbを解除しました' : '$_verbの解除に失敗しました'),
      ),
    );
    if (!mounted) return;
    setState(() {
      _inFlight.remove(host);
      if (released) _released.add(host);
    });
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final next = _nextCursor;
    return ListView(
      children: [
        ListTile(
          leading: const Icon(Icons.add),
          title: Text('サーバーを$_verb'),
          onTap: _add,
        ),
        const Divider(height: 1),
        for (final host in _hosts)
          ListTile(
            leading: const Icon(Icons.dns_outlined),
            title: Text(host),
            trailing: _released.contains(host)
                ? const Text('解除しました')
                : TextButton(
                    onPressed: _inFlight.contains(host)
                        ? null
                        : () => _release(host),
                    child: Text('$_verbを解除'),
                  ),
          ),
        if (_loading)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_failed)
          ListTile(
            title: const Text('取得に失敗しました'),
            trailing: TextButton(
              onPressed: () => _load(cursor: next),
              child: const Text('再試行'),
            ),
          )
        else if (next != null)
          TextButton(
            onPressed: () => _load(cursor: next),
            child: const Text('もっと見る'),
          )
        else if (_hosts.isEmpty)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Center(child: Text('$_verb中のサーバーはありません')),
          ),
      ],
    );
  }
}
