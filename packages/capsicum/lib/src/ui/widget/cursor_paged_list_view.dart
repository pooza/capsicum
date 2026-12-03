import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../provider/account_manager_provider.dart';
import '../../service/sentry_op_failure.dart';
import '../../util/exception_scrub.dart';
import '../util/op_error.dart';
import '../util/scroll_thresholds.dart';
import 'retry_error_view.dart';

/// 1 ページぶんの取得。`nextCursor` が null なら打ち止め。
typedef CursorPageFetcher<T> =
    Future<({List<T> items, String? nextCursor})> Function(String? cursor);

/// 取得した 1 ページを加工してから並べる（isCat の補完など）。
///
/// ⚠ **`ref` は呼ばれた時点のものを渡す。**呼び出し側が build 時の `ref` を
/// クロージャに閉じ込めると、await をまたいだあとに dispose 済みの `ref` を
/// 読む形（#1064）になりやすい。ここは `mounted` を確かめた直後に呼ぶので、
/// 渡された `ref` は生きている。
typedef CursorPageEnricher<T> =
    Future<List<T>> Function(WidgetRef ref, List<T> items);

/// カーソルページングの一覧 (#1083-A)。
///
/// ## なぜ集約したか
///
/// ⚠⚠ **同じ骨格が 4 本手書きされていた** — `UserListView` /
/// `PostListScreen` / `FollowedHashtagsScreen`（+ `UserListView` を包む
/// `ModerationListScreen` / `FollowRequestsScreen`）。`diff -w` で見ると
/// `post_list_screen` と `followed_hashtags_screen` は **fetcher をコールバックで
/// 受けるかインライン展開するかを除いて完全に同型**で、`UserListView` の差分も
/// `enrichUsers` の 1 段だけだった。
///
/// ⚠ **汎用化の意図は既にあったのに適用漏れだった。**同じリリースで
/// `PostListScreen` という汎用画面を作りながら、その 2 コミット前の
/// `FollowedHashtagsScreen` が同じ骨格を手書きしている。
///
/// ⚠⚠ **既に揺れが発生していた**（理由の記載なし）:
///
/// | | プリフェッチ閾値 | ページサイズ |
/// | --- | --- | --- |
/// | `post_list_screen` | 600 | fetcher 側 |
/// | `user_list_screen` | 600 | fetcher 側 |
/// | `followed_hashtags_screen` | **400** | **40（画面が持つ）** |
///
/// → **閾値は 600 に揃え**（多数派・理由の記載があるのもこちら）、**ページサイズは
/// fetcher 側に閉じ込める**（`limit` はサーバーの都合なので、渡す側が知っている）。
///
/// ## ⚠ ここに集めた「レビューで積み上がった振る舞い」を落とさないこと
///
/// 4 本それぞれに、別々のレビューで足された守りが入っていた。**集約は、その
/// どれか 1 つでも落とすと退行になる。**
///
/// 1. **「0 件」と「引けない」を混ぜない**（#1041 と同じ趣旨）。取得に失敗した
///    ときに「ブロック中のユーザーはいません」「フォロー中のタグはありません」と
///    出すと、**アカウントの状態について誤った事実を断言する**。ブロックが消えたと
///    誤解して再ブロックしに行く、といった実害が出る
/// 2. **世代カウンタ**（#1083-B / `4692b067`）。引っ張って更新と追加読み込みが
///    交差すると、遅れて着いた `_loadMore` が**新しい 1 ページ目に古い 2 ページ目を
///    連結**し、カーソルも巻き戻る。⚠ `_load` は `_loadingMore` も落とす
/// 3. **継続の判定は件数ではなく `nextCursor` の有無**。サーバーはフィルタで件数を
///    減らしたうえで next リンクを返すことがある
/// 4. **引っ張って更新で `_loading` を立てない**。立てると三項の分岐が変わって
///    `RefreshIndicator` ごとアンマウントされ、**引っぱったスピナーが即座に消える**
///
/// ## ⚠ v1.64 のリリース前レビューで足した守り
///
/// 5. **追加読み込みは、使ったカーソルが今も最新のときだけ採用する。**世代だけ
///    では足りなかった —— `load()` が世代を上げたあと 1 ページ目が返る前に
///    スクロール通知が来ると、`_loadMore` は**新しい世代**と**古いカーソル**を
///    組にして取りに行き、世代の一致をすり抜けて古いページを連結していた
/// 6. **追加読み込みが失敗したら自動の先読みを止める。**失敗しても `_hasMore`
///    は立ったままなので、末尾でスクロール通知が来るたびに再取得→即失敗→
///    Sentry への報告を繰り返していた（#1083-D で報告を足したため、枠を食う）。
///    画面にも何も出なかった。末尾に「再試行」を出し、押すか引っ張って更新で
///    解除する
class CursorPagedListView<T> extends ConsumerStatefulWidget {
  const CursorPagedListView({
    super.key,
    required this.fetcher,
    required this.itemBuilder,
    required this.emptyMessage,
    required this.debugLabel,
    required this.tagKey,
    this.enrich,
    this.footer,
    this.emptyPlaceholder,
  });

  final CursorPageFetcher<T> fetcher;
  final Widget Function(BuildContext context, T item) itemBuilder;

  /// 一覧が空のときの文言。⚠ **失敗時には出さない**（上の 1）。
  final String emptyMessage;

  /// `debugLogException` に載せる識別子（`UserListView` 等）。
  final String debugLabel;

  /// Sentry の `reportOpFailure` に渡す tag キー (#1083-D)。
  ///
  /// ⚠ **一覧が空になる失敗を観測できるようにするため必須にしてある。**
  /// 集約前の 5 画面はどれも `debugLogException` 止まりで、**release では
  /// breadcrumb にしかならない**（別のイベントが送られない限り Sentry に出ない）。
  /// `chat_provider` には `chat.room.list` / `chat.list`（旧 `…load_more`）という先例が
  /// あったのに、新しい一覧はそれに倣っていなかった。
  ///
  /// 形は `<領域>.op` / `<領域>.<経路>`（正本は `sentry_op_failure.dart` の
  /// doc・#1083-E）。`operation` は `load` / `load_more` をこの widget が入れる。
  final String tagKey;

  /// 取得したページの加工。省略時は素通し。
  final CursorPageEnricher<T>? enrich;

  /// 一覧を最後まで読んだあと、末尾に置く注記 (#1432)。空のときは出さない
  /// （空のときに出すものは [emptyPlaceholder]）。
  final Widget? footer;

  /// 空のとき [emptyMessage] の代わりに出すもの (#1432)。
  final Widget? emptyPlaceholder;

  @override
  ConsumerState<CursorPagedListView<T>> createState() =>
      _CursorPagedListViewState<T>();
}

class _CursorPagedListViewState<T>
    extends ConsumerState<CursorPagedListView<T>> {
  /// 末尾から何 px 手前で次のページを取りに行くか。
  ///
  /// ⚠ **画面ごとに変えない (#1083-A)。**`followed_hashtags_screen` だけ 400
  /// だったが、理由の記載が無かった。**揺れは意図ではなく写し間違い**として
  /// 多数派の 600 に揃えた。⚠ 値の正本は [kLoadMoreScrollThreshold]
  /// （`scroll_thresholds.dart`）。変えるなら**そちらを 1 箇所直し、理由を書く**。
  static const _prefetchThreshold = kLoadMoreScrollThreshold;

  final _scrollController = ScrollController();
  List<T> _items = [];
  String? _nextCursor;
  bool _loading = true;
  bool _loadingMore = false;
  bool _hasMore = true;

  /// 初回取得の失敗。⚠ **「0 件」と描き分けるために要る**（クラス doc の 1）。
  Object? _error;

  /// 追加読み込みの失敗。立っている間は自動の先読みをしない（クラス doc の 6）。
  Object? _loadMoreError;

  /// 取得の世代（クラス doc の 2）。
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    load();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - _prefetchThreshold) {
      _loadMore();
    }
  }

  Future<List<T>> _enrich(List<T> items) async {
    final enrich = widget.enrich;
    if (enrich == null) return items;
    return enrich(ref, items);
  }

  /// 先頭から取り直す。`RefreshIndicator` と再試行ボタンの両方から呼ぶ。
  Future<void> load() async {
    final generation = ++_generation;
    try {
      final result = await widget.fetcher(null);
      if (!mounted || generation != _generation) return;
      final items = await _enrich(result.items);
      if (!mounted || generation != _generation) return;
      setState(() {
        // ⚠ in-flight の追加読み込みが無効になったことを UI に反映する。
        _loadingMore = false;
        _loadMoreError = null;
        _items = items;
        _nextCursor = result.nextCursor;
        _loading = false;
        _error = null;
        _hasMore = result.nextCursor != null;
      });
    } catch (e, st) {
      debugLogException('${widget.debugLabel} load error', e);
      // ⚠ **`mounted` を見る前に報告する (#1083-D)。**画面を閉じた直後の失敗も
      // 観測したい（一覧が出ないので閉じられた、という順序が普通にある）。
      _report('load', e, st);
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        _error = e;
      });
    }
  }

  Future<void> _loadMore() async {
    // ⚠ 失敗が立っている間は自動では取りに行かない（クラス doc の 6）。
    if (_loadingMore || !_hasMore || _items.isEmpty || _loadMoreError != null) {
      return;
    }
    // 着地時に load が走り直していたら、この結果は古いページなので捨てる。
    final generation = _generation;
    // ⚠ **使ったカーソルも控える**（クラス doc の 5）。世代だけでは、load の
    // 1 ページ目が返る前に始まった追加読み込みをすり抜けさせる。
    final cursor = _nextCursor;
    bool stale() =>
        !mounted || generation != _generation || cursor != _nextCursor;
    setState(() => _loadingMore = true);
    try {
      final result = await widget.fetcher(cursor);
      if (stale()) return;
      final items = await _enrich(result.items);
      if (stale()) return;
      setState(() {
        _items = [..._items, ...items];
        _nextCursor = result.nextCursor;
        _loadingMore = false;
        _hasMore = result.nextCursor != null;
      });
    } catch (e, st) {
      debugLogException('${widget.debugLabel} loadMore error', e);
      _report('load_more', e, st);
      if (stale()) return;
      setState(() {
        _loadingMore = false;
        _loadMoreError = e;
      });
    }
  }

  /// 末尾の「再試行」から。
  void _retryLoadMore() {
    setState(() => _loadMoreError = null);
    _loadMore();
  }

  /// 取得失敗を Sentry へ (#1083-D)。
  ///
  /// ⚠ **`ref.accountForReport` を使う (#1064)。**`await` をまたいだあとに
  /// `ref.read` すると、dispose 済みの `ref` で例外が飛んで**失敗の報告自体が
  /// 失敗する**（＝成功が「失敗」に化けるのと同型）。
  void _report(String operation, Object error, StackTrace stackTrace) {
    reportOpFailure(
      tagKey: widget.tagKey,
      operation: operation,
      error: error,
      stackTrace: stackTrace,
      account: ref.accountForReport,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());

    // ⚠ **失敗を「0 件」と描き分ける**（クラス doc の 1）。
    final error = _error;
    if (error != null) {
      return RetryErrorView(
        message: '読み込みに失敗しました\n${summarizeOpError(error)}',
        onRetry: () {
          setState(() {
            _loading = true;
            _error = null;
          });
          load();
        },
      );
    }

    if (_items.isEmpty) {
      return Center(
        child: widget.emptyPlaceholder ?? Text(widget.emptyMessage),
      );
    }

    // ⚠ 続きがあるうちは出さない（読み込み中・再試行の行と場所を取り合わない）。
    final footer = _hasMore ? null : widget.footer;
    final showsTail = _loadingMore || _loadMoreError != null;

    return RefreshIndicator(
      // ⚠ **`_loading` を立てない**（クラス doc の 4）。
      onRefresh: load,
      child: ListView.separated(
        controller: _scrollController,
        itemCount: _items.length + (showsTail || footer != null ? 1 : 0),
        separatorBuilder: (_, _) => const Divider(height: 1),
        itemBuilder: (context, index) {
          if (index >= _items.length && _loadMoreError != null) {
            // ⚠ 失敗を黙らない（クラス doc の 6）。自動では取り直さない。
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Text(
                    '続きを読み込めませんでした',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  TextButton(
                    onPressed: _retryLoadMore,
                    child: const Text('再試行'),
                  ),
                ],
              ),
            );
          }
          if (index >= _items.length && footer != null) return footer;
          if (index >= _items.length) {
            return const Padding(
              padding: EdgeInsets.all(16),
              child: Center(child: CircularProgressIndicator()),
            );
          }
          return widget.itemBuilder(context, _items[index]);
        },
      ),
    );
  }
}
