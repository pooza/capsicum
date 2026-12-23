import 'dart:async';

import 'package:capsicum_backends/capsicum_backends.dart'
    show knownSoftwareName;
import 'package:capsicum_core/capsicum_core.dart' as cc;
import 'package:capsicum_core/capsicum_core.dart' hide Page;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../constants.dart';
import '../../provider/account_manager_provider.dart';
import '../../provider/is_cat_provider.dart';
import '../../provider/preferences_provider.dart';
import '../../provider/server_config_provider.dart';
import '../../provider/supporter_status_provider.dart';
import '../../service/info_bot_follow_keeper.dart';
import '../../service/sentry_op_failure.dart';
import '../../service/server_version_checker.dart';
import '../../service/tco_resolver.dart';
import '../../url_helper.dart';
import '../../util/emoji_url.dart';
import '../../util/exception_scrub.dart';
import '../../util/user_acct.dart';
import '../util/deck_navigation.dart';
import '../util/fediverse_link.dart';
import '../util/hashtag_actions.dart';
import '../util/op_error.dart';
import '../util/provider_scope_carrier.dart';
import '../util/relative_time.dart';
import '../util/scroll_thresholds.dart';
import '../util/visible_timeline.dart';
import '../widget/block_server_dialog.dart';
import '../widget/bottom_safe_area.dart';
import '../widget/content_parser.dart';
import '../widget/emoji_text.dart';
import '../widget/featured_tags_editor_sheet.dart';
import '../widget/featured_tags_section.dart';
import '../widget/filter_scope.dart';
import '../widget/page_card.dart';
import '../widget/post_tile.dart';
import '../widget/report_comment_dialog.dart';
import '../widget/retry_error_view.dart';
import '../widget/server_badge.dart';
import '../widget/timeline_older_prompt.dart';
import '../widget/user_avatar.dart';

/// プロフィール画面のタブ種別。表示するタブ集合は adapter のケーパビリティと
/// Mastodon 4.6 の show_media 設定（#732）で動的に決まるため、位置インデックスの
/// 直書きをやめ、この列挙で意味付けする。
enum _ProfileTab { posts, media, gallery, pages, clips }

/// 相手が、開いているアカウント（[accountHost]）と同じサーバーの人か。
/// host が無い（空も含む）相手は同じサーバーとして扱い、host は大文字小文字を
/// 区別しない。判定の正本は [isLocalHost]（`acctOf` と同じ条件・#1372）。
///
/// 同じサーバーの中でしか成り立たないものの出し分けに使う: Misskey のチャット、
/// Misskey の実績（#1363・実績は連合しないので、他のサーバーの人は必ず空）。
bool isSameServerUser(User user, String accountHost) =>
    isLocalHost(user.host, localHost: accountHost);

/// プロフィールに「実績」ボタンを出すか (#1363)。開いているアカウントが実績を
/// 持つサーバー（Misskey）で、相手が同じサーバーの人（自分を含む）のときだけ。
bool showsAchievementsButton({
  required Object? adapter,
  required User user,
  required String? accountHost,
}) =>
    adapter is AchievementSupport &&
    accountHost != null &&
    isSameServerUser(user, accountHost);

/// プロフィールのフォローボタンの状態 (#1400)。
///
/// ⚠ 以前は `following` だけで 2 状態にしていたので、**リクエスト中**（承認制の
/// 相手・Mastodon の外部のアカウントで Accept が届くまで）も「フォロー」と出て、
/// 押すとフォローをもう一度送っていた。取り下げる手段も無かった。
enum FollowButtonState {
  /// フォローしていない。押すとフォローする。
  follow('フォロー', Icons.person_add),

  /// 承認待ち。押すとリクエストを取り下げる。
  ///
  /// ⚠ ラベルは状態（Misskey の Web の「フォロー許可待ち」と同じ）で、押したら
  /// 何が起きるかを言っていないので、tooltip で添える (#1403・2026-11-22 pooza)。
  /// 「フォロー解除」と同じく確認は挟まない（取り下げても申請し直せる）。
  requested('リクエスト中', Icons.hourglass_top, tooltip: '押すとフォローリクエストを取り消します'),

  /// フォロー中。押すとフォローを解除する。
  unfollow('フォロー解除', Icons.person_remove);

  const FollowButtonState(this.label, this.icon, {this.tooltip});

  final String label;
  final IconData icon;

  /// ラベルだけでは押したときの動きが分からない状態に添える説明。
  final String? tooltip;
}

/// [rel] からボタンの状態を決める。⚠ フォロー中を先に見る（両方立つことは
/// 無いはずだが、立っていたらフォロー中として扱う）。
FollowButtonState followButtonStateOf(UserRelationship rel) {
  if (rel.following) return FollowButtonState.unfollow;
  if (rel.requested) return FollowButtonState.requested;
  return FollowButtonState.follow;
}

class ProfileScreen extends ConsumerStatefulWidget {
  final User user;

  /// デッキのカラムの中身として描く (#1148)。戻るボタンを出さない（閉じるのは
  /// カラムのヘッダー）。⚠ 戻るボタンの `pop` はデッキ画面ごと閉じてしまう。
  final bool embedded;

  const ProfileScreen({super.key, required this.user, this.embedded = false});

  @override
  ConsumerState<ProfileScreen> createState() => _ProfileScreenState();
}

/// 2 つの時点のユーザーのデコが、並びも調整も含めて同じか (#1431)。
@visibleForTesting
bool hasSameDecorations(User a, User b) {
  if (a.avatarDecorations.length != b.avatarDecorations.length) return false;
  for (final (i, d) in a.avatarDecorations.indexed) {
    final e = b.avatarDecorations[i];
    if ((d.id, d.url, d.angle, d.flipH, d.offsetX, d.offsetY) !=
        (e.id, e.url, e.angle, e.flipH, e.offsetX, e.offsetY)) {
      return false;
    }
  }
  return true;
}

class _ProfileScreenState extends ConsumerState<ProfileScreen>
    with TickerProviderStateMixin {
  final _scrollController = ScrollController();
  late TabController _tabController;
  late User _user = widget.user;
  List<Post> _pinnedPosts = [];

  /// プロフィールで紹介しているハッシュタグ (#1075)。Mastodon のみ。
  List<FeaturedTag> _featuredTags = const [];
  List<Post> _posts = [];
  bool _loadingPosts = true;
  bool _loadingMore = false;
  bool _hasMore = true;

  /// 直前に読んだページが全部 hide で、何も足せなかった（PR #1285 の Codex P2）。
  /// 一覧の長さが変わらずスクロールの合図が来ないので、末尾に入口を出す。
  bool _postsStalled = false;

  List<Post> _mediaPosts = [];
  bool _loadingMediaPosts = true;
  bool _loadingMoreMedia = false;
  bool _hasMoreMedia = true;
  bool _mediaStalled = false;
  bool _mediaTabLoaded = false;

  List<GalleryPost> _galleryPosts = [];
  bool _loadingGallery = true;
  bool _loadingMoreGallery = false;
  bool _hasMoreGallery = true;
  bool _galleryTabLoaded = false;

  List<cc.Page> _pages = [];
  bool _loadingPages = true;
  bool _loadingMorePages = false;
  bool _hasMorePages = true;
  bool _pagesTabLoaded = false;

  // その人の公開のクリップ (#1377)。
  List<NoteClip> _clips = [];
  bool _loadingClips = true;
  bool _loadingMoreClips = false;
  bool _hasMoreClips = true;
  bool _clipsTabLoaded = false;

  // ギャラリー・ページ・クリップのタブの失敗（v2.15 のリリース前レビュー・
  // #1428）。⚠ 最初の取得の失敗を「ありません」と出さない。続きの失敗は
  // 末尾に再試行を出し、自動では叩き直さない（`_hasMore` を true のまま
  // 残すと、末尾に来るたびに失敗する取得を投げ続けていた）。
  Object? _galleryError;
  bool _galleryMoreFailed = false;
  Object? _pagesError;
  bool _pagesMoreFailed = false;
  Object? _clipsError;
  bool _clipsMoreFailed = false;

  bool get _hasGalleryTab => ref.read(currentAdapterProvider) is GallerySupport;
  bool get _hasPagesTab => ref.read(currentAdapterProvider) is PagesSupport;
  bool get _hasClipsTab =>
      ref.read(currentAdapterProvider) is ClipFavoriteSupport;

  /// 表示するタブの順序付きリスト。adapter のケーパビリティに加え、Mastodon 4.6
  /// の show_media 設定（#732）でメディアタブの有無が決まる。show_media が未対応
  /// サーバー（null）や true のときは従来どおりメディアタブを出す。
  List<_ProfileTab> get _visibleTabs => [
    _ProfileTab.posts,
    if (_user.showMedia != false) _ProfileTab.media,
    if (_hasGalleryTab) _ProfileTab.gallery,
    if (_hasPagesTab) _ProfileTab.pages,
    if (_hasClipsTab) _ProfileTab.clips,
  ];

  static const _tabLabels = <_ProfileTab, String>{
    _ProfileTab.posts: '投稿',
    _ProfileTab.media: 'メディア',
    _ProfileTab.gallery: 'ギャラリー',
    _ProfileTab.pages: 'ページ',
    _ProfileTab.clips: 'クリップ',
  };

  UserRelationship? _relationship;
  bool _relationshipLoading = false;

  bool get _isOwnProfile {
    final current = ref.read(currentAccountProvider);
    return current != null && current.user.id == widget.user.id;
  }

  /// 「メッセージを送る」ボタンを出してよいか。
  /// - 現アカウントが ChatSupport かつ canWriteChat == true（自分のロールが
  ///   送信可能。readonly では false）
  /// - 相手の canChat == true（相手のロールが chat 可能）
  /// - リモートユーザー（host が現サーバーと違う）は対象外。Misskey の
  ///   chat は同一サーバー内でのみ成立する仕様
  bool _canStartChatWith(User user) {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! ChatSupport) return false;
    if (!(adapter as ChatSupport).canWriteChat) return false;
    if (user.canChat != true) return false;
    final account = ref.read(currentAccountProvider);
    if (account == null) return false;
    return isSameServerUser(user, account.key.host);
  }

  /// 自己紹介の span (#1365)。⚠ 組み直しのたびに作り直さない理由は
  /// [ContentSpanCache]（デッキのカラムにも入る）。
  final _bioSpans = ContentSpanCache();

  /// 補足情報の値の span。欄の位置ごとに 1 つ (#1372)。
  final _fieldSpans = <ContentSpanCache>[];

  /// t.co を解決できた回数。自己紹介の span の鍵に入れて、解決したら描き直す。
  int _tcoResolvedCount = 0;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: _visibleTabs.length, vsync: this);
    _tabController.addListener(_onTabChanged);
    _scrollController.addListener(_onScroll);
    _fetchFullUser();
    _loadPinnedPosts();
    _loadFeaturedTags();
    _loadPosts();
    _loadRelationship();
    _resolveTcoUrls();
  }

  void _resolveTcoUrls() {
    final texts = [
      if (widget.user.description != null) _stripHtml(widget.user.description!),
      ...widget.user.fields.map((f) => _stripHtml(f.value)),
    ];
    for (final text in texts) {
      TcoResolver.resolveAllIn(text, () {
        if (mounted) setState(() => _tcoResolvedCount++);
      });
    }
  }

  void _onTabChanged() {
    // タブ切替でコンテンツ sliver（_buildTabContent は _tabController.index を
    // 参照）を追従させるため、settle 時に rebuild する。
    if (!_tabController.indexIsChanging && mounted) setState(() {});
    final tabs = _visibleTabs;
    if (_tabController.index >= tabs.length) return;
    switch (tabs[_tabController.index]) {
      case _ProfileTab.media:
        if (!_mediaTabLoaded) _loadMediaPosts();
      case _ProfileTab.gallery:
        if (!_galleryTabLoaded) _loadGalleryPosts();
      case _ProfileTab.pages:
        if (!_pagesTabLoaded) _loadPages();
      case _ProfileTab.clips:
        if (!_clipsTabLoaded) _loadClips();
      case _ProfileTab.posts:
        break;
    }
  }

  @override
  void dispose() {
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _bioSpans.dispose();
    for (final cache in _fieldSpans) {
      cache.dispose();
    }
    super.dispose();
  }

  void _onScroll() {
    if (shouldLoadMore(_scrollController.position)) {
      final tabs = _visibleTabs;
      if (_tabController.index >= tabs.length) return;
      switch (tabs[_tabController.index]) {
        case _ProfileTab.posts:
          _loadMorePosts();
        case _ProfileTab.media:
          _loadMoreMediaPosts();
        case _ProfileTab.gallery:
          _loadMoreGalleryPosts();
        case _ProfileTab.pages:
          _loadMorePages();
        case _ProfileTab.clips:
          _loadMoreClips();
      }
    }
  }

  Future<void> _loadPinnedPosts() async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;
    try {
      final posts =
          await (adapter as dynamic).getPinnedPosts(widget.user.id)
              as List<Post>;
      if (mounted) setState(() => _pinnedPosts = posts);
    } catch (_) {
      // ピン留め投稿非対応の場合は無視して続行。
    }
  }

  /// プロフィールで紹介しているハッシュタグを取る (#1075)。
  ///
  /// 補助的な表示なので、取れなくても黙って出さない（プロフィール本体の表示を
  /// 妨げない・固定投稿と同じ扱い）。
  Future<void> _loadFeaturedTags() async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! FeaturedTagSupport) return;
    try {
      final tags = await (adapter as FeaturedTagSupport).getFeaturedTags(
        widget.user.id,
      );
      if (mounted) setState(() => _featuredTags = tags);
    } catch (_) {
      // 取れなければ出さないだけ（_loadPinnedPosts と同じ）。
    }
  }

  /// 自分の掲載タグを編集するシートを開く (#1075)。変更はその場で表示へ返す。
  void _editFeaturedTags() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => FeaturedTagsEditorSheet(
        initial: _featuredTags,
        onChanged: (tags) {
          if (mounted) setState(() => _featuredTags = tags);
        },
      ),
    );
  }

  void _onPostUpdated(Post updated) {
    setState(() {
      if (updated.pinned) {
        // ピン留め: リストになければ先頭に追加し、通常リストから除去
        if (!_pinnedPosts.any((p) => p.id == updated.id)) {
          _pinnedPosts = [updated, ..._pinnedPosts];
        }
        _posts = _posts.where((p) => p.id != updated.id).toList();
      } else {
        // ピン留め解除: ピン留めリストから除去し、通常リストに復元
        _pinnedPosts = _pinnedPosts.where((p) => p.id != updated.id).toList();
        if (!_posts.any((p) => p.id == updated.id)) {
          _posts = [updated, ..._posts];
        }
      }
    });
  }

  Future<void> _loadPosts() async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;

    try {
      final posts = await _fetchUserPosts(adapter);
      if (mounted) {
        setState(() {
          final pinnedIds = _pinnedPosts.map((p) => p.id).toSet();
          _posts = posts.where((p) => !pinnedIds.contains(p.id)).toList();
          _loadingPosts = false;
          _hasMore = posts.length >= 20;
          _postsStalled = _hasMore && _visible(posts).isEmpty;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _loadingPosts = false);
    }
  }

  Future<void> _loadMorePosts() async {
    if (_loadingMore || !_hasMore || _posts.isEmpty) return;

    setState(() => _loadingMore = true);

    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;

    try {
      final older = await _fetchUserPosts(adapter, maxId: _posts.last.id);
      if (mounted) {
        setState(() {
          _posts = [..._posts, ...older];
          _loadingMore = false;
          _hasMore = older.length >= 20;
          _postsStalled = _hasMore && _visible(older).isEmpty;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _loadingMore = false);
    }
  }

  Future<void> _loadMediaPosts() async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;

    _mediaTabLoaded = true;
    try {
      final posts = await _fetchUserPosts(
        adapter,
        onlyMedia: true,
        excludeReplies: _excludeMediaReplies,
      );
      if (mounted) {
        setState(() {
          _mediaPosts = posts;
          _loadingMediaPosts = false;
          _hasMoreMedia = posts.length >= 20;
          _mediaStalled = _hasMoreMedia && _visible(posts).isEmpty;
        });
      }
    } catch (e) {
      _mediaTabLoaded = false;
      if (mounted) setState(() => _loadingMediaPosts = false);
    }
  }

  Future<void> _loadMoreMediaPosts() async {
    if (_loadingMoreMedia || !_hasMoreMedia || _mediaPosts.isEmpty) return;

    setState(() => _loadingMoreMedia = true);

    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;

    try {
      final older = await _fetchUserPosts(
        adapter,
        maxId: _mediaPosts.last.id,
        onlyMedia: true,
        excludeReplies: _excludeMediaReplies,
      );
      if (mounted) {
        setState(() {
          _mediaPosts = [..._mediaPosts, ...older];
          _loadingMoreMedia = false;
          _hasMoreMedia = older.length >= 20;
          _mediaStalled = _hasMoreMedia && _visible(older).isEmpty;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _loadingMoreMedia = false);
    }
  }

  Future<void> _loadGalleryPosts() async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null || adapter is! GallerySupport) return;

    _galleryTabLoaded = true;
    try {
      final posts = await (adapter as GallerySupport).getUserGalleryPosts(
        widget.user.id,
        query: const TimelineQuery(limit: 20),
      );
      if (mounted) {
        setState(() {
          _galleryPosts = posts;
          _loadingGallery = false;
          _galleryError = null;
          _hasMoreGallery = posts.length >= 20;
        });
      }
    } catch (e, st) {
      _galleryTabLoaded = false;
      _reportTabFailure('gallery.list', 'user_posts', e, st);
      if (mounted) {
        setState(() {
          _loadingGallery = false;
          _galleryError = e;
        });
      }
    }
  }

  void _retryGallery() {
    setState(() {
      _loadingGallery = true;
      _galleryError = null;
    });
    _loadGalleryPosts();
  }

  Future<void> _loadMoreGalleryPosts() async {
    if (_loadingMoreGallery ||
        _galleryMoreFailed ||
        !_hasMoreGallery ||
        _galleryPosts.isEmpty) {
      return;
    }
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null || adapter is! GallerySupport) return;

    setState(() => _loadingMoreGallery = true);
    try {
      final older = await (adapter as GallerySupport).getUserGalleryPosts(
        widget.user.id,
        query: TimelineQuery(maxId: _galleryPosts.last.id, limit: 20),
      );
      if (mounted) {
        setState(() {
          _galleryPosts = [..._galleryPosts, ...older];
          _loadingMoreGallery = false;
          _hasMoreGallery = older.length >= 20;
        });
      }
    } catch (e, st) {
      _reportTabFailure('gallery.list', 'user_posts_more', e, st);
      if (mounted) {
        setState(() {
          _loadingMoreGallery = false;
          _galleryMoreFailed = true;
        });
      }
    }
  }

  Future<void> _loadPages() async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! PagesSupport) return;

    _pagesTabLoaded = true;
    try {
      final pages = await (adapter as PagesSupport).getUserPages(
        widget.user.id,
        query: const TimelineQuery(limit: 20),
      );
      if (mounted) {
        setState(() {
          _pages = pages;
          _loadingPages = false;
          _pagesError = null;
          _hasMorePages = pages.length >= 20;
        });
      }
    } catch (e, st) {
      _pagesTabLoaded = false;
      _reportTabFailure('pages.list', 'user_pages', e, st);
      if (mounted) {
        setState(() {
          _loadingPages = false;
          _pagesError = e;
        });
      }
    }
  }

  void _retryPages() {
    setState(() {
      _loadingPages = true;
      _pagesError = null;
    });
    _loadPages();
  }

  Future<void> _loadMorePages() async {
    if (_loadingMorePages ||
        _pagesMoreFailed ||
        !_hasMorePages ||
        _pages.isEmpty) {
      return;
    }
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! PagesSupport) return;

    setState(() => _loadingMorePages = true);
    try {
      final older = await (adapter as PagesSupport).getUserPages(
        widget.user.id,
        query: TimelineQuery(maxId: _pages.last.id, limit: 20),
      );
      if (mounted) {
        setState(() {
          _pages = [..._pages, ...older];
          _loadingMorePages = false;
          _hasMorePages = older.length >= 20;
        });
      }
    } catch (e, st) {
      _reportTabFailure('pages.list', 'user_pages_more', e, st);
      if (mounted) {
        setState(() {
          _loadingMorePages = false;
          _pagesMoreFailed = true;
        });
      }
    }
  }

  Future<void> _loadClips() async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! ClipFavoriteSupport) return;

    _clipsTabLoaded = true;
    try {
      final clips = await (adapter as ClipFavoriteSupport).getUserClips(
        widget.user.id,
        query: const TimelineQuery(limit: 20),
      );
      if (mounted) {
        setState(() {
          _clips = clips;
          _loadingClips = false;
          _clipsError = null;
          _hasMoreClips = clips.length >= 20;
        });
      }
    } catch (e, st) {
      _clipsTabLoaded = false;
      _reportTabFailure('clip.list', 'user_clips', e, st);
      if (mounted) {
        setState(() {
          _loadingClips = false;
          _clipsError = e;
        });
      }
    }
  }

  void _retryClips() {
    setState(() {
      _loadingClips = true;
      _clipsError = null;
    });
    _loadClips();
  }

  Future<void> _loadMoreClips() async {
    if (_loadingMoreClips ||
        _clipsMoreFailed ||
        !_hasMoreClips ||
        _clips.isEmpty) {
      return;
    }
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! ClipFavoriteSupport) return;

    setState(() => _loadingMoreClips = true);
    try {
      final older = await (adapter as ClipFavoriteSupport).getUserClips(
        widget.user.id,
        query: TimelineQuery(maxId: _clips.last.id, limit: 20),
      );
      if (mounted) {
        setState(() {
          _clips = [..._clips, ...older];
          _loadingMoreClips = false;
          _hasMoreClips = older.length >= 20;
        });
      }
    } catch (e, st) {
      _reportTabFailure('clip.list', 'user_clips_more', e, st);
      if (mounted) {
        setState(() {
          _loadingMoreClips = false;
          _clipsMoreFailed = true;
        });
      }
    }
  }

  /// ギャラリー・ページ・クリップのタブの取得の失敗を残す（#1428）。⚠ 画面は
  /// 閉じていても残す（`ref` は読まない・アカウントは先に取っておけないので
  /// 現在のもの）。
  void _reportTabFailure(
    String tagKey,
    String operation,
    Object error,
    StackTrace stackTrace,
  ) {
    reportOpFailure(
      tagKey: tagKey,
      operation: operation,
      error: error,
      stackTrace: stackTrace,
      account: mounted ? ref.accountForReport : null,
    );
  }

  /// 続きの取得に失敗したときの末尾の行（#1428）。⚠ 自動では取り直さない。
  Widget _loadMoreRetryRow(VoidCallback onRetry) => Padding(
    padding: const EdgeInsets.all(16),
    child: Column(
      children: [
        Text('続きを読み込めませんでした', style: Theme.of(context).textTheme.bodySmall),
        TextButton(onPressed: onRetry, child: const Text('再試行')),
      ],
    ),
  );

  /// 最初の取得に失敗したときの画面（#1428）。⚠「ありません」と出さない。
  List<Widget> _tabError(String what, Object error, VoidCallback onRetry) => [
    SliverFillRemaining(
      hasScrollBody: false,
      child: RetryErrorView(
        message: '$whatを読み込めませんでした\n${summarizeOpError(error)}',
        onRetry: onRetry,
      ),
    ),
  ];

  Future<void> _loadRelationship() async {
    // ⚠ 操作の await 中に画面を閉じると、ここへは dispose 後に来る（#1423）。
    // `_isOwnProfile` も `ref` を読むので、その前に降りる。`_performAction` の
    // catch から呼ぶ 2 回目は try の外なので、投げると fatal になる。
    if (!mounted) return;
    if (_isOwnProfile) return;
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null || adapter is! FollowSupport) return;
    try {
      final rel = await (adapter as FollowSupport).getRelationship(
        widget.user.id,
      );
      if (mounted) setState(() => _relationship = rel);
    } catch (e, st) {
      debugLogException('Failed to load relationship', e, st);
    }
  }

  /// 開いているのが、自分のサーバーのお知らせボットか (#1402)。
  bool get _isOwnInfoBot {
    final host = ref.read(currentAccountProvider)?.key.host;
    if (host == null) return false;
    return InfoBotFollowKeeper.isOwnInfoBot(
      user: widget.user,
      infoBotAcct: ref.read(currentMulukhiyaProvider)?.infoBotAcct,
      localHost: host,
    );
  }

  static const _infoBotLockReason = 'お知らせボットのフォローは解除できません';

  Future<bool> _performAction(Future<void> Function() action) async {
    if (_relationshipLoading) return false;
    setState(() => _relationshipLoading = true);
    try {
      await action();
      await _loadRelationship();
      return true;
    } catch (e) {
      if (mounted) {
        // サーバーが解除・ブロックを拒んだ (#1402) ならその理由を出す。
        final refusal = InfoBotFollowKeeper.refusalMessage(e);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(refusal ?? '操作に失敗しました')));
      }
      debugLogException('User action error', e);
      // ⚠ 失敗したときも関係を取り直す（v2.13 のリリース前レビュー）。開いている
      // 間に相手がフォローを承認すると、Misskey の取り下げ（#1400）は
      // FOLLOW_REQUEST_NOT_FOUND で失敗する。取り直さないと、実際はフォロー中なのに
      // 「リクエスト中」のまま残る。`_loadRelationship` は自分で例外を握る。
      await _loadRelationship();
      return false;
    } finally {
      if (mounted) setState(() => _relationshipLoading = false);
    }
  }

  /// 引っ越し先のアカウント (#1144)。Misskey のときだけ解決して入れる。
  User? _movedDestination;

  /// Misskey の引っ越し先を解決する (#1144)。
  ///
  /// ⚠ Misskey の `movedTo` はローカル DB のユーザー ID しか来ない
  /// （[MovedTo.userId]）ので、行き先を示すには `users/show` の往復が要る。
  /// Mastodon は入れ子の Account で handle / url が分かるので引かない。
  /// ⚠ **失敗しても何もしない** —— バッジは「引っ越しました」のまま出ており、
  /// 行き先は補足。
  Future<void> _resolveMovedTo(User user) async {
    final moved = user.movedTo;
    final id = moved?.userId;
    if (moved == null || id == null || moved.handle != null) return;
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;
    try {
      final destination = await adapter.getUserById(id);
      if (mounted) setState(() => _movedDestination = destination);
    } catch (e) {
      debugLogException('capsicum: profile: resolve movedTo failed', e);
    }
  }

  Future<void> _fetchFullUser() async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;

    try {
      var fullUser = await adapter.getUserById(widget.user.id);
      fullUser = await ref.read(isCatEnricherProvider).enrichUser(fullUser);
      if (mounted) {
        final excludeRepliesBefore = _excludeMediaReplies;
        setState(() => _user = fullUser);
        unawaited(_resolveMovedTo(fullUser));
        // 完全な user 取得で show_media が判明しタブ集合が変わることがある（#732）。
        _syncTabController();
        // メディアタブを先に開いた後で Mastodon 4.6 の show_media_replies=false が
        // 判明した場合、返信添付を含んだ初回結果を破棄して読み直す（#809 race）。
        if (_mediaTabLoaded && _excludeMediaReplies != excludeRepliesBefore) {
          _mediaTabLoaded = false;
          setState(() {
            _mediaPosts = [];
            _loadingMediaPosts = true;
          });
          _loadMediaPosts();
        }
      }
    } catch (_) {
      // Keep the original user data if full fetch fails.
    }
  }

  /// [_visibleTabs] の件数が現行 TabController と食い違ったら作り直す。
  /// 初期の widget.user に show_media が無く、_fetchFullUser 後に判明して
  /// メディアタブが増減するケースに対応する（#732）。
  void _syncTabController() {
    final desired = _visibleTabs.length;
    if (_tabController.length == desired) return;
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    _tabController = TabController(length: desired, vsync: this);
    _tabController.addListener(_onTabChanged);
    if (mounted) setState(() {});
  }

  Future<List<Post>> _fetchUserPosts(
    BackendAdapter adapter, {
    String? maxId,
    bool? onlyMedia,
    bool? excludeReplies,
  }) async {
    // Use dynamic dispatch to call getUserPosts on the concrete adapter.
    // Both MastodonAdapter and MisskeyAdapter define this method.
    final posts =
        await (adapter as dynamic).getUserPosts(
              widget.user.id,
              maxId: maxId,
              onlyMedia: onlyMedia,
              excludeReplies: excludeReplies,
            )
            as List<Post>;
    return ref.read(isCatEnricherProvider).enrichPosts(posts);
  }

  /// メディアタブで返信の添付を除外すべきか (#809)。所有者が Mastodon 4.6 の
  /// `show_media_replies=false` を設定している場合のみ true。未対応サーバー
  /// (null) や true のときは従来どおり返信も含める。
  bool get _excludeMediaReplies => _user.showMediaReplies == false;

  @override
  Widget build(BuildContext context) {
    _syncOwnDecorations();
    return FilterScope(
      filterContext: FilterContext.account,
      child: Builder(builder: _buildFiltered),
    );
  }

  /// 自分のデコが変わったら、ヘッダーのアイコンへ映す (#1431)。
  ///
  /// デコの画面は保存の応答をアカウントへ書き戻すが、ここが描いているのは
  /// 手元の [_user] なので、戻っても古いアイコンのまま残る。
  ///
  /// ⚠ 画面の戻り値では受けない。プロフィール編集の中から開いた回と、保存の応答が
  /// 閉じた後に届いた回を取りこぼす。
  /// ⚠ アカウントの値を常に優先するのではなく、**変わったときだけ**移す。手元の
  /// [_user] は開くたびに引き直しているので、ふだんはこちらのほうが新しい。
  void _syncOwnDecorations() {
    ref.listen(currentAccountProvider.select((a) => a?.user), (prev, next) {
      if (prev == null || next == null) return;
      if (prev.id != next.id || next.id != widget.user.id) return;
      if (hasSameDecorations(prev, next)) return;
      setState(() => _user = next);
    });
  }

  Widget _buildFiltered(BuildContext context) {
    final user = _user;
    final colorScheme = Theme.of(context).colorScheme;
    final bannerUrl = user.bannerUrl;

    return Scaffold(
      body: BottomSafeArea(
        child: CustomScrollView(
          controller: _scrollController,
          slivers: [
            // ヘッダーが無いときは、何も見せない高さ 200 の帯を出さない (#1362)。
            // 単独で開いたときは戻るボタンのツールバーだけ、デッキのカラムの
            // 中（戻るボタンも出していない）では帯ごと出さない。
            if (bannerUrl != null)
              SliverAppBar(
                expandedHeight: 200,
                pinned: true,
                backgroundColor: colorScheme.inversePrimary,
                automaticallyImplyLeading: !widget.embedded,
                leading: widget.embedded
                    ? null
                    : Padding(
                        padding: const EdgeInsets.all(8),
                        child: CircleAvatar(
                          backgroundColor: Colors.black38,
                          child: IconButton(
                            icon: const Icon(
                              Icons.arrow_back,
                              color: Colors.white,
                            ),
                            tooltip: MaterialLocalizations.of(
                              context,
                            ).backButtonTooltip,
                            onPressed: () => Navigator.of(context).pop(),
                          ),
                        ),
                      ),
                flexibleSpace: FlexibleSpaceBar(
                  background: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    // ヘッダー画像をタップで全画面表示。alt を説明に載せる (#733)。
                    onTap: () =>
                        _openImageViewer(bannerUrl, user.bannerDescription),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Image.network(
                          bannerUrl,
                          fit: BoxFit.cover,
                          semanticLabel: user.bannerDescription,
                        ),
                        Container(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                Colors.transparent,
                                Colors.black.withValues(alpha: 0.5),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else if (!widget.embedded)
              SliverAppBar(
                pinned: true,
                backgroundColor: colorScheme.inversePrimary,
              ),
            SliverToBoxAdapter(child: _buildProfileHeader(context, user)),
            SliverPersistentHeader(
              pinned: true,
              delegate: _TabBarDelegate(
                TabBar(
                  controller: _tabController,
                  tabs: _visibleTabs
                      .map((t) => Tab(text: _tabLabels[t]))
                      .toList(),
                ),
                colorScheme.surface,
              ),
            ),
            ..._buildTabContent(colorScheme),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildTabContent(ColorScheme colorScheme) {
    final tabs = _visibleTabs;
    if (_tabController.index >= tabs.length) {
      return [const SliverFillRemaining(child: SizedBox.shrink())];
    }
    switch (tabs[_tabController.index]) {
      case _ProfileTab.posts:
        return _buildPostsTab(colorScheme);
      case _ProfileTab.media:
        return _buildMediaTab();
      case _ProfileTab.gallery:
        return _buildGalleryTab();
      case _ProfileTab.pages:
        return _buildPagesTab();
      case _ProfileTab.clips:
        return _buildClipsTab();
    }
  }

  /// プロフィールの適用先で hide の投稿は出さない（#1289 のリリース前レビュー）。
  ///
  /// ⚠ 落とすのは描くときだけ。続き読みの起点は取得した末尾（`_posts.last`）の
  /// ままにする —— 取得の時点で落とすと、全部伏せたページで起点が動かず
  /// 止まる（#1292 と同じ）。
  List<Post> _visible(List<Post> posts) => [
    for (final p in posts)
      if (!p.isHiddenIn(FilterContext.account)) p,
  ];

  List<Widget> _buildPostsTab(ColorScheme colorScheme) {
    final pinnedPosts = _visible(_pinnedPosts);
    final posts = _visible(_posts);
    return [
      // プロフィールで紹介しているハッシュタグ (#1075)。⚠ WebUI では固定投稿と
      // 同じ「注目」タブに並ぶので、show_featured == false（#732）なら一緒に
      // 隠す。本人が非表示にしたものを出さない（#1076 と同じ型）。
      if (_featuredTags.isNotEmpty && _user.showFeatured != false)
        SliverToBoxAdapter(
          child: FeaturedTagsSection(
            tags: _featuredTags,
            onTap: (tag) => showHashtagActionMenu(context, tag.name),
            onEdit: _isOwnProfile ? _editFeaturedTags : null,
          ),
        ),
      // show_featured == false のとき固定投稿（フィーチャー）を隠す（#732）。
      if (pinnedPosts.isNotEmpty && _user.showFeatured != false) ...[
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Row(
              children: [
                Icon(
                  Icons.push_pin,
                  size: 14,
                  color: colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                Text(
                  'ピン留め',
                  style: TextStyle(
                    fontSize: 12,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
        SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, index) => Column(
              children: [
                PostTile(
                  post: pinnedPosts[index],
                  onPostUpdated: _onPostUpdated,
                ),
                const Divider(height: 1),
              ],
            ),
            childCount: pinnedPosts.length,
          ),
        ),
        const SliverToBoxAdapter(child: Divider(height: 8, thickness: 4)),
      ],
      if (_loadingPosts)
        const SliverFillRemaining(
          child: Center(child: CircularProgressIndicator()),
        )
      else
        SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, index) {
              if (index >= posts.length) {
                if (!_loadingMore) {
                  return TimelineOlderPrompt(
                    isLoading: false,
                    onLoadOlder: _loadMorePosts,
                  );
                }
                return const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              return Column(
                children: [
                  PostTile(post: posts[index], onPostUpdated: _onPostUpdated),
                  const Divider(height: 1),
                ],
              );
            },
            childCount: posts.length + (_loadingMore || _postsStalled ? 1 : 0),
          ),
        ),
    ];
  }

  List<Widget> _buildMediaTab() {
    if (_loadingMediaPosts) {
      return [
        const SliverFillRemaining(
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    final mediaPosts = _visible(_mediaPosts);
    if (mediaPosts.isEmpty && !_mediaStalled && !_loadingMoreMedia) {
      return [
        const SliverFillRemaining(
          child: Center(child: Text('メディア付きの投稿はありません')),
        ),
      ];
    }
    return [
      SliverList(
        delegate: SliverChildBuilderDelegate(
          (context, index) {
            if (index >= mediaPosts.length) {
              // 読んだページが全部 hide だったときの入口（[_postsStalled] と同じ）。
              if (!_loadingMoreMedia) {
                return TimelineOlderPrompt(
                  isLoading: false,
                  onLoadOlder: _loadMoreMediaPosts,
                );
              }
              return const Padding(
                padding: EdgeInsets.all(16),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            return Column(
              children: [
                PostTile(
                  post: mediaPosts[index],
                  onPostUpdated: _onPostUpdated,
                ),
                const Divider(height: 1),
              ],
            );
          },
          childCount:
              mediaPosts.length + (_loadingMoreMedia || _mediaStalled ? 1 : 0),
        ),
      ),
    ];
  }

  List<Widget> _buildGalleryTab() {
    if (_loadingGallery) {
      return [
        const SliverFillRemaining(
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    if (_galleryPosts.isEmpty && _galleryError != null) {
      return _tabError('ギャラリー投稿', _galleryError!, _retryGallery);
    }
    if (_galleryPosts.isEmpty) {
      return [
        const SliverFillRemaining(child: Center(child: Text('ギャラリー投稿はありません'))),
      ];
    }
    final theme = Theme.of(context);
    return [
      SliverPadding(
        padding: const EdgeInsets.all(8),
        sliver: SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, index) {
              if (index >= _galleryPosts.length) {
                if (_galleryMoreFailed) {
                  return _loadMoreRetryRow(() {
                    setState(() => _galleryMoreFailed = false);
                    _loadMoreGalleryPosts();
                  });
                }
                return const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              final post = _galleryPosts[index];
              final thumbnail = post.files.isNotEmpty
                  ? post.files.first.previewUrl ?? post.files.first.url
                  : null;
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Card(
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => openGalleryPost(context, post),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (thumbnail != null)
                          AspectRatio(
                            aspectRatio: 16 / 9,
                            child: post.isSensitive
                                ? Container(
                                    color: theme
                                        .colorScheme
                                        .surfaceContainerHighest,
                                    child: const Center(
                                      child: Icon(Icons.visibility_off),
                                    ),
                                  )
                                : Image.network(
                                    thumbnail,
                                    fit: BoxFit.cover,
                                    errorBuilder: (_, _, _) => Container(
                                      color: theme
                                          .colorScheme
                                          .surfaceContainerHighest,
                                      child: const Center(
                                        child: Icon(Icons.broken_image),
                                      ),
                                    ),
                                  ),
                          ),
                        Padding(
                          padding: const EdgeInsets.all(12),
                          child: Text(
                            post.title,
                            style: theme.textTheme.titleMedium,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
            childCount:
                _galleryPosts.length +
                (_loadingMoreGallery || _galleryMoreFailed ? 1 : 0),
          ),
        ),
      ),
    ];
  }

  List<Widget> _buildPagesTab() {
    if (_loadingPages) {
      return [
        const SliverFillRemaining(
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    if (_pages.isEmpty && _pagesError != null) {
      return _tabError('ページ', _pagesError!, _retryPages);
    }
    if (_pages.isEmpty) {
      return [
        const SliverFillRemaining(child: Center(child: Text('ページはありません'))),
      ];
    }
    return [
      SliverPadding(
        padding: const EdgeInsets.all(8),
        sliver: SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, index) {
              if (index >= _pages.length) {
                if (_pagesMoreFailed) {
                  return _loadMoreRetryRow(() {
                    setState(() => _pagesMoreFailed = false);
                    _loadMorePages();
                  });
                }
                return const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              return PageCard(page: _pages[index]);
            },
            childCount:
                _pages.length + (_loadingMorePages || _pagesMoreFailed ? 1 : 0),
          ),
        ),
      ),
    ];
  }

  /// その人の公開のクリップ (#1377)。開くと既存のクリップの画面。
  ///
  /// ⚠⚠ **開く側のスコープを運ぶ**（`extraWithProviderScope`）。デッキの別アカウントの
  /// カラムから開いても、クリップの id をそのアカウントのサーバーで引く
  /// （クリップのカラム種別は無いので全画面で開く）。
  List<Widget> _buildClipsTab() {
    if (_loadingClips) {
      return [
        const SliverFillRemaining(
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    if (_clips.isEmpty && _clipsError != null) {
      return _tabError('クリップ', _clipsError!, _retryClips);
    }
    if (_clips.isEmpty) {
      return [
        const SliverFillRemaining(child: Center(child: Text('クリップはありません'))),
      ];
    }
    return [
      SliverList(
        delegate: SliverChildBuilderDelegate(
          (context, index) {
            if (index >= _clips.length) {
              if (_clipsMoreFailed) {
                return _loadMoreRetryRow(() {
                  setState(() => _clipsMoreFailed = false);
                  _loadMoreClips();
                });
              }
              return const Padding(
                padding: EdgeInsets.all(16),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final clip = _clips[index];
            final description = clip.description;
            return ListTile(
              key: ValueKey('profile-clip-${clip.id}'),
              leading: const Icon(Icons.content_paste),
              title: Text(clip.name),
              subtitle: description == null || description.isEmpty
                  ? null
                  : Text(
                      description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
              onTap: () => context.push(
                '/clip/${clip.id}',
                extra: extraWithProviderScope(context, {'clip': clip}),
              ),
            );
          },
          childCount:
              _clips.length + (_loadingMoreClips || _clipsMoreFailed ? 1 : 0),
        ),
      ),
    ];
  }

  /// ミュート中の相手には「ミュート中」バッジをプロフィール本体にも出す。
  /// 期限付きミュート（Mastodon 4.6, #734）は「〇〇まで」を併記する。
  /// 自分のプロフィール・関係性未ロード・非ミュートでは何も出さない。
  /// ブロック中はプロフィール画面へ到達しないため対象外。
  List<Widget> _buildMuteBadge(ThemeData theme) {
    final rel = _relationship;
    if (_isOwnProfile || rel == null || !rel.muting) return const [];
    final label = rel.mutingExpiresAt != null
        ? 'ミュート中（${formatAbsoluteTime(rel.mutingExpiresAt!)}まで）'
        : 'ミュート中';
    return [
      const SizedBox(height: 12),
      Align(
        alignment: Alignment.centerLeft,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: theme.colorScheme.secondaryContainer,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.volume_off,
                size: 16,
                color: theme.colorScheme.onSecondaryContainer,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSecondaryContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    ];
  }

  /// 「そのアカウントは通常の状態ではない」ことを示すバッジ列 (#1055)。
  ///
  /// 引っ越し済み・凍結・サイレンス・削除済みを**同じ表示ルール**で束ねる。
  /// フォローしているのに投稿が来ない相手が、何も無かったかのように普通の
  /// プロフィールとして出るのを防ぐのが目的。
  ///
  /// ⚠ **タイムラインのアカウント表示には印を出さない。**引っ越し済みの人の
  /// 過去の投稿は普通に流れてくるので、全部に印が付くと煩い（Issue の「出しすぎ
  /// ない」）。気付く必要があるのはプロフィールを開いたときで足りる。
  List<Widget> _buildAccountStateBadges(ThemeData theme, User user) {
    final moved = user.movedTo;
    return [
      if (moved != null)
        () {
          // 行き先が分かる粒度はサーバーによって違う。Mastodon は入れ子の
          // Account が来るので handle / url が分かるが、**Misskey は
          // ローカル DB のユーザー ID しか来ない**（#1117 レビューで判明）。
          //
          // ⚠⚠ **開けないものをタップ可能に見せない。**以前は ID を `url` に
          // 入れていたため、Misskey では生の ID がラベルに出たうえ、タップしても
          // 「リンクを開けませんでした」になっていた。
          //
          // ⚠ Misskey は `users/show` で解決できたら、その `@user@host` を出して
          // プロフィールへ飛べるようにする (#1144・[_resolveMovedTo])。
          final resolved = _movedDestination;
          if (resolved != null && moved.userId == resolved.id) {
            return _stateBadge(
              theme,
              icon: Icons.move_down,
              label: 'このアカウントは引っ越しました → @${userAcct(resolved)}',
              onTap: () => openProfile(context, resolved),
            );
          }
          final destination = moved.handle ?? moved.url;
          return _stateBadge(
            theme,
            icon: Icons.move_down,
            label: destination == null
                ? 'このアカウントは引っ越しました'
                : 'このアカウントは引っ越しました → $destination',
            onTap: moved.url == null
                ? null
                : () => openFediverseLink(context, ref, moved.url!),
          );
        }(),
      if (user.suspended)
        _stateBadge(
          theme,
          icon: Icons.block,
          label: 'このアカウントは凍結されています',
          emphasized: true,
        ),
      // ⚠ 「サイレンス」と言い切らない (#1144)。Misskey の `isSilenced` は
      // モデレーションのサイレンスではなく「公開投稿できないロール」で、新規
      // アカウントの制限ロール等でも立つ。Mastodon の制限（公開 TL に出ない）にも
      // 当てはまる言い方にする。
      if (user.silenced)
        _stateBadge(
          theme,
          icon: Icons.visibility_off,
          label: 'このアカウントは公開範囲が制限されています',
        ),
      // ⚠ `user.deleted` のバッジは出さない (#1144)。Misskey は `isDeleted` を
      // **自分自身にしか返さず**、削除済みのアカウントは自分のプロフィールを
      // 見られないので、出る場面が無い（実質デッドコードだった）。
    ];
  }

  /// [_buildAccountStateBadges] の 1 行。ミュートバッジと同じ見た目に揃える。
  ///
  /// [emphasized] は取り返しのつかない状態（凍結・削除済み）にだけ使い、
  /// error 系の色で出す。[onTap] があれば押せる（引っ越し先へ遷移）。
  Widget _stateBadge(
    ThemeData theme, {
    required IconData icon,
    required String label,
    bool emphasized = false,
    VoidCallback? onTap,
  }) {
    final background = emphasized
        ? theme.colorScheme.errorContainer
        : theme.colorScheme.secondaryContainer;
    final foreground = emphasized
        ? theme.colorScheme.onErrorContainer
        : theme.colorScheme.onSecondaryContainer;
    final content = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 16, color: foreground),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: foreground,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Align(
        alignment: Alignment.centerLeft,
        child: onTap == null
            ? content
            : InkWell(
                onTap: onTap,
                borderRadius: BorderRadius.circular(8),
                child: content,
              ),
      ),
    );
  }

  Widget _buildProfileHeader(BuildContext context, User user) {
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              GestureDetector(
                onTap: user.avatarUrl != null
                    ? () => _openImageViewer(
                        user.avatarUrl!,
                        user.avatarDescription,
                      )
                    : null,
                child: UserAvatar(user: user, size: 72, borderRadius: 8),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: EmojiText(
                            user.displayName ?? user.username,
                            emojis: user.emojis,
                            fallbackHost: user.host,
                            style: theme.textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (user.isBot) ...[
                          const SizedBox(width: 6),
                          Tooltip(
                            message: 'Bot',
                            child: Icon(
                              Icons.smart_toy,
                              size: 18,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                        if (user.isGroup) ...[
                          const SizedBox(width: 6),
                          Tooltip(
                            message: 'コミュニティ',
                            child: Icon(
                              Icons.groups,
                              size: 18,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                        // サポーターバッジは下のロール Chip 列に移動 (#605)。
                        // 名前横の素アイコンだけでは意味が伝わりにくく、ロール
                        // と並列に Chip 化することで「サポーター」のラベル付き
                        // で示し可読性を上げる。capsicum アイコンは Chip の
                        // avatar に残してブランド一貫性を保つ。
                      ],
                    ),
                    Text(
                      '@${userAcct(user)}',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (user.host != null) _buildServerInfo(user.host!, theme),
                  ],
                ),
              ),
            ],
          ),
          ..._buildAccountStateBadges(theme, user),
          ..._buildMuteBadge(theme),
          if (user.description != null && user.description!.isNotEmpty) ...[
            const SizedBox(height: 12),
            _buildBio(user, theme),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              _statItem(context, ref.watch(postLabelProvider), user.postCount),
              // hide_collections == true のときフォロー/フォロワーの
              // カウント・導線を隠す（Mastodon 4.6、#732）。
              if (user.hideCollections != true) ...[
                const SizedBox(width: 24),
                GestureDetector(
                  onTap: () => openUserList(
                    context,
                    ref,
                    UserListTab(UserListKind.following, user.id),
                  ),
                  child: _statItem(
                    context,
                    'フォロー',
                    user.followingCount,
                    // ⚠ Akkoma は本人には本当の数を返すので、本人の 0 は本当の 0（#1461）。
                    hidden: !_isOwnProfile && user.followingCountHidden,
                  ),
                ),
                const SizedBox(width: 24),
                GestureDetector(
                  onTap: () => openUserList(
                    context,
                    ref,
                    UserListTab(UserListKind.followers, user.id),
                  ),
                  child: _statItem(
                    context,
                    'フォロワー',
                    user.followersCount,
                    hidden: !_isOwnProfile && user.followersCountHidden,
                  ),
                ),
              ],
            ],
          ),
          ..._buildProfileActionRow(context, user),
          if (user.createdAt != null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Icon(
                  Icons.calendar_month,
                  size: 16,
                  color: theme.colorScheme.outline,
                ),
                const SizedBox(width: 4),
                Text(
                  '${user.createdAt!.year}年${user.createdAt!.month}月${user.createdAt!.day}日から利用',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.outline,
                  ),
                ),
              ],
            ),
          ],
          // サポーターバッジ (#428 B-3 / #605) は装飾のみ・自分のみ可視で、
          // ロール chip 列と統合表示する。状態は SupporterStatus 抽象層
          // (isSupporterProvider) からのみ取得し、他者プロフィールには出さない。
          () {
            final showSupporterChip =
                _isOwnProfile && ref.watch(isSupporterProvider);
            if (user.roles.isEmpty && !showSupporterChip) {
              return const SizedBox.shrink();
            }
            return Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  ...user.roles.map((role) {
                    Color? roleColor;
                    if (role.color != null &&
                        role.color!.startsWith('#') &&
                        role.color!.length >= 7) {
                      try {
                        roleColor = Color(
                          0xFF000000 |
                              int.parse(role.color!.substring(1, 7), radix: 16),
                        );
                      } catch (_) {}
                    }
                    // ラベルと境界線で同じ色を使う。サーバー指定色が無いロールは
                    // サポーター chip と同じ primary にフォールバックし、境界線が
                    // 見えなくなる (side: null) のを防ぐ (#605)。
                    final chipColor = roleColor ?? theme.colorScheme.primary;
                    Widget? avatar;
                    if (role.iconUrl != null) {
                      avatar = Image.network(
                        role.iconUrl!,
                        width: 16,
                        height: 16,
                        errorBuilder: (_, _, _) => const SizedBox.shrink(),
                      );
                    } else if (role.isAdmin) {
                      final sabacanUrl = ref
                          .watch(sabacanUrlProvider)
                          .valueOrNull;
                      avatar = sabacanUrl != null
                          ? Image.network(
                              sabacanUrl,
                              width: 16,
                              height: 16,
                              errorBuilder: (_, _, _) =>
                                  const Icon(Icons.shield, size: 16),
                            )
                          : const Icon(Icons.shield, size: 16);
                    }
                    return Chip(
                      avatar: avatar,
                      label: Text(
                        role.name,
                        style: TextStyle(fontSize: 12, color: chipColor),
                      ),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      visualDensity: VisualDensity.compact,
                      side: BorderSide(color: chipColor.withValues(alpha: 0.5)),
                    );
                  }),
                  if (showSupporterChip)
                    Chip(
                      avatar: Image.asset(
                        AppConstants.supporterIconAsset,
                        width: 16,
                        height: 16,
                      ),
                      label: Text(
                        'サポーター',
                        style: TextStyle(
                          fontSize: 12,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      visualDensity: VisualDensity.compact,
                      side: BorderSide(
                        color: theme.colorScheme.primary.withValues(alpha: 0.5),
                      ),
                    ),
                ],
              ),
            );
          }(),
          if (user.fields.isNotEmpty) ...[
            const SizedBox(height: 12),
            for (final (index, field) in user.fields.indexed)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 100,
                      child: Row(
                        children: [
                          Flexible(
                            child: Text(
                              field.name,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                          if (field.verifiedAt != null) ...[
                            const SizedBox(width: 4),
                            Icon(
                              Icons.check_circle,
                              size: 14,
                              color: Colors.green.shade600,
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _buildFieldValue(index, field, user, theme),
                    ),
                  ],
                ),
              ),
          ],
          const Divider(height: 24),
        ],
      ),
    );
  }

  /// プロフィール画面のアクションボタンを Wrap で横並びに配置する。
  /// 自他・能力・関係性で表示するボタンを切り替える:
  /// - 実績 (AchievementSupport がある adapter・同じサーバーの人だけ)
  /// - プロフィールを編集 (自分)
  /// - メッセージを送る (相手・chat 可能)
  /// - フォロー / フォロー解除 (相手・関係性ロード済み)
  /// - PopupMenu (相手・関係性ロード済み: URL コピー / ミュート / ブロック)
  ///
  /// 1 件もない場合は空リストを返し、呼び出し側の SizedBox も挿入されない。
  List<Widget> _buildProfileActionRow(BuildContext context, User user) {
    final adapter = ref.read(currentAdapterProvider);
    final account = ref.read(currentAccountProvider);
    final actions = <Widget>[];

    // 実績は連合しないので、他のサーバーの人（Mastodon・他の Misskey とも）は
    // 必ず空になる。同じサーバーの人と自分にだけ出す (#1363)。
    if (showsAchievementsButton(
      adapter: adapter,
      user: user,
      accountHost: account?.key.host,
    )) {
      actions.add(
        OutlinedButton.icon(
          onPressed: () => openAchievements(
            context,
            userId: user.id,
            displayName: user.displayName ?? user.username,
          ),
          icon: const Icon(Icons.emoji_events, size: 16),
          label: const Text('実績'),
        ),
      );
    }

    if (_isOwnProfile) {
      actions.add(
        OutlinedButton.icon(
          onPressed: () async {
            // ⚠ 編集フォームはカラムにしない（投稿フォームと同じ）。開く側の
            // アカウントのスコープを運ぶ (#1150)。運ばないと、別アカウントの
            // カラムにある自分のプロフィールから、現在のアカウントを編集する。
            final updatedUser = await context.push<User>(
              '/profile/edit',
              extra: extraWithProviderScope(context),
            );
            if (updatedUser != null && mounted) {
              setState(() => _user = updatedUser);
            }
          },
          icon: const Icon(Icons.edit, size: 16),
          label: const Text('プロフィールを編集'),
        ),
      );
      actions.add(_buildOwnProfileMenu());
    } else {
      if (_canStartChatWith(user)) {
        actions.add(
          OutlinedButton.icon(
            onPressed: () => openChatWithUser(context, user),
            icon: const Icon(Icons.chat_bubble_outline, size: 16),
            label: const Text('メッセージを送る'),
          ),
        );
      }
      if (_relationship != null) {
        actions.addAll(_buildRelationshipButtons(context));
      }
    }

    if (actions.isEmpty) return const [];
    return [
      const SizedBox(height: 12),
      Wrap(spacing: 8, runSpacing: 4, children: actions),
    ];
  }

  /// サーバーごと遮れる相手なら、そのホスト (#1455)。自分のサーバーの人は null。
  String? get _blockableHost {
    final host = widget.user.host?.toLowerCase();
    final own = ref.read(currentAccountProvider)?.key.host.toLowerCase();
    return host == null || host.isEmpty || host == own ? null : host;
  }

  /// 他人のプロフィールでフォロー / メニューボタンを返す。
  /// Wrap 内に並べる前提で、以前の Row(Expanded(...)) ではなく content-sized
  /// なボタンを返す。
  List<Widget> _buildRelationshipButtons(BuildContext context) {
    final rel = _relationship!;
    final adapter = ref.read(currentAdapterProvider)! as FollowSupport;
    final boostLabel = ref.read(reblogLabelProvider);
    final messenger = ScaffoldMessenger.of(context);
    final followState = followButtonStateOf(rel);
    // 自分のサーバーのお知らせボットは、フォローを外させない・ブロックさせない
    // (#1402)。⚠ フォローしていないときは「フォロー」を押せるようにする。
    final isInfoBot = _isOwnInfoBot;
    final lockFollow = isInfoBot && followState == FollowButtonState.unfollow;
    final followButton = FilledButton.icon(
      key: const ValueKey('profile-follow-button'),
      onPressed: _relationshipLoading || lockFollow
          ? null
          : () => _performAction(
              () => switch (followButtonStateOf(rel)) {
                FollowButtonState.unfollow => adapter.unfollowUser(
                  widget.user.id,
                ),
                FollowButtonState.requested => adapter.cancelFollowRequest(
                  widget.user.id,
                ),
                FollowButtonState.follow => adapter.followUser(widget.user.id),
              },
            ),
      icon: Icon(lockFollow ? Icons.lock_outline : followState.icon),
      label: Text(lockFollow ? 'フォロー中' : followState.label),
      style: followState != FollowButtonState.follow
          ? FilledButton.styleFrom(
              backgroundColor: Theme.of(
                context,
              ).colorScheme.surfaceContainerHighest,
              foregroundColor: Theme.of(context).colorScheme.onSurface,
            )
          : null,
    );
    final followTooltip = lockFollow ? _infoBotLockReason : followState.tooltip;
    return [
      if (followTooltip != null)
        Tooltip(
          message: followTooltip,
          // ⚠ 押せないボタン (#1402) は、軽く押しただけで理由を出す。長押しの
          // ままだと、スマホでは押せない理由に辿り着けない。
          triggerMode: lockFollow ? TooltipTriggerMode.tap : null,
          child: followButton,
        )
      else
        followButton,
      PopupMenuButton<String>(
        onSelected: (value) async {
          // 表示中の TL のハンドルを await の前に取る (#887)。ハッシュタグ / リスト
          // タブから開いたときは本線 TL が購読されておらず、`timelineProvider` を
          // 直に read すると誰も見ていない provider を起こしたうえに、目の前の
          // 一覧からは相手の投稿が消えない。
          final timelines = readVisibleTimelines(ref);
          switch (value) {
            case 'copy_url':
              _copyUrl(context);
            case 'copy_acct':
              _copyAcct(context);
            case 'mention_compose':
              context.push(
                '/compose',
                extra: extraWithProviderScope(context, {
                  'initialText': '@${userAcct(widget.user)} ',
                }),
              );
            case 'mute':
              final ok = await _performAction(
                () => adapter.muteUser(widget.user.id),
              );
              if (ok) {
                timelines.removePostsByUser(widget.user.id);
              }
            case 'mute_duration':
              final ok = await _showMuteDurationPicker(adapter);
              if (ok) {
                timelines.removePostsByUser(widget.user.id);
              }
            case 'unmute':
              _performAction(() => adapter.unmuteUser(widget.user.id));
            case 'toggle_reposts':
              // ブースト / リノートだけを出さない (#1245)。⚠ 相手自身の投稿は
              // 残るので、TL から相手の投稿を消す処理（ミュート側）は通さない。
              // 既に載っているブーストは、次に読み直すまで残る。
              final show = !rel.showingReposts;
              final ok = await _performAction(
                () => (adapter as RepostMuteSupport).setShowReposts(
                  widget.user.id,
                  show: show,
                ),
              );
              if (ok && mounted) {
                messenger.showSnackBar(
                  SnackBar(
                    content: Text(
                      show ? '$boostLabelを表示します' : '$boostLabelを表示しないようにしました',
                    ),
                  ),
                );
              }
            case 'toggle_replies':
              // フォロー中の相手の返信を TL に流すか (#1211)。Misskey の
              // フォローごとの設定。
              final show = !(rel.showingReplies ?? false);
              final ok = await _performAction(
                () => (adapter as FollowRepliesSupport).setShowReplies(
                  widget.user.id,
                  show: show,
                ),
              );
              if (ok && mounted) {
                messenger.showSnackBar(
                  SnackBar(
                    content: Text(
                      show
                          ? 'この人の返信をタイムラインに表示します'
                          : 'この人の返信をタイムラインに表示しないようにしました',
                    ),
                  ),
                );
              }
            case 'block':
              await _confirmAndBlock(adapter);
            case 'unblock':
              _performAction(() => adapter.unblockUser(widget.user.id));
            case 'block_server':
              final account = ref.read(currentAccountProvider);
              final host = _blockableHost;
              if (account == null || host == null) return;
              final blocked = await showBlockServerDialog(
                context,
                account: account,
                support: account.adapter as ServerBlockSupport,
                host: host,
              );
              if (blocked == null) return;
              timelines.removePostsByUser(widget.user.id);
              final verb = serverBlockVerb(
                (account.adapter as ServerBlockSupport).serverBlockKind,
              );
              messenger.showSnackBar(
                SnackBar(content: Text('$blocked を$verbしました')),
              );
              // フォロー関係が外れているので、ボタンの表示を合わせる。
              if (mounted) await _loadRelationship();
            case 'report':
              await _confirmAndReportUser();
            case 'view_collections':
              _openCollections(CollectionsMode.list);
            case 'view_in_collections':
              _openCollections(CollectionsMode.included);
          }
        },
        itemBuilder: (_) => [
          const PopupMenuItem(
            value: 'mention_compose',
            child: Text('メンションして投稿'),
          ),
          const PopupMenuItem(value: 'copy_acct', child: Text('ユーザー名をコピー')),
          if (widget.user.url != null)
            const PopupMenuItem(value: 'copy_url', child: Text('URL をコピー')),
          if (rel.muting)
            PopupMenuItem(
              value: 'unmute',
              child: Text(
                rel.mutingExpiresAt != null
                    ? 'ミュート解除（${formatAbsoluteTime(rel.mutingExpiresAt!)}まで）'
                    : 'ミュート解除',
              ),
            )
          else ...[
            const PopupMenuItem(value: 'mute', child: Text('ミュート')),
            const PopupMenuItem(
              value: 'mute_duration',
              child: Text('期間を指定してミュート'),
            ),
          ],
          // ブースト / リノートだけを出さない (#1245)。ミュートより軽い道具なので
          // ミュートの隣に置く。⚠ Mastodon はフォローの属性なので、フォロー中の
          // 相手にだけ出す（[RepostMuteSupport.repostMuteRequiresFollow]）。
          if (adapter case final RepostMuteSupport reposts
              when rel.following || !reposts.repostMuteRequiresFollow)
            PopupMenuItem(
              value: 'toggle_reposts',
              child: Text(
                rel.showingReposts ? '$boostLabelを表示しない' : '$boostLabelを表示する',
              ),
            ),
          // フォロー中の相手の返信を TL に流すか (#1211)。⚠ いまの値が読めた
          // とき（＝フォロー中）にだけ出す。読めないまま出すと、押すと逆向きに
          // 倒れる項目になる。
          if (adapter is FollowRepliesSupport &&
              rel.following &&
              rel.showingReplies != null)
            PopupMenuItem(
              value: 'toggle_replies',
              child: Text(
                rel.showingReplies! ? '返信をタイムラインに表示しない' : '返信をタイムラインに表示する',
              ),
            ),
          if (rel.blocking)
            const PopupMenuItem(value: 'unblock', child: Text('ブロック解除'))
          // お知らせボットはブロックさせない (#1402)。ブロックするとフォローが
          // 外れる。⚠ すでにブロックしているなら解除は出す（上の分岐）。
          else if (!isInfoBot)
            const PopupMenuItem(value: 'block', child: Text('ブロック')),
          // サーバーごと遮る (#1455)。ほかのサーバーの人にだけ出す。
          if (adapter case final ServerBlockSupport servers
              when _blockableHost != null)
            PopupMenuItem(
              value: 'block_server',
              child: Text(
                '$_blockableHost を${serverBlockVerb(servers.serverBlockKind)}',
              ),
            ),
          // 通報はミュート / ブロックと同じ「相手への対処」なので隣に置く。
          // 投稿の長押しメニューにしか無く、プロフィールから辿れなかった (#998)。
          if (ref.read(currentAdapterProvider) is ReportSupport)
            const PopupMenuItem(value: 'report', child: Text('通報')),
          if (_supportsCollections) ...[
            const PopupMenuItem(
              value: 'view_collections',
              child: Text('コレクション'),
            ),
            const PopupMenuItem(
              value: 'view_in_collections',
              child: Text('載っているコレクション'),
            ),
          ],
        ],
      ),
    ];
  }

  /// 自分のプロフィールにも出す軽量メニュー。メンション / ミュート / ブロックは
  /// 自分には無意味なため、コピー系と自分のアカウントの設定（デコ等）だけを並べる。
  /// コピー処理は [_buildRelationshipButtons] の PopupMenu と [_copyAcct] /
  /// [_copyUrl] を共有する。
  Widget _buildOwnProfileMenu() {
    return PopupMenuButton<String>(
      onSelected: (value) {
        switch (value) {
          case 'copy_acct':
            _copyAcct(context);
          case 'copy_url':
            _copyUrl(context);
          case 'my_collections':
            _openCollections(CollectionsMode.own);
          case 'in_collections':
            _openCollections(CollectionsMode.included);
          case 'featured_tags':
            _editFeaturedTags();
          case 'decorations':
            // ⚠ 開いた側（デッキのカラム）のアカウントのスコープを運ぶ (#1150)。
            context.push(
              '/profile/decorations',
              extra: extraWithProviderScope(context),
            );
        }
      },
      itemBuilder: (_) => [
        const PopupMenuItem(value: 'copy_acct', child: Text('ユーザー名をコピー')),
        if (widget.user.url != null)
          const PopupMenuItem(value: 'copy_url', child: Text('URL をコピー')),
        // ⚠ 掲載タグが 0 件だと見出しの編集ボタンも出ないので、最初の 1 件を
        // 足す入口はここになる (#1075)。
        if (ref.read(currentAdapterProvider) is FeaturedTagSupport)
          const PopupMenuItem(
            value: 'featured_tags',
            child: Text('紹介するハッシュタグを編集'),
          ),
        // プロフィール編集の中にも入口があるが、手数が多い (#1431)。
        if (ref.read(currentAdapterProvider) is AvatarDecorationSupport)
          const PopupMenuItem(value: 'decorations', child: Text('デコる')),
        if (_supportsCollections) ...[
          const PopupMenuItem(
            value: 'my_collections',
            child: Text('自分のコレクション'),
          ),
          const PopupMenuItem(
            value: 'in_collections',
            child: Text('載っているコレクション'),
          ),
        ],
      ],
    );
  }

  /// Mastodon 4.6 Collections（#722 / #742）の操作を出せるか。
  ///
  /// アダプタ型（CollectionsSupport＝Mastodon）は `CollectionsSupport` を一律
  /// mixin しているため全 Mastodon で true になる。だが Collections API は
  /// Mastodon 4.6.0 追加で、4.5 以前ではメニューを出しても 404 になる（#810）。
  /// そこで**サーバー版が 4.6 以上**であることも要求する。版が未取得（null）の
  /// ときは安全側に倒して出さない（版はログイン / セッション復元時に nodeinfo で
  /// 再取得されるため、恒久的に消えるわけではない）。
  bool get _supportsCollections {
    if (ref.read(currentAdapterProvider) is! CollectionsSupport) return false;
    final account = ref.read(currentAccountProvider);
    if (account == null) return false;
    return ServerVersionChecker.supportsCollections(
      softwareName: knownSoftwareName(account.key.host),
      version: account.softwareVersion,
    );
  }

  /// アバター/ヘッダー画像をメディアビューアで全画面表示する。alt テキスト
  /// （avatar_description / header_description、#733）を説明キャプションに載せる。
  void _openImageViewer(String url, String? description) {
    context.push(
      '/media',
      extra: extraWithProviderScope(context, {
        'attachments': [
          Attachment(
            id: 'profile-image',
            type: AttachmentType.image,
            url: url,
            description: description,
          ),
        ],
        'initialIndex': 0,
      }),
    );
  }

  void _openCollections(CollectionsMode mode) =>
      openCollections(context, ref, accountId: widget.user.id, mode: mode);

  void _copyAcct(BuildContext context) {
    Clipboard.setData(ClipboardData(text: '@${userAcct(widget.user)}'));
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('ユーザー名をコピーしました')));
    }
  }

  void _copyUrl(BuildContext context) {
    if (widget.user.url == null) return;
    Clipboard.setData(ClipboardData(text: widget.user.url!));
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('URL をコピーしました')));
    }
  }

  Future<bool> _showMuteDurationPicker(FollowSupport adapter) async {
    final durations = <(String, Duration)>[
      ('30分', const Duration(minutes: 30)),
      ('1時間', const Duration(hours: 1)),
      ('6時間', const Duration(hours: 6)),
      ('1日', const Duration(days: 1)),
      ('3日', const Duration(days: 3)),
      ('7日', const Duration(days: 7)),
    ];
    final selected = await showModalBottomSheet<Duration>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'ミュート期間',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            ...durations.map(
              (entry) => ListTile(
                title: Text(entry.$1),
                onTap: () => Navigator.pop(context, entry.$2),
              ),
            ),
          ],
        ),
      ),
    );
    if (selected != null && mounted) {
      return _performAction(
        () => adapter.muteUser(widget.user.id, duration: selected),
      );
    }
    return false;
  }

  Future<void> _confirmAndBlock(FollowSupport adapter) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('ブロック'),
        content: Text('@${userAcct(widget.user)} をブロックしますか？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('キャンセル'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('ブロック'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      // 表示中の TL のハンドルを await の前に取る (#887)。理由はメニューの
      // `onSelected` 側のコメントを参照。
      final timelines = readVisibleTimelines(ref);
      final success = await _performAction(
        () => adapter.blockUser(widget.user.id),
      );
      if (!success || !mounted) return;
      timelines.removePostsByUser(widget.user.id);
      await _showReportToDeveloperDialog();
    }
  }

  /// プロフィールからのユーザー通報 (#998)。投稿の長押しメニューにある通報と
  /// 同型だが、投稿を特定せずアカウントに対して送る。
  ///
  /// `_performAction` を通さないのは、通報が関係性 (follow / mute / block) を
  /// 変えず `_loadRelationship` の往復が無駄なのと、成功を伝えるトーストが
  /// 要るため。
  Future<void> _confirmAndReportUser() async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! ReportSupport) return;
    // await をまたいで context を触らないよう、messenger は先に取る。
    final messenger = ScaffoldMessenger.of(context);
    // controller の寿命はダイアログ側が持つ (Codex P2 / PR #1013)。ここで
    // `finally` 破棄すると、閉じるアニメーションの途中で `TextField` が破棄済み
    // controller に触れる。文面以外は投稿の通報と同じなので widget ごと共通。
    final input = await showReportCommentDialog(
      context,
      message: '@${userAcct(widget.user)} をサーバー管理者に通報しますか？',
      forwardHost: (adapter as ReportSupport).reportForwardHost(widget.user),
      // 分類を添えられるバックエンドだけ (#1257)。
      rules: reportRulesFor(adapter as ReportSupport),
    );
    if (input == null) return;

    try {
      // try の中では `is!` ガードの型昇格が効かないため明示キャストする。
      // `post_tile.dart` の `_confirmReport` も同じ形。
      await (adapter as ReportSupport).reportUser(
        widget.user.id,
        comment: input.comment.isNotEmpty ? input.comment : null,
        forward: input.forward,
        category: input.category,
        ruleIds: input.ruleIds,
      );
      messenger.showSnackBar(const SnackBar(content: Text('通報しました')));
    } catch (e) {
      debugLogException('User report error', e);
      messenger.showSnackBar(const SnackBar(content: Text('通報に失敗しました')));
    }
  }

  Future<void> _showReportToDeveloperDialog() async {
    final shouldReport = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('開発者への報告'),
        content: const Text('このユーザーをブロックしました。\nこの問題をアプリ開発者にも報告しますか？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('しない'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('報告する'),
          ),
        ],
      ),
    );
    if (shouldReport == true) {
      launchUrlSafely(
        AppConstants.contactUrl,
        mode: LaunchMode.externalApplication,
      );
    }
  }

  /// ⚠ [hidden] は本人が数を隠している (#1446・Akkoma)。「0」と出さない。
  Widget _statItem(
    BuildContext context,
    String label,
    int count, {
    bool hidden = false,
  }) {
    return Column(
      children: [
        Text(
          hidden ? '非公開' : _formatCount(count),
          style: Theme.of(
            context,
          ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
        ),
        Text(label, style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }

  String _formatCount(int count) {
    if (count >= 10000) return '${(count / 1000).toStringAsFixed(1)}K';
    return count.toString();
  }

  Future<void> _navigateToMention(String mention) async {
    final parts = mention.replaceFirst('@', '').split('@');
    if (parts.isEmpty) return;
    final username = parts[0];
    final host = parts.length > 1 ? parts[1] : null;
    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;
    try {
      final user = await adapter.getUser(username, host);
      if (user != null && mounted) {
        openProfile(context, user);
      }
    } on Exception catch (e) {
      debugLogException('Failed to look up mention $mention', e);
    }
  }

  Widget _buildBio(User user, ThemeData theme) {
    final stripped = _stripHtml(user.description!);
    final baseStyle = theme.textTheme.bodyMedium ?? const TextStyle();
    final emojiSize = ref.watch(emojiSizeProvider);
    final animateMfm = ref.watch(mfmAnimationEnabledProvider);
    // 絵文字・host はユーザーから決まるので、ユーザー（同一性）で代える。
    final span = _bioSpans.resolve(
      [user, stripped, baseStyle, emojiSize, animateMfm, _tcoResolvedCount],
      () => ContentRenderer(
        baseStyle: baseStyle,
        resolveEmoji: (shortcode) {
          final url = user.emojis[shortcode];
          if (url != null) return url;
          final host = user.host;
          if (host != null) {
            return fallbackEmojiUrl(host, shortcode);
          }
          return null;
        },
        resolveUrl: (url) =>
            TcoResolver.isTcoUrl(url) ? TcoResolver.getCached(url) : null,
        onLinkTap: (url) => openFediverseLink(context, ref, url),
        onHashtagTap: (tag) => showHashtagActionMenu(context, tag),
        onMentionTap: (mention) => _navigateToMention(mention),
        emojiSize: emojiSize,
        animateMfm: animateMfm,
      ),
      (renderer) => renderer.renderMfm(stripped),
    );
    return RichText(text: span);
  }

  /// プロフィールの補足情報の値 (#1372)。⚠ 自己紹介と同じく、組み直しのたびに
  /// レンダラを作り直さない（[ContentSpanCache]）。以前は組むたびに作って
  /// dispose しておらず、リンクの `TapGestureRecognizer` が溜まっていた。
  Widget _buildFieldValue(
    int index,
    UserField field,
    User user,
    ThemeData theme,
  ) {
    while (_fieldSpans.length <= index) {
      _fieldSpans.add(ContentSpanCache());
    }
    final stripped = _stripHtml(field.value);
    final baseStyle = theme.textTheme.bodyMedium ?? const TextStyle();
    final emojiSize = ref.watch(emojiSizeProvider);
    final animateMfm = ref.watch(mfmAnimationEnabledProvider);
    // 絵文字はユーザーから、絵文字の host は widget.user から決まる（従来どおり）。
    final span = _fieldSpans[index].resolve(
      [
        user,
        widget.user,
        stripped,
        baseStyle,
        emojiSize,
        animateMfm,
        _tcoResolvedCount,
      ],
      () => ContentRenderer(
        baseStyle: baseStyle,
        resolveEmoji: (shortcode) {
          final url = user.emojis[shortcode];
          if (url != null) return url;
          final host = widget.user.host;
          if (host != null) {
            return fallbackEmojiUrl(host, shortcode);
          }
          return null;
        },
        resolveUrl: (url) =>
            TcoResolver.isTcoUrl(url) ? TcoResolver.getCached(url) : null,
        resolveDisplayUrl: _tryResolveAcct,
        onLinkTap: (url) => openFediverseLink(context, ref, url),
        onHashtagTap: (tag) => showHashtagActionMenu(context, tag),
        emojiSize: emojiSize,
        animateMfm: animateMfm,
      ),
      (renderer) => renderer.renderMfm(stripped),
    );
    return RichText(text: span);
  }

  static final _profileUrlPattern = RegExp(
    r'^https?://([^/]+)/@([a-zA-Z0-9_]+)/?$',
  );

  String? _tryResolveAcct(String url) {
    final match = _profileUrlPattern.firstMatch(url);
    if (match == null) return null;
    final host = match.group(1)!;
    final username = match.group(2)!;
    // ⚠ アカウントでない acct なので acctOf（AccountKey.handle の写しにしない）。
    return '@${acctOf(username, host)}';
  }

  String _stripHtml(String html) => stripHtml(html);

  Widget _buildServerInfo(String host, ThemeData theme) {
    final themeColors = ref.watch(hostThemeColorProvider);
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: ServerBadge.fromHost(host, themeColors: themeColors),
    );
  }
}

class _TabBarDelegate extends SliverPersistentHeaderDelegate {
  final TabBar tabBar;
  final Color backgroundColor;

  _TabBarDelegate(this.tabBar, this.backgroundColor);

  @override
  double get minExtent => tabBar.preferredSize.height;

  @override
  double get maxExtent => tabBar.preferredSize.height;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return ColoredBox(color: backgroundColor, child: tabBar);
  }

  @override
  bool shouldRebuild(_TabBarDelegate oldDelegate) => false;
}
