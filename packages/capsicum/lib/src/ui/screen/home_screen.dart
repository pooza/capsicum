import 'dart:async';
import 'dart:io';

import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import '../../../main.dart' show appLaunchStopwatch;
import '../../model/offline_account.dart';
import '../../platform/platform_info.dart';
import '../../provider/account_manager_provider.dart';
import '../../provider/announcement_provider.dart';
import '../../provider/deck_provider.dart';
import '../../provider/hashtag_provider.dart';
import '../../provider/list_provider.dart';
import '../../provider/marker_provider.dart';
import '../../provider/preferences_provider.dart';
import '../../provider/server_config_provider.dart';
import '../../provider/tab_selection_provider.dart';
import '../../provider/timeline_provider.dart';
import '../../provider/update_check_provider.dart';
import '../../service/foreground_ticker.dart';
import '../../service/secure_storage_health.dart';
import '../../service/update_checker.dart';
import '../../util/startup_trace.dart';
import '../util/deck_navigation.dart';
import '../util/deck_notification_fallback.dart';
import '../util/deck_tabs.dart';
import '../util/keyboard_list_navigation.dart';
import '../util/mouse_drag_scroll_behavior.dart';
import '../util/offline_account_display.dart';
import '../util/stream_connection_display.dart';
import '../widget/bottom_safe_area.dart';
import '../widget/emoji_text.dart';
import '../widget/filter_scope.dart';
import '../widget/fitted_label_text.dart';
import '../widget/home_drawer.dart';
import '../widget/home_menu.dart';
import '../widget/livecure_filter_button.dart';
import '../widget/notification_bell_button.dart';
import '../widget/notification_filter_button.dart';
import '../widget/post_tile.dart';
import '../widget/scroll_jump_buttons.dart';
import '../widget/server_badge.dart';
import '../widget/simple_post_bar.dart';
import '../widget/tab_management_sheet.dart';
import '../widget/timeline_older_prompt.dart';
import '../widget/user_avatar.dart';
import 'announcement_screen.dart';
import 'channel_timeline_screen.dart';
import 'notification_screen.dart';

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen>
    with WidgetsBindingObserver, KeyboardListNavigation {
  final _itemScrollController = ItemScrollController();
  final _itemPositionsListener = ItemPositionsListener.create();
  // ↑ ↓ キーで辿る対象 (#849)。表示中のタイムラインが持つ投稿そのもので、
  // build のたびに描画内容と同じものへ差し替える。
  List<Post> _keyboardPosts = const [];
  bool _markerRestored = false;
  // 既読位置復元 (#715) 用のマーカー取得を、初回 TL 取得と並行に走らせるための
  // ハンドル (#890)。null なら未着手。失敗は null に潰して復元側では扱わない。
  Future<MarkerSet?>? _markerFetch;
  bool _lastTabRestored = false;
  String? _lastTabRestoredForAccount;
  String? _pendingListRestore;
  Timer? _throttleTimer;
  bool _showScrollTop = false;

  /// いま描いている一覧の行数 (#1244)。▽ の行き先と、ボタンを出すかの判定に使う。
  /// 一覧を描いていない（読み込み中・失敗・通知タブ等）あいだは 0。
  int _listItemCount = 0;

  /// 一覧を組むときに行数を控える。⚠ build の最中なので、ボタンの出し分けが
  /// 変わるとき（0 ⇔ 1 以上）だけ、フレームの後で描き直す。
  int _noteListItemCount(int count) {
    _listBuiltThisBuild = true;
    final wasEmpty = _listItemCount == 0;
    _listItemCount = count;
    if (wasEmpty != (count == 0)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    }
    return count;
  }

  /// この build() で一覧を組んだか。組まなかった回（通知タブ・読み込み中・失敗）
  /// は [_listItemCount] を 0 へ戻す。
  bool _listBuiltThisBuild = false;

  /// タブの中身を組む前に呼ぶ。⚠ 一覧を組まない分岐が多い（専用ビューのタブ・
  /// 読み込み中・失敗・空）ので、分岐ごとではなく「組まなかったら戻す」で見る。
  void _resetListItemCountUnlessBuilt() {
    _listBuiltThisBuild = false;
    if (_listItemCount == 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _listBuiltThisBuild || _listItemCount == 0) return;
      setState(() => _listItemCount = 0);
    });
  }

  void _scrollToIndex(int index) {
    if (!_itemScrollController.isAttached || index < 0) return;
    _itemScrollController.scrollTo(
      index: index,
      duration: const Duration(milliseconds: 300),
    );
  }

  // pull-to-refresh 実行中だけ true。文脈切替（アカウント/タブ切替）の reload と
  // 区別し、リフレッシュ中は現データを残す（リスト消失を防ぐ）ため (#758)。
  bool _pullRefreshing = false;
  // メニュー / Ctrl+R からの更新を pull-to-refresh と同じ経路に流し、スピナーの弧を
  // 見せるための RefreshIndicator ハンドル (#841)。
  final _refreshIndicatorKey = GlobalKey<RefreshIndicatorState>();

  /// デスクトップメニューの「タイムラインを更新」登録先 (#841)。
  ///
  /// ⚠ **`dispose()` の中で `ref.read` してはいけない (#1026 と同じ機構)。**
  /// `StatefulElement.unmount()` は `super.unmount()` で `_widget = null` を
  /// 置いてから `state.dispose()` を呼ぶ（framework.dart の 4863 / 6029-6030）。
  /// そのため dispose 中は `context.mounted` が必ず false で、riverpod の
  /// `_assertNotDisposed` は **assert ではなく実際に StateError を投げる**
  /// （consumer.dart:548）＝ release ビルドでも発火する。投げると以降の解除が
  /// 全部飛び、**defunct な State が `WidgetsBindingObserver` として残り続ける**
  /// （以後アプリを復帰させるたびに旧 State の [didChangeAppLifecycleState] が
  /// 走り、`_throttleTimer` も止まらない）。initState で掴んでおくこと。
  StateController<Future<void> Function()?>? _refreshNotifier;

  /// モバイルで前面に居続ける間、お知らせを取り直す (#910)。
  ///
  /// ⚠ デスクトップは streaming の announcement イベントで届くので持たない。
  /// モバイルはそのために常時接続を張らない（電池に見合わない・#888）ので、
  /// 間隔の長い REST 1 本で済ませる。お知らせは急ぎの情報ではない。
  ForegroundTicker? _announcementTicker;
  static const _announcementRefreshInterval = Duration(minutes: 15);

  @override
  void initState() {
    super.initState();
    _itemPositionsListener.itemPositions.addListener(_onPositionsChanged);
    // ⚠⚠ **保存役を、この画面が生きている間は保持する**（PR #1256 の Codex P2）。
    // autoDispose なので、`ref.read` だけでは数フレームのうちに破棄され、
    // 待っていた保存がその場で流れる（実測）。**5 秒の間引きが効かず、スクロールのたびに
    // 既読位置をサーバーへ送っていた**（#25 の初版から）。
    ref.listenManual(homeMarkerSaverProvider, (_, _) {});
    WidgetsBinding.instance.addObserver(this);
    if (!isDesktop) {
      _announcementTicker = ForegroundTicker(
        interval: _announcementRefreshInterval,
        onTick: () =>
            unawaited(ref.read(announcementProvider.notifier).refresh()),
      )..startIfResumed(WidgetsBinding.instance.lifecycleState);
    }
    // Shell 上のデスクトップメニュー (#834) の「タイムラインを更新」/ Ctrl+R が
    // 現在表示中のタイムラインをリフレッシュできるよう、自身の
    // [_refreshCurrentTimeline] を provider に登録する。dispose で解除する。
    _refreshNotifier = ref.read(desktopTimelineRefreshProvider.notifier);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _refreshNotifier?.state = _refreshCurrentTimeline;
      }
    });
    _restoreLastViewModeOnce();
  }

  /// アプリを開いてから、前回の側へ戻す処理を済ませたか (#1239)。
  ///
  /// ⚠ **プロセスに 1 回。**HomeScreen はアカウントの切り替え等で作り直される
  /// ので、State に持つとそのたびにデッキへ飛ぶ。
  static bool _lastViewModeRestored = false;

  /// 前回デッキを開いたまま終えていたら、デッキで始める (#1239・2026-10-09 pooza)。
  ///
  /// ⚠ デッキは HomeScreen の上に push する画面（決定済み事項 8）なので、起動時も
  /// 同じ形にする（HomeScreen を下に残す）。
  void _restoreLastViewModeOnce() {
    if (_lastViewModeRestored) return;
    // ⚠ 判定は provider の書き換えを伴うので、どの枝もフレームの後で済ませる。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // ⚠⚠ **済んだ印は、生き残った画面がフレームの後で立てる** (#1332)。
      // 同じフレームで作られて捨てられた画面が先に印を立てると、置き換わった
      // 画面は判定を飛ばし、捨てられた画面は判定できず、起動の判定待ちの印が
      // 残る。同じフレームに 2 つ居ても、先に来たほうだけが判定する。
      if (!mounted || _lastViewModeRestored) return;
      _lastViewModeRestored = true;
      final router = GoRouter.of(context);
      // 条件の正本は [shouldStartInDeck]。
      final startInDeck = shouldStartInDeck(
        lastMode: readLastViewMode(),
        hasPendingTab: ref.read(pendingInitialTabProvider) != null,
        location: router.routerDelegate.currentConfiguration.uri.path,
        hasColumns: ref.read(deckColumnsProvider).isNotEmpty,
      );
      // 起動時の判定はここで決まる (#1304)。判定待ちの印を下ろすのは、デッキで
      // 始めない回は settleDeckStartupWithoutDeck、デッキで始める回は DeckScreen。
      if (!startInDeck) {
        // デッキで始める見込みで立てられた通知のタップは、タブ表示の通知タブへ
        // 振り替える (#1304)。放っておくと、後で手でデッキを開いたときに
        // 頼んでいない通知カラムが足される。
        settleDeckStartupWithoutDeck(ref.read);
        return;
      }
      // ⚠ 印はここでは下ろさない。DeckScreen が開いている数に入ってから下ろす
      // (#1332)。
      router.push('/deck');
    });
  }

  @override
  void dispose() {
    // 登録済みが自分自身のときだけ解除する（別 HomeScreen が既に上書きして
    // いたら触らない）。⚠ notifier は [_refreshNotifier] から取る。ここで
    // `ref.read` すると必ず投げて、以降の解除に到達しない。
    //
    // ⚠⚠ **書き換えはフレームの外へ出す。**Riverpod は `dispose` を含む
    // ライフサイクル中の provider 書き換えを禁じており、ここで直接書くと
    // `Tried to modify a provider while the widget tree was building` を投げる。
    // ⚠ **投げると unmount がその場で打ち切られる**ので、以降は Duplicate
    // GlobalKey / `_lifecycleState == inactive` の assert 失敗が連鎖して赤画面に
    // なる（＝ここは「解除が漏れる」では済まず、画面ごと壊れる）。
    //
    // ⚠ **同一性の判定も遅延先で行う。**新しい HomeScreen は initState の
    // post-frame で登録するので、この解除より先に走る。判定を遅延先に置けば、
    // そのとき不一致になって触らない（先に判定すると新しい登録を消す）。
    final refreshNotifier = _refreshNotifier;
    final ownRefresh = _refreshCurrentTimeline;
    if (refreshNotifier != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // ProviderScope ごと畳まれていれば触らない（アプリ終了時）。
        if (!refreshNotifier.mounted) return;
        if (refreshNotifier.state == ownRefresh) {
          refreshNotifier.state = null;
        }
      });
    }
    WidgetsBinding.instance.removeObserver(this);
    _announcementTicker?.stop();
    _itemPositionsListener.itemPositions.removeListener(_onPositionsChanged);
    _throttleTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycleState) {
    _announcementTicker?.handleLifecycle(lifecycleState);
    // フォアグラウンド復帰時にサーバーメタデータの鮮度を取り直す。バージョン
    // 表示 (#774) とモロヘイヤ機能フラグ (#775) は起動時に一度きり probe され
    // 再起動まで古いままだった。いずれも TTL 内なら no-op。
    if (lifecycleState == AppLifecycleState.resumed) {
      ref.read(accountManagerProvider.notifier).refreshCurrentServerMetadata();
      // オフライン保持が残っていれば、60 秒の定常間隔を待たずに即座に試す
      // (#938)。モバイルは背面にいる間タイマーが進まないうえ、オフライン中は
      // アプリを閉じていることも多いので、この契機がいちばん効く。オフライン
      // が無ければ no-op。
      ref
          .read(accountManagerProvider.notifier)
          .refreshOfflineRestoresOnResume();
      // 背面に居た間に増えたお知らせを取り直す (#888)。以前はアカウントを切り
      // 替えるまで反映されなかった。ほかの機会は、画面を開いたとき・streaming
      // 受信と、モバイルで前面に居続ける間の [_announcementTicker] (#910)。
      unawaited(ref.read(announcementProvider.notifier).refresh());
      // カスタム絵文字が失敗状態のまま止まっていたら取り直す (#988)。provider
      // 内の自動再取得（数秒）を使い切っても戻らなかった分の受け皿。成功して
      // いるときは no-op なので、復帰のたびに全件取り直すことにはならない。
      retryCustomEmojisIfFailed(ref);
      // 現在アカウントの既定の公開範囲（Mastodon の `source.privacy`）を
      // 取り直す (#1185)。WebUI で変えても再起動まで古いままだった。
      //
      // ⚠ **上の `refreshCurrentServerMetadata` に相乗りさせない。**あちらは
      // 「サーバー側のメタデータ」の対 (#828) で TTL が 1 時間だが、こちらは
      // 利用者がいつでも変えられる値なので別の TTL（1 分）を持つ。
      unawaited(ref.read(accountManagerProvider.notifier).refreshCurrentUser());
    }
  }

  @override
  ItemScrollController get keyboardListScrollController =>
      _itemScrollController;

  @override
  ItemPositionsListener get keyboardListPositionsListener =>
      _itemPositionsListener;

  @override
  int get keyboardListItemCount => _keyboardPosts.length;

  /// ↑ ↓ キーの対象を空にする (#849 followup)。
  ///
  /// 対象リストは `data:` ブランチでしか代入していないので、タブ / アカウント切替で
  /// ローディングに落ちた間やエラーになった後も**前の一覧が残る**。キーハンドラを
  /// 張る [Focus] はその間も生きているため、↑ ↓ と Enter で**画面に出ていない
  /// 前のタブの投稿を開けてしまう**（エラー時は再試行するまでその状態が続く）。
  ///
  /// 選択の後始末は mixin の [resetKeyboardSelectionAfterFrame] に集約した (#928)。
  void _clearKeyboardTargets() {
    _keyboardPosts = const [];
    resetKeyboardSelectionAfterFrame();
  }

  @override
  void onKeyboardListActivate(int index) {
    if (index >= _keyboardPosts.length) return;
    openPost(context, _keyboardPosts[index]);
  }

  /// 表示中の TL（ハッシュタグ / リスト / 本線）の続きを読む。末尾への到達
  /// （[_onPositionsChanged]）と、末尾の「さらに古い投稿を探す」（#1292）から呼ぶ。
  void _loadMoreSelected() {
    final selectedHashtag = ref.read(selectedHashtagProvider);
    final selectedList = ref.read(selectedListProvider);
    final accountKey = ref.read(currentAccountKeyProvider);
    if (selectedHashtag != null) {
      ref
          .read(
            hashtagTimelineProvider((
              account: accountKey,
              spec: selectedHashtag,
            )).notifier,
          )
          .loadMore();
    } else if (selectedList != null) {
      ref
          .read(
            listTimelineProvider((
              account: accountKey,
              id: selectedList.id,
            )).notifier,
          )
          .loadMore();
    } else {
      ref
          .read(timelineProvider(ref.read(currentTimelineKeyProvider)).notifier)
          .loadMore();
    }
  }

  void _onPositionsChanged() {
    // Throttle to avoid excessive processing.
    if (_throttleTimer?.isActive ?? false) return;
    _throttleTimer = Timer(const Duration(milliseconds: 200), () {});

    final positions = _itemPositionsListener.itemPositions.value;
    if (positions.isEmpty) return;

    // Load more when near the end.
    final selectedHashtag = ref.read(selectedHashtagProvider);
    final selectedList = ref.read(selectedListProvider);
    final accountKey = ref.read(currentAccountKeyProvider);
    final TimelineState? timeline;
    if (selectedHashtag != null) {
      timeline = ref
          .read(
            hashtagTimelineProvider((
              account: accountKey,
              spec: selectedHashtag,
            )),
          )
          .valueOrNull;
    } else if (selectedList != null) {
      timeline = ref
          .read(
            listTimelineProvider((account: accountKey, id: selectedList.id)),
          )
          .valueOrNull;
    } else {
      timeline = ref
          .read(timelineProvider(ref.read(currentTimelineKeyProvider)))
          .valueOrNull;
    }
    // 継続エラー時 (loadMoreError) は自動再試行を止め、リトライストームで末尾の
    // ローディングが固化するのを防ぐ (#678)。回復は pull-to-refresh / タブ再選択で
    // build() が再実行され loadMoreError がクリアされたとき。
    if (timeline != null &&
        !timeline.isLoadingMore &&
        timeline.loadMoreError == null) {
      final maxIndex = positions
          .map((p) => p.index)
          .reduce((a, b) => a > b ? a : b);
      if (maxIndex >= timeline.posts.length - 8) _loadMoreSelected();
    }

    // Show/hide scroll-to-top button.
    final minIndex = positions
        .map((p) => p.index)
        .reduce((a, b) => a < b ? a : b);
    final shouldShow = minIndex > 1;
    if (shouldShow != _showScrollTop) {
      setState(() => _showScrollTop = shouldShow);
    }

    // Notify timeline notifier whether the user is near the top so that
    // streaming posts can be queued while scrolling (#296).
    //
    // ⚠ **タグ / リストを選んでいるときも伝える** (#1235)。#1098 でこの 2 系統
    // にもライブ購読が載ったが、ここが本線だけだったので、読み進めている最中も
    // 新着が先頭へ直接入っていた（流量の多い実況タグほど頻発する）。
    final nearTop = minIndex <= 1;
    if (selectedHashtag != null) {
      ref
          .read(
            hashtagTimelineProvider((
              account: accountKey,
              spec: selectedHashtag,
            )).notifier,
          )
          .setNearTop(nearTop);
    } else if (selectedList != null) {
      ref
          .read(
            listTimelineProvider((
              account: accountKey,
              id: selectedList.id,
            )).notifier,
          )
          .setNearTop(nearTop);
    } else {
      ref
          .read(timelineProvider(ref.read(currentTimelineKeyProvider)).notifier)
          .setNearTop(nearTop);
    }

    // Save marker (home timeline only, debounced).
    if (selectedList == null && selectedHashtag == null) {
      final selectedType = ref.read(selectedTimelineTypeProvider);
      if (selectedType == TimelineType.home && timeline != null) {
        if (minIndex < timeline.posts.length) {
          ref.read(homeMarkerSaverProvider).save(timeline.posts[minIndex].id);
        }
      }
    }
  }

  /// 既読位置復元 (#715) 用のマーカー取得を、初回 TL 取得と**並行**に開始する
  /// (#890 item1)。
  ///
  /// 以前は first paint の後に初めて `getMarkers` を投げていたため、その往復
  /// （p50 138ms / p75 226ms）の間だけ最新の先頭が見え、そこから旧位置へ飛ぶ
  /// 一往復が体感に乗っていた。TL の REST 取得（p50 475ms / p75 639ms）と重ねて
  /// おけば、描画時点では解決済みであることが多く、待ち時間もちらつきも消える。
  ///
  /// ホーム TL を表示するときだけ呼ぶ（復元対象がホームのマーカーのみのため、
  /// 別タブ起動でサーバーへ無駄な 1 往復を出さない）。取得が飛行中／完了済みなら
  /// 何もしないので、何度呼んでも往復は 1 回。
  ///
  /// ガードに `_markerRestored` を含めてはいけない。[_restoreMarker] は自分の冒頭で
  /// `_markerRestored` を立ててからフォールバックとしてここを呼ぶので、含めると
  /// **その呼び出しが必ず no-op になる**。リフレッシュで [_rearmMarkerRestore] が
  /// `_markerFetch` を落とした後、取り直しが起きなくなる。
  void _prefetchHomeMarker() {
    if (_markerFetch != null) return;
    if (!ref.read(restoreReadPositionProvider)) return;
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! MarkerSupport) return;
    // 失敗は復元をあきらめるだけ（未処理の非同期エラーにしない）。
    _markerFetch = (adapter as MarkerSupport).getMarkers().then<MarkerSet?>(
      (markers) => markers,
      onError: (Object _) => null,
    );
  }

  /// 既読位置復元をもう一度走らせられる状態に戻す（リフレッシュ時）。
  ///
  /// `_markerFetch` も併せて落とすこと。**先行取得した Future は完了済みのまま
  /// 残る**ので、これを落とさないとリフレッシュ後の `await _markerFetch` が
  /// 「アプリ起動時点のマーカー」を返し、その間に前進したサーバー側の既読位置を
  /// 見に行かない（#890 で入り込んだ挙動変化）。
  void _rearmMarkerRestore() {
    _markerRestored = false;
    _markerFetch = null;
  }

  Future<void> _restoreMarker(List<Post> posts) async {
    if (_markerRestored) return;
    _markerRestored = true;

    // 既読位置復元をオフにしているユーザーは常に最新先頭で開く (#715)。
    if (!ref.read(restoreReadPositionProvider)) return;

    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null || adapter is! MarkerSupport) return;

    // #716 計測: 既読位置復元は first paint の後に走る別系統コスト
    // (getMarkers の待ち＋古い位置への jumpTo)。所要・命中可否を残し、
    // startup.home_timeline (restore_read_position タグ付き) と突き合わせて
    // 「未読位置読み込みあり」の体感への寄与を切り分ける。#890 の先行取得後は
    // marker_ms が「往復」ではなく「先行取得の待ち時間」になる（先行できて
    // いれば 0 に近づく）。
    //
    // prefetched が分けるのは**起動時とリフレッシュ時**であって、#890 導入の
    // before/after ではない (#914 §3)。`_rearmMarkerRestore` が `_markerFetch`
    // を落とす（b2b588b9）ので、リフレッシュ経路では必ず false になる。
    // **リリースを跨いだ before/after は release で分けること。**
    final prefetched = _markerFetch != null;
    final markerSw = Stopwatch()..start();
    var found = false;
    var jumped = false;
    try {
      _prefetchHomeMarker();
      final markers = await _markerFetch;
      markerSw.stop();
      if (markers?.home == null) return;

      final markerId = markers!.home!.lastReadId;
      final index = posts.indexWhere((p) => p.id == markerId);
      found = index >= 0;
      if (index > 0 && mounted && _itemScrollController.isAttached) {
        _itemScrollController.jumpTo(index: index);
        jumped = true;
      }
    } catch (_) {
      // Marker fetch failed — silently ignore.
    } finally {
      if (markerSw.isRunning) markerSw.stop();
      _reportMarkerRestore(
        markerMs: markerSw.elapsedMilliseconds,
        found: found,
        jumped: jumped,
        prefetched: prefetched,
      );
    }
  }

  /// 既読位置復元 (#715) の所要を起動計測に残す (#716)。first paint 後に走る
  /// ため startup.home_timeline には含まれない別系統コスト。マーカー取得の待ち
  /// (transaction duration = marker_ms)・マーカーが読み込み済みページ内にあったか
  /// (found)・実際に jump したか (jumped)・TL 取得と並行に先行取得できていたか
  /// (prefetched, #890) を持ち、未読位置読み込みの体感寄与を切り分ける。
  ///
  /// `prefetched` は**起動時 (true) とリフレッシュ時 (false) の別**であって、
  /// #890 導入の before/after ではない (#914 §3)。
  void _reportMarkerRestore({
    required int markerMs,
    required bool found,
    required bool jumped,
    required bool prefetched,
  }) {
    final sinceLaunchMs = appLaunchStopwatch.elapsedMilliseconds;
    debugPrint(
      'capsicum: startup: marker restore (getMarkers) in ${markerMs}ms '
      '(since_launch=${sinceLaunchMs}ms found=$found jumped=$jumped '
      'prefetched=$prefetched)',
    );
    recordStartupPhase(
      'app.startup.marker_restore',
      durationMs: markerMs,
      measurementsMs: {'since_launch_ms': sinceLaunchMs},
      tags: {
        'found': '$found',
        'jumped': '$jumped',
        'prefetched': '$prefetched',
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final account = ref.watch(currentAccountProvider);
    final accountState = ref.watch(accountManagerProvider);

    // オンラインで使えるアカウントが 1 つも無く、到達不能でオフライン保持中の
    // アカウントだけがある状態（サーバー停止 / 再構築中）。ログイン画面へ戻さず
    // 「接続できません／再試行中」を表示し、復帰したら自動でタイムラインへ戻る
    // (#792)。
    if (account == null && accountState.offlineAccounts.isNotEmpty) {
      return const _OfflineHomeScaffold();
    }

    final selectedType = ref.watch(selectedTimelineTypeProvider);
    final selectedList = ref.watch(selectedListProvider);
    final selectedHashtag = ref.watch(selectedHashtagProvider);
    final unreadAnnouncements = ref.watch(unreadAnnouncementCountProvider);

    // External entry points (notification taps etc.) may request a specific
    // initial tab. Applying it suppresses the saved last-tab restore on cold
    // start so the requested focus does not get overwritten, and also works
    // when HomeScreen is already mounted.
    final pendingTab = ref.watch(pendingInitialTabProvider);
    if (pendingTab != null) {
      _lastTabRestored = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(selectedTabProvider.notifier).state = pendingTab;
        ref.read(pendingInitialTabProvider.notifier).state = null;
      });
    }

    // Restore last selected tab once the saved value arrives from disk.
    // Reset when the active account changes so each account gets its own tab.
    if (account != null) {
      final storageKey = account.key.toStorageKey();
      if (_lastTabRestoredForAccount != storageKey) {
        _lastTabRestoredForAccount = storageKey;
        _pendingListRestore = null;
        // 外部経路で pendingTab が要求されている場合（通知タップ等）は
        // そちらを優先する。_lastTabRestored は pendingTab 分岐で既に true。
        // そうでないケースだけ「home へリセット」のフォールバックを走らせる
        // が、その後到着する lastTab（sync / async 双方）が先に走っていたら
        // スキップする guard を postFrame 側に入れる。
        if (pendingTab == null) {
          _lastTabRestored = false;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            // lastTab が sync/async で復元されていれば home にリセットしない
            // （アカウント間往復時に保存タブを失わないため）。
            if (_lastTabRestored) return;
            ref.read(selectedTabProvider.notifier).state = const TimelineTab(
              TimelineType.home,
            );
          });
        }
      }
      if (!_lastTabRestored) {
        ref.listen(lastTabProvider(storageKey), (prev, next) {
          if (!_lastTabRestored && next != null) {
            _lastTabRestored = true;
            _applyLastTab(next);
          }
        });
        // Also check synchronously in case the value was already loaded.
        // build 中に selectedTabProvider を書き換えると Riverpod の
        // `_debugCanModifyProviders` assertion で例外になるため、
        // d08897c (#281 latent fix) と同じく postFrame に延期する (#386)。
        final saved = ref.read(lastTabProvider(storageKey));
        if (!_lastTabRestored && saved != null) {
          _lastTabRestored = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _applyLastTab(saved);
          });
        }
      }
    }

    // Deferred list tab restore: apply once listsProvider finishes loading.
    if (_pendingListRestore != null) {
      ref.listen(listsProvider, (prev, next) {
        final pendingId = _pendingListRestore;
        if (pendingId == null) return;
        final lists = next.valueOrNull ?? [];
        final list = lists.where((l) => l.id == pendingId).firstOrNull;
        if (list != null) {
          _pendingListRestore = null;
          ref.read(selectedTabProvider.notifier).state = ListTab(
            id: list.id,
            name: list.title,
          );
        }
      });
    }

    // Choose which timeline data to display.
    final mainTimelineKey = ref.watch(currentTimelineKeyProvider);
    final accountKey = ref.watch(currentAccountKeyProvider);
    final HashtagTimelineKey? hashtagKey = selectedHashtag == null
        ? null
        : (account: accountKey, spec: selectedHashtag);
    final ListTimelineKey? listKey = selectedList == null
        ? null
        : (account: accountKey, id: selectedList.id);

    // Provider to listen for loadMore errors (and to display).
    final ProviderListenable<AsyncValue<TimelineState>> listenTarget;
    if (hashtagKey != null) {
      listenTarget = hashtagTimelineProvider(hashtagKey);
    } else if (listKey != null) {
      listenTarget = listTimelineProvider(listKey);
    } else {
      listenTarget = timelineProvider(mainTimelineKey);
    }
    final AsyncValue<TimelineState> timeline = ref.watch(listenTarget);

    // Show a SnackBar when loadMore fails.
    ref.listen(listenTarget, (prev, next) {
      final error = next.valueOrNull?.loadMoreError;
      if (error != null && prev?.valueOrNull?.loadMoreError == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('読み込みに失敗しました'),
              duration: Duration(seconds: 3),
            ),
          );
        }
      }
    });

    // streaming 再接続上限到達時に silent failure にならないよう SnackBar
    // 表示 (#602)。#784 で give-up せず自動再試行を続けるため「停止」ではなく
    // 「不安定・自動再接続中（引けば即時）」と伝える。フラグは live 復帰時
    // (timeline_provider) と pull-to-refresh / タブ再選択の build() でクリアされる。
    ref.listen(listenTarget, (prev, next) {
      final exhausted = next.valueOrNull?.streamReconnectExhausted ?? false;
      final prevExhausted =
          prev?.valueOrNull?.streamReconnectExhausted ?? false;
      if (exhausted && !prevExhausted) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('ライブ更新が不安定です。自動で再接続中（下に引くと即時再接続）'),
              duration: Duration(seconds: 5),
            ),
          );
        }
      }
    });

    // REST ページ取得上限到達 (フィルタで全件除外) を SnackBar 表示 (#624)。
    // streamReconnectExhausted と同じく false → true 遷移時に出し、
    // pull-to-refresh / タブ再選択の build() でクリアされる。
    ref.listen(listenTarget, (prev, next) {
      final capHit = next.valueOrNull?.pageCapHit ?? false;
      final prevCapHit = prev?.valueOrNull?.pageCapHit ?? false;
      if (capHit && !prevCapHit) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('絞り込みで多くの投稿が除外されています。条件を見直すと表示されるかもしれません'),
              duration: Duration(seconds: 5),
            ),
          );
        }
      }
    });

    // 新しい版を SnackBar で控えめに知らせ、リリースのページ / ストアへの導線を
    // 出す（直配の Linux は #641、ストア版の Windows / Android は #1416）。
    // FutureProvider が AsyncLoading → AsyncData(UpdateInfo) に遷移した
    // タイミングを拾うので、起動時に 1 回だけ出る。確かめられないビルドや
    // 設定 OFF では provider が `null` を即返すため何も起きない。
    ref.listen<AsyncValue<UpdateInfo?>>(updateCheckProvider, (prev, next) {
      final info = next.valueOrNull;
      if (info == null) return;
      if (prev?.valueOrNull?.message == info.message) return;
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      messenger.showSnackBar(
        SnackBar(
          content: Text(info.message),
          duration: const Duration(seconds: 8),
          // ⚠ action 付きの SnackBar は、Flutter の既定では時間で消えない
          // （`persist ?? action != null`）。控えめな知らせなので 8 秒で消す。
          persist: false,
          action: SnackBarAction(
            label: info.actionLabel,
            // 開けなかったら知らせる（#1267 の決まり・押して無反応にしない）。
            onPressed: () async {
              var opened = false;
              try {
                opened = await openUpdatePage(info.url);
              } catch (_) {}
              if (!opened) {
                messenger.showSnackBar(
                  const SnackBar(content: Text('ページを開けませんでした')),
                );
              }
            },
          ),
        ),
      );
    });

    // タブを移るとリストの中身が別物になるので、キーボード選択 (#849) は解除する。
    // ref.listen は build 中に呼ばれうるので、後始末は mixin 経由で次フレームへ
    // 逃がす (#928)。
    ref.listen(selectedTabProvider, (previous, next) {
      if (previous == next) return;
      resetKeyboardSelectionAfterFrame();
    });

    // 画面幅 >= 900px なら左ドロワーを常駐させる (#541)。閾値は実況用途で
    // 「タイムライン本体 (約 600px) + ドロワー 304px」が成り立つ最小ラインを
    // 採用。タブレット横向き (iPad 1024 / Galaxy Tab 1280) や 13" デスクトップ
    // (1366+) も常駐側に倒れる。ハンバーガーは AppBar.leading: null + Drawer
    // 内 `Scaffold.of(context).closeDrawer()` が hasDrawer ガード内蔵で no-op
    // になることを利用して、wide / narrow 双方を 1 つの buildHomeDrawer 実装で
    // 賄う。未読アナウンスメントの badge は Drawer 内の「お知らせ」ListTile に
    // 既に trailing badge があるため AppBar 側を消しても可視性は失われない。
    final wideLayout = MediaQuery.of(context).size.width >= 900;
    final drawerWidget = buildHomeDrawer(
      context,
      ref,
      account,
      accountState,
      unreadAnnouncements,
      wideLayout: wideLayout,
    );

    final scaffold = Scaffold(
      // ドロワーを開くたびにサーバーメタデータの鮮度を取り直す。バージョン表示
      // (#774) と、ドロワーから辿る機能（メディアカタログ等）のモロヘイヤフラグ
      // (#775) を最新化する。いずれも TTL 内は no-op。
      onDrawerChanged: (isOpened) {
        if (isOpened) {
          ref
              .read(accountManagerProvider.notifier)
              .refreshCurrentServerMetadata();
        }
      },
      appBar: AppBar(
        automaticallyImplyLeading: false,
        leading: wideLayout
            ? null
            : Builder(
                builder: (context) => IconButton(
                  icon: Badge(
                    isLabelVisible: unreadAnnouncements > 0,
                    child: const Icon(Icons.menu),
                  ),
                  // ⚠ `automaticallyImplyLeading: false` で自前に置いている
                  // ので、`DrawerButton` が付ける既定のツールチップが来ない
                  // （#1196）。文面は Flutter と同じものを借りる。
                  tooltip: MaterialLocalizations.of(
                    context,
                  ).openAppDrawerTooltip,
                  onPressed: () => Scaffold.of(context).openDrawer(),
                ),
              ),
        title: Row(
          children: [
            if (account != null)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: GestureDetector(
                  onTap: () => openProfile(context, account.user),
                  child: UserAvatar(
                    user: account.user,
                    size: 28,
                    borderRadius: 4,
                  ),
                ),
              ),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  EmojiText(
                    account?.user.displayName ?? account?.user.username ?? '',
                    emojis: account?.user.emojis ?? const {},
                    fallbackHost: account?.user.host,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (account != null)
                    _buildServerBadge(context, ref, account.key.host),
                ],
              ),
            ),
          ],
        ),
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
        actions: [
          // actions の IconButton 既定 48px タップ枠を詰めてタイトル幅を稼ぐ
          // (簡易投稿バーと同じコンパクト枠 / #614)。1 つの IconButtonTheme で
          // 包めば、_LivecureFilterButton 等カスタムウィジェット内部の
          // IconButton にも効く。Row(min) で間隔も詰める。
          IconButtonTheme(
            data: IconButtonThemeData(
              style: IconButton.styleFrom(
                minimumSize: const Size(36, 40),
                padding: const EdgeInsets.symmetric(horizontal: 4),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // ライブ更新の接続インジケータ (#714)。streaming する本線 TL
                // (home / local / social / federated) のタブを開いているときだけ
                // 出す。以前は「ハッシュタグでない ∧ リストでない ∧ DM でない」の
                // 消去法だったため、お知らせ / 通知 / チャンネル / メッセージの
                // 各タブ (TimelineTab でない or 別購読) を素通りさせ、表示中の
                // 内容と無関係な裏のホーム購読状態を出していた (#793)。現在の
                // タブが本線 TimelineTab か否かを積極判定して直す。
                // ⚠ 判定はデッキのカラム見出しと共有する。
                if (streamIndicatorTimelineType(
                      ref.watch(selectedTabProvider),
                    ) !=
                    null)
                  const _StreamStatusIndicator(),
                // 通知の種別の絞り込み (#1042)。⚠ **通知タブを見ているときだけ
                // 出す。**この AppBar は全タブで共有なので、無条件に置くと
                // タイムラインの絞り込みと読み違える。⚠ ベル（すべての通知）は
                // 自分の AppBar に同じボタンを持つ。
                if (ref.watch(selectedTabProvider) is NotificationsTab)
                  const NotificationFilterButton(),
                // ⚠ デッキの AppBar と共有する部品 (#1173)。
                const LivecureFilterButton(),
                IconButton(
                  icon: const Icon(Icons.search),
                  tooltip: '検索',
                  onPressed: () => context.push('/search'),
                ),
                // ベルは「すべての通知」への統合導線なので、通知タブの表示有無
                // に関わらず常時表示する（#831）。通知タブ可視時は導線が重複する
                // が許容する。
                NotificationBellButton(
                  hasMultipleAccounts: accountState.accounts.length > 1,
                ),
                // デッキ表示への切り替え (#1153)。デッキ側の AppBar に同じ位置で
                // 「タブ表示に切り替え」を置いて対称にしてある。⚠ **実体は push**
                // （HomeScreen を下に残す・`docs/deck-ui-plan.md` 決定済み事項 8）。
                // モードとして持つ形にすると、現在のアカウントのカラムが
                // HomeScreen と同じ購読を共有する前提が崩れる。
                IconButton(
                  icon: const Icon(Icons.view_week_outlined),
                  tooltip: 'デッキ表示に切り替え',
                  onPressed: () => context.push('/deck'),
                ),
                const SizedBox(width: 4),
              ],
            ),
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(48),
          child: _buildTimelineTabs(context),
        ),
      ),
      drawer: wideLayout ? null : drawerWidget,
      // 先頭・末尾へ飛ぶ (#1244)。⚠ ▽ は 2.1 で足した（デッキのカラムと揃える）。
      // ⚠ **一覧が無いあいだは出さない。**通知タブ等（この画面の一覧ではない
      // もの）や読み込み中は、飛ぶ先が無い。
      floatingActionButton: _listItemCount > 0
          ? Padding(
              padding: const EdgeInsets.only(bottom: 56),
              child: ScrollJumpButtons(
                showTop: _showScrollTop,
                onTop: () => _scrollToIndex(0),
                // 読み込み済みの末尾へ。そこが続きを読みに行く位置なので、
                // 飛んだ先で追加読み込みが起きる。
                onBottom: () => _scrollToIndex(_listItemCount - 1),
              ),
            )
          : null,
      body: wideLayout
          ? Row(
              children: [
                // 常駐モードでも buildHomeDrawer が返す Drawer ウィジェットを
                // そのまま流用 (Drawer は Material + elevation のスタイリングを
                // 内包しているため、Row 内に直接置いても境界線とシャドウで
                // 自然に左パネルになる)。
                drawerWidget,
                Expanded(
                  child: _buildBody(
                    ref.watch(selectedTabProvider),
                    selectedList,
                    selectedType,
                    selectedHashtag,
                    timeline,
                  ),
                ),
              ],
            )
          : _buildBody(
              ref.watch(selectedTabProvider),
              selectedList,
              selectedType,
              selectedHashtag,
              timeline,
            ),
    );

    // デスクトップメニューバーは認証後ルート全体を包む ShellRoute の
    // [DesktopMenuBar] が常駐で付ける (#834)。ここでは scaffold をそのまま返す。
    return scaffold;
  }

  Widget _buildBody(
    TabType currentTab,
    PostList? selectedList,
    TimelineType selectedType,
    String? selectedHashtag,
    AsyncValue<dynamic> timeline,
  ) {
    // スワイプによるカラム移動はタブ種別に依存しない共通操作なので、
    // 通知 / お知らせ / リスト等すべてのタブ本体を単一の GestureDetector で
    // 包む。HitTestBehavior.opaque で空リスト領域上のドラッグも拾う (#573)。
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onHorizontalDragEnd: _onSwipe,
      // タイムライン系のタブはフィルターの適用先で包む (#1289)。
      child: FilterScope.wrapTab(
        currentTab,
        _buildTabContent(
          currentTab,
          selectedList,
          selectedType,
          selectedHashtag,
          timeline,
        ),
      ),
    );
  }

  Widget _buildTabContent(
    TabType currentTab,
    PostList? selectedList,
    TimelineType selectedType,
    String? selectedHashtag,
    AsyncValue<dynamic> timeline,
  ) {
    _resetListItemCountUnlessBuilt();
    // アカウント別背景画像は、タブとして表示される全タブに一律で回す（#832）。
    // 通知/お知らせ/チャンネルのビューはいずれも不透明背景を持たない（透過の
    // Column/list）ので、背景 Container で包めば画像が透ける。空表示の
    // MessagesTab のみ背景不要で除外する。
    final account = ref.watch(currentAccountProvider);
    final storageKey = account?.key.toStorageKey();
    // 再取得・再試行で表示中の TL を指すキー (#1088)。build() 側の watch と同じ式。
    final HashtagTimelineKey? hashtagKey = selectedHashtag == null
        ? null
        : (account: account?.key, spec: selectedHashtag);
    final ListTimelineKey? listKey = selectedList == null
        ? null
        : (account: account?.key, id: selectedList.id);
    final bgPath = storageKey != null
        ? ref.watch(backgroundImageProvider(storageKey))
        : null;
    final bgOpacity = storageKey != null
        ? ref.watch(backgroundOpacityProvider(storageKey))
        : defaultBackgroundOpacity;
    Widget withBackground(Widget child) {
      if (bgPath == null) return child;
      return Container(
        decoration: BoxDecoration(
          image: DecorationImage(
            image: FileImage(File(bgPath)),
            fit: BoxFit.cover,
            opacity: bgOpacity,
          ),
        ),
        child: child,
      );
    }

    // Non-timeline tabs: render their dedicated views（背景も回す）。
    if (currentTab is NotificationsTab) {
      return withBackground(const NotificationView());
    }
    if (currentTab is AnnouncementsTab) {
      return withBackground(const AnnouncementView());
    }
    // MessagesTab はフィードを持たず、タップ時に /chat へ push する遷移
    // トリガー (#439)。アクティブ化されないようタップ側で intercept する
    // 想定だが、保存された状態の食い違い等で到達した場合は防御的に空表示。
    if (currentTab is MessagesTab) return const SizedBox.shrink();
    if (currentTab is ChannelTab) {
      // アカウント切替で ChannelSupport を持たない adapter (Mastodon 等) に
      // 移った直後、selectedTabProvider が前アカウントの ChannelTab を
      // 保持していることがある (#461)。タブバー側は visibleTabsProvider の
      // capability check で除外されるが、selectedTab の値がここに到達する
      // 場合は通常タイムライン経路にフォールスルーさせて整合を取る。
      final adapter = ref.watch(currentAdapterProvider);
      if (adapter is ChannelSupport) {
        return withBackground(
          ChannelTimelineView(
            key: ValueKey('channel:${currentTab.id}'),
            channelId: currentTab.id,
            channelName: currentTab.name,
          ),
        );
      }
    }

    // 現在の文脈（アカウント＋タブ種別/タグ/リスト）の contextKey。watch している
    // provider の state が別文脈で取得した「前のキャッシュ」を保持していると、
    // この期待キーと state.contextKey が食い違う。その間はローディングへ落とす
    // (#758)。
    final expectedContextKey = account == null
        ? null
        : timelineContextKey(
            account.key,
            selectedHashtag != null
                ? HashtagTab(selectedHashtag)
                : selectedList != null
                ? ListTab(id: selectedList.id)
                : TimelineTab(selectedType),
          );

    // 文脈切替（アカウント / タブ / ハッシュタグ / リスト変更）で TL をロード中
    // は、直前文脈の TL（前のアカウントの投稿など）をそのまま残さずローディングを
    // 出す。Riverpod は再計算中も valueOrNull に直前値を保持し、さらに account→
    // adapter→timeline の dirty 伝播が HomeScreen の再 build より遅れることがある
    // ため、isLoading 判定だけでは「前の文脈の値（しかも isLoading=false）」を
    // 取りこぼす。そこで state.contextKey が現在の期待キーと食い違う＝前文脈の
    // キャッシュなら、isLoading の有無に関わらずローディングへ落とす（同一アカウント
    // 内のタブ切替でも前 TL を出さない、#758）。stale 判定は接続インジケータの色
    // (_StreamStatusIndicator) と同じ [_timelineIsStale] を共有して drift を防ぐ
    // (#764)。ただし pull-to-refresh（_pullRefreshing）は現データを残す（リスト
    // 消失を防ぐ・RefreshIndicator が自前のスピナーを出す）。
    final showingStale = shouldCollapseToLoading(
      timeline: timeline,
      expectedContextKey: expectedContextKey,
      pullRefreshing: _pullRefreshing,
    );
    final effectiveTimeline = showingStale
        ? const AsyncValue<TimelineState>.loading()
        : timeline;

    // 既読位置のマーカー取得を、TL の REST 取得と並行に走らせる (#890)。ここは
    // TL がまだローディング中でも通るので、描画を待たずに往復を始められる。
    // 復元対象と同じ条件（ホーム TL・リスト/タグでない）でだけ投げる。
    if (selectedList == null &&
        selectedHashtag == null &&
        selectedType == TimelineType.home) {
      _prefetchHomeMarker();
    }

    // ↑ ↓ キーのハンドラはタイムライン領域だけを包む。下端の [SimplePostBar] を
    // 内側に入れると、入力欄にフォーカスがあるときの ↑ ↓（カーソル移動 / IME の
    // 候補選択）まで奪ってしまう (#849)。
    Widget body = Column(
      children: [
        Expanded(
          child: wrapKeyboardListNavigation(
            child: effectiveTimeline.when(
              data: (tlState) {
                // ↑ ↓ キーの対象を、いま描画しているものと同じリストに揃える (#849)。
                _keyboardPosts = tlState.posts;
                // Restore marker position on first load (home timeline only).
                // 起動時キャッシュの先出し (#890) では位置決めをしない。直後に
                // 届く REST の結果で並びが変わり、一度きりの復元が無駄打ちに
                // なるため、サーバーから来た一覧を待つ。
                // `selectedHashtag == null` を省いてはいけない。
                // [selectedTimelineTypeProvider] は「TL タブでなければ home」を
                // 返すので (timeline_provider.dart)、**ハッシュタグタブでも
                // `selectedType == home` が成立する**。省くとタグ TL の一覧に
                // 対してホームのマーカーを探しに行き、一度きりの復元を無駄打ち
                // したうえで、後からホームタブへ移っても復元されなくなる。
                // 保存 ([_onPositionsChanged])・先行取得 ([_prefetchHomeMarker]
                // の呼び出し) と 3 点で条件を揃える。
                if (selectedList == null &&
                    selectedHashtag == null &&
                    selectedType == TimelineType.home &&
                    !tlState.fromCache &&
                    tlState.posts.isNotEmpty) {
                  _restoreMarker(tlState.posts);
                }
                return RefreshIndicator(
                  key: _refreshIndicatorKey,
                  onRefresh: () async {
                    _rearmMarkerRestore();
                    // リフレッシュ中は上の isLoading 判定でローディングへ落とさず現
                    // データを残す。完了で必ず戻す。
                    setState(() => _pullRefreshing = true);
                    try {
                      // ⚠ 更新先の判定は provider へ寄せてある (#1157)。ここと
                      // メニュー / Ctrl+R の経路で分岐が二重化し、**チャンネル
                      // タブだけ本線 TL を取り直していた**ため。
                      final refreshed = ref.refresh(
                        ref.read(currentTimelineRefreshTargetProvider),
                      );
                      await refreshed;
                    } finally {
                      if (mounted) {
                        setState(() => _pullRefreshing = false);
                      }
                    }
                  },
                  // ⚠ TL が空のまま続きを持つときは、手で先を引ける入口を
                  // 出す (#1283)。空の一覧はスクロールできないので、
                  // [_onPositionsChanged] の続き読みが二度と呼ばれない。
                  // ⚠ どの TL でも出してよい —— 続き読みは生のカーソル（消す
                  // 前の末尾）で進むので、空の一覧からでも先へ進む (#1292)。
                  child: tlState.posts.isEmpty && tlState.hasMore
                      ? ListView(
                          children: [
                            const SizedBox(height: 120),
                            Center(
                              child: TimelineOlderPrompt(
                                isLoading: tlState.isLoadingMore,
                                onLoadOlder: _loadMoreSelected,
                              ),
                            ),
                          ],
                        )
                      : ScrollablePositionedList.separated(
                          itemScrollController: _itemScrollController,
                          itemPositionsListener: _itemPositionsListener,
                          itemCount: _noteListItemCount(
                            tlState.posts.length +
                                (tlState.isLoadingMore || olderStalled(tlState)
                                    ? 1
                                    : 0),
                          ),
                          separatorBuilder: (_, _) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            if (index >= tlState.posts.length) {
                              // 上限まで引いても見える投稿が出なかったときは、
                              // 手で先を引ける入口を出す (#1292)。何も足されない
                              // と一覧の長さが変わらず、続き読みの合図が来ない。
                              if (!tlState.isLoadingMore) {
                                return TimelineOlderPrompt(
                                  isLoading: false,
                                  onLoadOlder: _loadMoreSelected,
                                );
                              }
                              return const Padding(
                                padding: EdgeInsets.all(16),
                                child: Center(
                                  child: CircularProgressIndicator(),
                                ),
                              );
                            }
                            final post = tlState.posts[index];
                            // 投稿 id をキーにして State を投稿に固定する (#909)。
                            // 無いと streaming の先頭挿入で State が位置ごとズレて
                            // 再利用され、削除中の行の状態が別の投稿へ移る。
                            return PostTile(
                              key: ValueKey(post.id),
                              post: post,
                              selected: keyboardSelectedIndex == index,
                            );
                          },
                        ),
                );
              },
              loading: () {
                _clearKeyboardTargets();
                if (_showScrollTop) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) setState(() => _showScrollTop = false);
                  });
                }
                return const Center(child: CircularProgressIndicator());
              },
              error: (error, stack) {
                _clearKeyboardTargets();
                final message = _timelineErrorMessage(error);
                final canRetry = !_isForbiddenError(error);
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(message, textAlign: TextAlign.center),
                        if (canRetry) ...[
                          const SizedBox(height: 16),
                          ElevatedButton(
                            // ハッシュタグ / リスト / 本線の 3 分岐。表示中の TL を
                            // invalidate しないと**押しても何も起きないボタン**に
                            // なる。タグタブでは本線 TL が購読されていないので、
                            // `timelineProvider` の invalidate は事実上 no-op で、
                            // 復帰手段がタブ切替か Ctrl+R しか残らない（モバイルに
                            // は気づける導線が無い）。分岐は loadMore /
                            // pull-to-refresh / [_refreshCurrentTimeline] と同型。
                            onPressed: () {
                              if (hashtagKey != null) {
                                ref.invalidate(
                                  hashtagTimelineProvider(hashtagKey),
                                );
                              } else if (listKey != null) {
                                ref.invalidate(listTimelineProvider(listKey));
                              } else {
                                ref.invalidate(
                                  timelineProvider(
                                    ref.read(currentTimelineKeyProvider),
                                  ),
                                );
                              }
                            },
                            child: const Text('再試行'),
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        const SimplePostBar(),
      ],
    );

    return withBackground(body);
  }

  void _onSwipe(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    if (velocity.abs() < 300) return;

    final account = ref.read(currentAccountProvider);
    if (account == null) return;
    final storageKey = account.key.toStorageKey();
    final visible = ref.read(visibleTabsProvider(storageKey));
    final currentTab = ref.read(selectedTabProvider);
    final index = visible.indexOf(currentTab);
    if (index < 0) return;

    final next = velocity < 0 ? index + 1 : index - 1;
    if (next < 0 || next >= visible.length) return;

    ref.read(selectedTabProvider.notifier).state = visible[next];
    saveLastTab(ref);
  }

  /// メニュー / ⌘R から現在のタイムラインを再取得する (#841)。pull-to-refresh の
  /// [RefreshIndicator] と同じく、表示中のタブに応じてハッシュタグ / リスト / 本線
  /// タイムラインの provider を refresh する。更新中は現データを残す
  /// （[_pullRefreshing]）ので、ローディングのちらつきを出さない。
  Future<void> _refreshCurrentTimeline() async {
    // メニュー / Ctrl+R からの更新は、pull-to-refresh と同じ [RefreshIndicator] を
    // 明示的に回してスピナーの弧を見せる（onRefresh がハッシュタグ / リスト / 本線の
    // 分岐と _pullRefreshing を一手に担うので分岐の二重化も避ける）(#841)。
    final indicator = _refreshIndicatorKey.currentState;
    if (indicator != null) {
      await indicator.show();
      return;
    }
    // TL がまだ build されていない（ローディング / エラーで RefreshIndicator が
    // 未マウント）ときは currentState が null。スピナーは出せないが更新は行う。
    _rearmMarkerRestore();
    if (mounted) setState(() => _pullRefreshing = true);
    try {
      // ⚠⚠ **チャンネルタブはここへ必ず落ちてくる。**ChannelTimelineView が
      // 描いており、上の RefreshIndicator がマウントされないため。以前は
      // ハッシュタグ / リスト / 本線の 3 分岐しか無く、**画面は変わらないのに
      // 裏で本線 TL を取り直していた** (#1157)。
      final refreshed = ref.refresh(
        ref.read(currentTimelineRefreshTargetProvider),
      );
      await refreshed;
    } finally {
      if (mounted) setState(() => _pullRefreshing = false);
    }
  }

  void _applyLastTab(String saved) {
    final tab = TabType.fromKey(saved);
    if (tab == null) return;

    switch (tab) {
      case TimelineTab(:final type):
        final adapter = ref.read(currentAdapterProvider);
        final supported =
            adapter?.capabilities.supportedTimelines ??
            {TimelineType.home, TimelineType.local, TimelineType.federated};
        if (supported.contains(type)) {
          ref.read(selectedTabProvider.notifier).state = tab;
        }
      case ListTab(:final id):
        final lists = ref.read(listsProvider).valueOrNull ?? [];
        if (lists.any((l) => l.id == id)) {
          ref.read(selectedTabProvider.notifier).state = tab;
        } else {
          _pendingListRestore = id;
        }
      case HashtagTab(:final tag):
        final account = ref.read(currentAccountProvider);
        if (account != null) {
          final config = ref.read(
            tabConfigProvider(account.key.toStorageKey()),
          );
          if (config.any(
            (e) => e.tab is HashtagTab && (e.tab as HashtagTab).tag == tag,
          )) {
            ref.read(selectedTabProvider.notifier).state = tab;
          }
        }
      case ChannelTab(:final id):
        final account = ref.read(currentAccountProvider);
        if (account != null) {
          final config = ref.read(
            tabConfigProvider(account.key.toStorageKey()),
          );
          if (config.any(
            (e) => e.tab is ChannelTab && (e.tab as ChannelTab).id == id,
          )) {
            ref.read(selectedTabProvider.notifier).state = tab;
          }
        }
      case NotificationsTab():
      case AnnouncementsTab():
        ref.read(selectedTabProvider.notifier).state = tab;
      case MessagesTab():
        // MessagesTab はフィードを持たず、push notification 等から飛んで
        // きた場合も /chat に直接遷移する。selectedTab は変更しない。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) context.push('/chat');
        });
      case DeckOnlyTab():
        // デッキのカラム専用 (#1148)。タブとしては保存されない。
        break;
    }
  }

  static bool _isForbiddenError(Object error) {
    if (error is DioException) {
      return error.response?.statusCode == 403;
    }
    return false;
  }

  static String _timelineErrorMessage(Object error) {
    if (_isForbiddenError(error)) {
      return 'このサーバーではこのタイムラインが利用できません';
    }
    return 'タイムラインの読み込みに失敗しました';
  }

  Widget _buildTimelineTabs(BuildContext context) {
    final adapter = ref.watch(currentAdapterProvider);
    final isMastodon =
        adapter != null &&
        !(adapter.capabilities.supportedTimelines.contains(
          TimelineType.social,
        ));

    final account = ref.watch(currentAccountProvider);
    final storageKey = account?.key.toStorageKey();
    final visible = storageKey != null
        ? ref.watch(visibleTabsProvider(storageKey))
        : <TabType>[const TimelineTab(TimelineType.home)];
    final currentTab = ref.watch(selectedTabProvider);

    // Resolve list names for ListTab entries.
    final allLists = ref.watch(listsProvider).valueOrNull ?? [];

    // マウスドラッグでタブ列を掴んで横スクロールできるよう、設定 ON 時のみ
    // ScrollBehavior を override (#574)。OFF (default) はトラックパッド
    // 2 本指スワイプの既存挙動を維持。
    final mouseDragEnabled = ref.watch(mouseDragScrollProvider);
    // 横にスクロールする列なので、幅ではなく画面の幅で縮める (#1470)。狭い
    // 画面ではローカル TL を「このコミュニティ（#タグ）」でなく「#タグ」にする。
    final compactTabs =
        MediaQuery.sizeOf(context).width < kCompactTabLabelMaxScreenWidth;
    final tabsScroll = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          ...visible.map((tab) {
            final label = tabLabel(
              ref,
              tab,
              isMastodon,
              adapter,
              allLists,
              compact: compactTabs,
            );
            // MessagesTab はフィードを持たず /chat に push する遷移トリガー
            // (#439)。タップでも selectedTabProvider を切り替えない (= 戻った
            // ときに元のタブが活きている)。
            final isSelected = tab is! MessagesTab && tab == currentTab;
            return _tabChip(context, label, isSelected, () {
              if (tab is MessagesTab) {
                context.push('/chat');
                return;
              }
              ref.read(selectedTabProvider.notifier).state = tab;
              saveLastTab(ref);
            });
          }),
          // Tab management button.
          IconButton(
            icon: const Icon(Icons.tune, size: 20),
            tooltip: 'タブ管理',
            padding: const EdgeInsets.symmetric(horizontal: 8),
            constraints: const BoxConstraints(),
            onPressed: () => _showTabManagement(context),
          ),
        ],
      ),
    );
    return mouseDragEnabled
        ? ScrollConfiguration(
            behavior: const MouseDragScrollBehavior(),
            child: tabsScroll,
          )
        : tabsScroll;
  }

  void _showTabManagement(BuildContext context) {
    final account = ref.read(currentAccountProvider);
    if (account == null) return;
    final storageKey = account.key.toStorageKey();
    final adapter = ref.read(currentAdapterProvider);
    final isMastodon =
        adapter != null &&
        !(adapter.capabilities.supportedTimelines.contains(
          TimelineType.social,
        ));

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (_) =>
          TabManagementSheet(storageKey: storageKey, isMastodon: isMastodon),
    );
  }

  Widget _tabChip(
    BuildContext context,
    String label,
    bool isSelected,
    VoidCallback onTap,
  ) {
    final colorScheme = Theme.of(context).colorScheme;

    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: isSelected ? colorScheme.primary : Colors.transparent,
              width: 3,
            ),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: isSelected
                ? colorScheme.primary
                : colorScheme.onSurfaceVariant,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
          ),
        ),
      ),
    );
  }

  Widget _buildServerBadge(BuildContext context, WidgetRef ref, String host) {
    final themeColors = ref.watch(hostThemeColorProvider);
    // 取り違えの手当て (#1331)。
    return ServerBadge.fromHost(host, themeColors: themeColors, showIcon: true);
  }
}

/// 本線タイムラインのライブ更新（streaming）接続状態を常時表示する小さな
/// ドット (#714)。`timelineProvider` の [StreamConnectionState] を反映する。
/// 枯渇可視化 (#588) も exhausted 状態として内包する。
/// TL provider の現在値が「別文脈で取得した前のキャッシュ」か判定する (#758)。
///
/// 期待 contextKey（現在のアカウント＋タブ/タグ/リスト）と state が持つ
/// contextKey が食い違えば stale。account→adapter→timeline の dirty 伝播が
/// 遅れて `isLoading=false` のまま前文脈の値が残るケースを拾う。HomeScreen 本体
/// の TL 差し替え（[_HomeScreenState.build]）と接続インジケータの色
/// （[_StreamStatusIndicator]）が同じ判定を共有し、片方だけ条件が変わって
/// silently drift するのを防ぐため 1 箇所に集約する (#764)。
bool _timelineIsStale(AsyncValue<dynamic> async, String? expectedContextKey) =>
    expectedContextKey != null &&
    async.valueOrNull?.contextKey != expectedContextKey;

/// 表示中の TL をローディング（スピナー）へ落とすか。判定理由は [_HomeScreenState.build]
/// の呼び出し箇所のコメントを参照。
///
/// **決着済みのエラーは決して隠さない**。[_timelineIsStale] は「値が期待 contextKey と
/// 一致しない」で stale と判定するが、初回取得が失敗した [AsyncError] は前値を持たない
/// ため `valueOrNull` が null になり、**必ず stale 側へ倒れる**。そのまま潰すと
/// エラー文も再試行ボタンも出ないまま**スピナーが回り続ける**。
///
/// 踏むのは「アカウントの復元は通ったが、タイムライン取得だけ失敗した」ときで、
/// 具体的にはサーバーの部分障害・タイムラインエンドポイントの 5xx / 429、または
/// 復元とタイムライン取得の間に回線が切れた場合。**完全なオフライン起動では踏まない**
/// （`restoreSessions` の `getMyself` が落ちて `current` が null になり、router が
/// `/server` へ飛ばすのでタイムライン画面まで到達しない。v1.53 の実機確認で確定）。
///
/// なお #890 のキャッシュ先出し経路は前値が残るので stale にならず、キャッシュの
/// 有無で挙動が割れていた。
///
/// リフレッシュ中の [AsyncLoading]（前回のエラーを引き継いだ状態）は `isLoading` が
/// true なので、ここでは素通りしてスピナーになる。
@visibleForTesting
bool shouldCollapseToLoading({
  required AsyncValue<dynamic> timeline,
  required String? expectedContextKey,
  required bool pullRefreshing,
}) {
  // pull-to-refresh は現データを残す（RefreshIndicator が自前のスピナーを出す）。
  if (pullRefreshing) return false;
  if (timeline.hasError && !timeline.isLoading) return false;
  return timeline.isLoading || _timelineIsStale(timeline, expectedContextKey);
}

class _StreamStatusIndicator extends ConsumerStatefulWidget {
  const _StreamStatusIndicator();

  @override
  ConsumerState<_StreamStatusIndicator> createState() =>
      _StreamStatusIndicatorState();
}

class _StreamStatusIndicatorState
    extends ConsumerState<_StreamStatusIndicator> {
  // 速い再接続は色のちらつきだけだと目視できないため、切断検知 (reconnectCount
  // 増加) で一定時間 橙をラッチして必ず見えるようにする (#782)。
  Timer? _flashTimer;
  bool _flashing = false;
  int? _seenReconnectCount;

  @override
  void dispose() {
    _flashTimer?.cancel();
    super.dispose();
  }

  void _onReconnectCount(int count) {
    final prev = _seenReconnectCount;
    _seenReconnectCount = count;
    if (prev != null && count > prev && mounted) {
      _flashTimer?.cancel();
      setState(() => _flashing = true);
      _flashTimer = Timer(const Duration(milliseconds: 1200), () {
        if (mounted) setState(() => _flashing = false);
      });
    }
  }

  static String _fmtTime(DateTime t) {
    final l = t.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(l.hour)}:${two(l.minute)}:${two(l.second)}';
  }

  @override
  Widget build(BuildContext context) {
    final key = ref.watch(currentTimelineKeyProvider);
    final async = ref.watch(timelineProvider(key));
    // 切断検知 (reconnectCount 増加) を拾って flash を発火する (#782)。
    ref.listen(timelineProvider(key), (prev, next) {
      _onReconnectCount(next.valueOrNull?.reconnectCount ?? 0);
    });
    // リロード中（アカウント/文脈切替・起動時の current 着地・pull-to-refresh）は
    // 直前 state の接続状態が valueOrNull に残るため、そのまま読むと「前のアカウント
    // の緑」を新しい文脈のロード完了まで見せてしまう。低速回線ではこの窓が数秒に
    // 伸び、サーバーは新 TL を返しているのに「緑なのに中身が来ない/古い」体感に
    // なる。build() 実行中（isLoading）に加え、state.contextKey が現在の期待キーと
    // 食い違う（＝前文脈のキャッシュ。dirty 伝播が遅れて isLoading=false のまま残る
    // ケース）間も connecting を表示し、緑は「この文脈の TL がロード済み＋live」
    // だけを意味するようにする (#758)。
    final expectedContextKey = timelineContextKey(
      key.account,
      TimelineTab(key.type),
    );
    final stale = _timelineIsStale(async, expectedContextKey);
    // 前文脈のキャッシュや build 中は再接続カウント等を出さない（現在の文脈の
    // 値だけを正直に出すため）。
    final st = (async.isLoading || stale) ? null : async.valueOrNull;
    final conn = st?.streamConnectionState ?? StreamConnectionState.connecting;
    // 色とラベルの正本は `stream_connection_display.dart`（デッキと共有・#1235）。
    final (color: baseColor, :label) = streamConnectionDisplay(context, conn);
    // 速い再接続でも見えるよう、flash 中は live でも切断色を見せる (#782)。
    final color = (_flashing && conn == StreamConnectionState.live)
        ? Colors.orange
        : baseColor;

    // 再接続の詳細 (回数バッジ + 直近切断時刻) は既定で隠し、診断したい人だけ
    // 設定で ON にする (#786)。切断・再接続は正常挙動で、回数表示は一般ユーザーを
    // 不安にさせる逆効果のため。接続状態ラベルと flash は設定に関わらず常時出す。
    final showDetail = ref.watch(showStreamReconnectDetailProvider);
    final count = st?.reconnectCount ?? 0;
    final lastAt = st?.lastDisconnectedAt;
    final tooltip = StringBuffer(streamConnectionTooltip(label));
    if (showDetail && count > 0) {
      tooltip.write('\n再接続 $count 回');
      if (lastAt != null) tooltip.write('・直近切断 ${_fmtTime(lastAt)}');
    }

    return Tooltip(
      message: tooltip.toString(),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.circle, size: 10, color: color),
            // 再接続回数を小さく併記し、「ちょくちょく切れている」を回数で正直に
            // 見せる (#782)。既定では隠し、詳細表示 ON かつ 0 でないときだけ出す
            // (#786)。
            if (showDetail && count > 0) ...[
              const SizedBox(width: 3),
              Text(
                '$count',
                style: TextStyle(
                  fontSize: 10,
                  color: color,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// オンラインで使えるアカウントが無く、到達不能でオフライン保持中のアカウント
/// だけがある状態の代替ホーム (#792)。ログイン画面へ戻さずに「接続できません
/// ／再試行中」を表示し、サーバー復帰で自動的に通常のタイムラインへ戻る
/// （復元成功でオフライン → オンライン昇格し、`account != null` になった時点で
/// [HomeScreen.build] が通常経路を返す）。
class _OfflineHomeScaffold extends ConsumerWidget {
  const _OfflineHomeScaffold();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final offline = ref.watch(offlineAccountsProvider);
    // 到達不能が 1 件も無い＝全部が「未接続」(#967)。設定のインポート直後
    // （#857 はトークンを持ち込まない）はこの状態になる。自動で戻る見込みが
    // 無いので、待たせる文言を出さずログインへ促す。
    final allNeedLogin = offline.every((o) => !o.recoverableByRetry);

    // ⚠ キーリングの旗は `ref` を持たない storage 層が立てるので、riverpod では
    // なく Listenable で見る（`_SecretServiceNotice` と同じ）。見出しと本文を
    // 原因に合わせて出し分ける (#1393)。
    return ListenableBuilder(
      listenable: Listenable.merge([
        SecureStorageHealth.notifier,
        SecureStorageHealth.lockedNotifier,
      ]),
      builder: (context, _) => _build(context, ref, offline, allNeedLogin),
    );
  }

  Widget _build(
    BuildContext context,
    WidgetRef ref,
    List<OfflineAccount> offline,
    bool allNeedLogin,
  ) {
    final anyRetrying = offline.any((o) => o.retrying);
    final keyringUnavailable = SecureStorageHealth.unavailable;
    final keyringLocked = SecureStorageHealth.locked;
    final copy = offlineHomeCopy(
      allNeedLogin: allNeedLogin,
      anyRetrying: anyRetrying,
      keyringUnavailable: keyringUnavailable,
      keyringLocked: keyringLocked,
      secretUnreadable: offline.any(
        (o) => o.recoverableByRetry && o.canReconnect,
      ),
    );
    final keyringCause = !allNeedLogin && keyringUnavailable;

    return Scaffold(
      appBar: AppBar(
        title: Text(copy.title),
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
      ),
      body: BottomSafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.all(24),
              children: [
                Icon(
                  allNeedLogin
                      ? Icons.link_off
                      : keyringCause
                      ? Icons.key_off_outlined
                      : Icons.cloud_off,
                  size: 64,
                  color: Theme.of(context).colorScheme.outline,
                ),
                const SizedBox(height: 16),
                // 見出しと本文の出し分けと、その理由（#917 / #938 / #967 /
                // #1393）は `offlineHomeCopy` の doc にある。
                Text(
                  copy.heading,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                if (copy.body case final body?) ...[
                  const SizedBox(height: 8),
                  Text(body, textAlign: TextAlign.center),
                ],
                // ⚠⚠ **キーリングが死んでいると、ここまでの文言は全部嘘になる**
                // (#1085)。secure storage が応答しないとログイン情報を読めず、
                // 到達不能と区別がつかないまま「サーバーが停止中かも」「自動で
                // 再試行します」と言うことになる。**待っても直らない**ので、
                // 原因と次の一手を名指しする。
                // ⚠ 原因がキーリングと分かっているときは、枠の見出しが AppBar と
                // 同じ文字列になるので出さない (#1403)。
                _SecretServiceNotice(showHeading: !keyringCause),
                const SizedBox(height: 24),
                for (final o in offline)
                  Card(
                    child: ListTile(
                      leading: Icon(
                        o.recoverableByRetry
                            ? Icons.person_off_outlined
                            : Icons.link_off,
                      ),
                      title: Text(
                        o.handle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      // #938 で `retrying` は「この瞬間 probe が走っている」に
                      // 変わった。合間は「接続を待っています」＝自動再試行は
                      // 続いている（「接続できません」だと終わったように読める）。
                      subtitle: Text(
                        !o.recoverableByRetry
                            ? disconnectedAccountSubtitle
                            : o.canReconnect && !keyringUnavailable
                            ? unreadableAccountSubtitle
                            : offlineAccountSubtitle(
                                retrying: o.retrying,
                                keyringUnavailable: keyringUnavailable,
                                keyringLocked: keyringLocked,
                              ),
                      ),
                      onTap:
                          !o.recoverableByRetry ||
                              (o.canReconnect && !keyringUnavailable)
                          ? () => context.push(reconnectRouteFor(o.key))
                          : null,
                      trailing: IconButton(
                        // 削除操作は delete_outline に統一する (#828)。ドロワーの
                        // 「このアカウントを削除」(#1297) と同じアイコンに揃える。
                        icon: const Icon(Icons.delete_outline),
                        tooltip: 'このアカウントを削除',
                        onPressed: () =>
                            confirmRemoveOfflineAccount(context, ref, o),
                      ),
                    ),
                  ),
                const SizedBox(height: 16),
                // ⚠ **全件が「未接続」のときは再試行を出さない** (#1014)。
                // [AccountManager.retryOfflineRestores] の対象は #1001 以降
                // `secretMissing` を明示的に除外するので、**まさにこの状態で
                // 押しても黙って何も起きない**。上の説明文も「待っても戻らない」
                // と言っており、押せるボタンがあること自体が矛盾していた。
                // 接続し直す導線は各カードのタップ（`/server?host=...`）が担う。
                if (!allNeedLogin) ...[
                  FilledButton.icon(
                    onPressed: () async {
                      // ⚠ await の前に捕まえる（押した後に画面が差し替わりうる）。
                      final messenger = ScaffoldMessenger.of(context);
                      // ⚠ 利用者が押した再試行。キーリングがロックされていたら
                      // 解除の画面を出す（#1386・自動の経路は出さない）。
                      final ran = await ref
                          .read(accountManagerProvider.notifier)
                          .retryOfflineRestores(userInitiated: true);
                      // ⚠⚠ **確かめ直してもまだ読めなければ、そう言う (#1085)。**
                      // 画面の案内は押す前と同じ文面のままなので、黙ると「押しても
                      // 何も起こらない」に見える（報告者の 181 の検証がその形）。
                      // ⚠ `ran == false` は別の再試行が走っている最中で、そちらが
                      // 同じ仕事をしているので何も言わない。
                      if (ran && SecureStorageHealth.unavailable) {
                        messenger.showSnackBar(
                          const SnackBar(
                            content: Text(
                              'キーリング / Secret Service から、'
                              'まだログイン情報を読み出せません',
                            ),
                          ),
                        );
                      }
                    },
                    icon: const Icon(Icons.refresh),
                    label: const Text('今すぐ再試行'),
                  ),
                  const SizedBox(height: 8),
                ],
                OutlinedButton.icon(
                  onPressed: () => context.push('/server'),
                  icon: const Icon(Icons.person_add),
                  label: const Text('別のアカウントでログイン'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// secure storage からログイン情報を読み出せないときに出す案内 (#1085 / #1104)。
///
/// 応答しなかった（#1085）ときに加え、応答はあったが解錠できなかった（#1104・
/// `SecureStorageHealth.markRefused`）ときも出る。どちらも Secret Service
/// （Linux）のときだけ旗が立つ。
///
/// ⚠⚠ **「真っ黒なウインドウで無反応」よりマシにするのが要件。**Linux で
/// gnome-keyring（Secret Service）が死んでいると、capsicum はログイン情報を
/// 読めない。上に並んでいる「サーバーが停止 / 再構築中かも」「自動で再試行を
/// 続けます」は**その場合すべて嘘**になり、待っても直らない。
///
/// ⚠ **原因（キーリング）と次の一手が伝わればよい。**報告者は「アプリの更新で
/// 壊れた」と受け取り、v1.58 まで遡って試して初めて原因に辿り着いた。
///
/// [SecureStorageHealth] は `ref` を持たない storage 層から立てる旗なので、
/// riverpod ではなく `ValueListenableBuilder` で見る。
class _SecretServiceNotice extends StatelessWidget {
  const _SecretServiceNotice({required this.showHeading});

  /// 枠の見出しの行（鍵のアイコンと原因）を出すか (#1403)。
  ///
  /// 原因がキーリングと分かっているときは、AppBar と上の大きな鍵のアイコンが
  /// 同じことを言っているので出さない。全件が未接続のときは AppBar が
  /// 「未接続のアカウント」なので出す。
  final bool showHeading;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        SecureStorageHealth.notifier,
        SecureStorageHealth.lockedNotifier,
      ]),
      builder: (context, _) {
        if (!SecureStorageHealth.unavailable) return const SizedBox.shrink();
        // ⚠ ロック中と分かっているときは、原因と戻し方を言う (#1386)。
        // 自動の再試行はロックされたキーリングを読まない（読むと OS の解除の
        // 画面が出続ける）ので、利用者が解除するまで戻らない。
        final locked = SecureStorageHealth.locked;
        final scheme = Theme.of(context).colorScheme;
        return Padding(
          padding: const EdgeInsets.only(top: 16),
          child: Card(
            color: scheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (showHeading) ...[
                    Row(
                      children: [
                        Icon(
                          Icons.key_off_outlined,
                          color: scheme.onErrorContainer,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            locked ? 'キーリングがロックされています' : 'ログイン情報を読み出せません',
                            style: Theme.of(context).textTheme.titleSmall
                                ?.copyWith(color: scheme.onErrorContainer),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ],
                  if (locked)
                    Text(
                      'この端末のパスワード保管庫（キーリング）がロックされて'
                      'いるため、ログイン情報を読み出せません。アカウント情報は'
                      '消えていません。キーリングを解除すると自動で戻ります。'
                      '「今すぐ再試行」を押すと、解除の画面を出せます。',
                      style: TextStyle(color: scheme.onErrorContainer),
                    )
                  else
                    Text(
                      // ⚠ OS の呼び名を出す。「セキュアストレージ」だけでは何を
                      // 調べればいいか分からない。
                      // ⚠ **「応答しませんでした」と言い切らない (#1104)。**旗は
                      // 応答が返らない場合（#1085）だけでなく、**応答は返ったが
                      // 解錠できなかった**場合にも立つ。後者で「応答しなかった」
                      // と書くと、キーリングが動いていることを知っている
                      // ユーザーには嘘に見える。
                      'この端末のパスワード保管庫（キーリング / Secret Service）'
                      'を読み出せませんでした。アカウント情報は消えていません。'
                      'ほかのアプリでもパスワードの保存・読み出しに失敗している'
                      '場合は、端末を再起動すると直ることがあります。',
                      style: TextStyle(color: scheme.onErrorContainer),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
