import 'package:capsicum_backends/capsicum_backends.dart' show MastodonAdapter;
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../provider/account_manager_provider.dart';
import '../../service/sentry_op_failure.dart';
import '../util/filter_labels.dart';
import '../widget/bottom_safe_area.dart';

/// フィルターの一覧 (#1047)。Mastodon の `api/v2/filters`。
///
/// ⚠ **入口の名前は SNS の本来の用語**（Mastodon は「フィルター」・2026-10-15 pooza
/// 判断）。Misskey のワードミュートは別の画面（#1290）で、ここは
/// [FilterSupport] を持つアダプターでだけ開く。設計は
/// `docs/filter-management-plan.md` 決定済み事項 5。
class FilterListScreen extends ConsumerStatefulWidget {
  const FilterListScreen({super.key});

  @override
  ConsumerState<FilterListScreen> createState() => _FilterListScreenState();
}

class _FilterListScreenState extends ConsumerState<FilterListScreen> {
  Future<List<ServerFilter>>? _filters;

  /// 一覧がどのアカウントのものか。⚠ 切り替えたら取り直す（前のアカウントの
  /// フィルターを、切替後のアカウントへ書き込ませない）。
  String? _loadedFor;
  bool _initialized = false;

  /// サーバーに v2 のフィルターの口が無い（Akkoma など・#1287）。新規作成を出さない。
  bool _unavailable = false;

  /// 取得して、失敗を 1 回だけ報告する。⚠ build の中で報告すると再描画のたびに
  /// 積まれるので、future の側で済ませる。
  Future<List<ServerFilter>> _load(FilterSupport support) async {
    final account = ref.read(currentAccountProvider);
    try {
      final filters = await support.getFilters();
      if (mounted && _unavailable) setState(() => _unavailable = false);
      return filters;
    } on FiltersUnavailable {
      // 口が無いサーバー（#1287）。⚠ 失敗ではないので報告しない。
      if (mounted) setState(() => _unavailable = true);
      rethrow;
    } catch (e, st) {
      reportOpFailure(
        tagKey: 'filter.list',
        operation: 'load',
        error: e,
        stackTrace: st,
        account: account,
      );
      rethrow;
    }
  }

  void _reload(FilterSupport support) {
    setState(() => _filters = _load(support));
  }

  Future<void> _open(ServerFilter? filter) async {
    final changed = await context.push<bool>(
      '/settings/filters/edit',
      extra: filter,
    );
    if (changed != true || !mounted) return;
    // ⚠ 開く前に掴んだアダプターでは読み直さない。編集の間にアカウントが
    // 替わっていたら、別のアカウントの一覧を出してしまう（#1047 のリリース前
    // レビュー）。替わっていれば build() が新しいアカウントで読み直す。
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is FilterSupport) _reload(adapter as FilterSupport);
  }

  @override
  Widget build(BuildContext context) {
    final adapter = ref.watch(currentAdapterProvider);
    final support = adapter is FilterSupport ? adapter as FilterSupport : null;
    final accountKey = ref.watch(currentAccountProvider)?.key.toStorageKey();
    if (support != null && (!_initialized || _loadedFor != accountKey)) {
      _initialized = true;
      _loadedFor = accountKey;
      _filters = _load(support);
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('フィルター'),
        actions: [
          if (support != null && !_unavailable)
            IconButton(
              icon: const Icon(Icons.add),
              tooltip: '新規作成',
              onPressed: () => _open(null),
            ),
        ],
      ),
      body: BottomSafeArea(
        child: support == null
            ? const Center(child: Text('このアカウントではフィルターを使えません'))
            : FutureBuilder<List<ServerFilter>>(
                future: _filters,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (snapshot.error is FiltersUnavailable) {
                    // ⚠ Akkoma は v1 のフィルターを読み込んで表示に当てている
                    // （#1444）。「使えない」と言うと、効いているのに効いて
                    // いないように読める。作る・変えるは #1445（v2.18）。
                    //
                    // ⚠⚠ **「Web で作った」と書かない。**akkoma-fe には
                    // `/api/v1/filters` を作る画面が無い。設定の「単語フィルタ」
                    // （`muteWords`）は #1462 で読むようにした。
                    //
                    // ⚠ 出すかどうかはアダプタに「当てているか」を聞く (#1461)。
                    // 以前は host の判定だけで、読み込めていなくても出ていた。
                    //
                    // ⚠ 単語フィルタは、akkoma-fe が欄を変えただけではサーバーへ
                    // 上げない（ほかの設定を変えたとき・全般タブで同期したときだけ）
                    // ので、入れた直後の語が無いことがある → 案内する
                    // （2026-12-12 pooza・上流には頼まない）。
                    final adapter = ref.read(currentAdapterProvider);
                    if (adapter is MastodonAdapter &&
                        adapter.appliesClientFilters) {
                      return const Center(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: Text(
                            'このサーバーに登録されているフィルターと、Web の設定の'
                            '「単語フィルタ」を読み込んで、表示に当てています。'
                            'この画面ではまだ作成・変更できません。\n'
                            'Web で変えた単語フィルタは、Web の設定がサーバーに'
                            '同期されてから、capsicum を起動し直すと反映されます。',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      );
                    }
                    return const Center(child: Text('このサーバーではフィルターを使えません'));
                  }
                  if (snapshot.hasError) {
                    return Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('読み込みに失敗しました'),
                          const SizedBox(height: 8),
                          TextButton(
                            onPressed: () => _reload(support),
                            child: const Text('再読み込み'),
                          ),
                        ],
                      ),
                    );
                  }
                  final filters = snapshot.data ?? const [];
                  return RefreshIndicator(
                    onRefresh: () async {
                      _reload(support);
                      // ⚠ 失敗は [_load] が報告し、FutureBuilder が画面に出す。
                      // ここで投げ直すと onRefresh の外へ漏れ、未処理エラーとして
                      // もう 1 度送られる (#1293)。
                      try {
                        await _filters;
                      } catch (_) {}
                    },
                    child: filters.isEmpty
                        ? ListView(
                            children: const [
                              SizedBox(height: 120),
                              Center(child: Text('フィルターはありません')),
                              SizedBox(height: 8),
                              Center(
                                child: Text(
                                  '右上の＋ボタンから作成できます',
                                  style: TextStyle(color: Colors.grey),
                                ),
                              ),
                            ],
                          )
                        : ListView.separated(
                            itemCount: filters.length,
                            separatorBuilder: (_, _) =>
                                const Divider(height: 1),
                            itemBuilder: (context, index) => _FilterRow(
                              filter: filters[index],
                              onTap: () => _open(filters[index]),
                            ),
                          ),
                  );
                },
              ),
      ),
    );
  }
}

class _FilterRow extends StatelessWidget {
  const _FilterRow({required this.filter, required this.onTap});

  final ServerFilter filter;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final expired = filter.isExpiredAt(DateTime.now());
    final contexts = FilterContext.values
        .where(filter.contexts.contains)
        .map(filterContextLabel)
        .join('・');
    final details = [
      filterActionLabel(filter.action),
      if (contexts.isNotEmpty) contexts,
      'キーワード ${filter.keywords.length} 件',
      if (expired)
        '期限切れ'
      else if (filter.expiresAt case final at?)
        '${formatFilterExpiry(at.toLocal())} まで',
    ].join(' ／ ');
    final mutedColor = Theme.of(context).disabledColor;
    return ListTile(
      leading: const Icon(Icons.filter_alt_outlined),
      title: Text(
        filter.title,
        style: expired ? TextStyle(color: mutedColor) : null,
      ),
      subtitle: Text(details),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}
