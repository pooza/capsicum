import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'account_manager_provider.dart';
import 'timeline_provider.dart' show loadMoreMaxRetries, loadMoreRetryDelay;

class GalleryState {
  final List<GalleryPost> posts;
  final bool isLoadingMore;
  final bool hasMore;

  const GalleryState({
    this.posts = const [],
    this.isLoadingMore = false,
    this.hasMore = true,
  });

  GalleryState copyWith({
    List<GalleryPost>? posts,
    bool? isLoadingMore,
    bool? hasMore,
  }) {
    return GalleryState(
      posts: posts ?? this.posts,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      hasMore: hasMore ?? this.hasMore,
    );
  }
}

/// ギャラリーの一覧の種類 (#1053)。
enum GalleryListKind {
  /// 人気（`gallery/featured`）。
  featured,

  /// 新着（`gallery/posts`・新しい順）。
  recent,
}

/// ギャラリーの一覧（ドロワーのメニューから開く画面）。人気と新着を [arg] で分ける。
class GalleryPostsNotifier
    extends AutoDisposeFamilyAsyncNotifier<GalleryState, GalleryListKind> {
  static const _pageSize = 20;

  Future<List<GalleryPost>> _fetch(GallerySupport gallery, TimelineQuery q) =>
      switch (arg) {
        GalleryListKind.featured => gallery.getGalleryPosts(query: q),
        GalleryListKind.recent => gallery.getRecentGalleryPosts(query: q),
      };

  @override
  Future<GalleryState> build(GalleryListKind arg) async {
    final adapter = ref.watch(currentAdapterProvider);
    if (adapter == null || adapter is! GallerySupport) {
      return const GalleryState(hasMore: false);
    }

    final posts = await _fetch(
      adapter as GallerySupport,
      const TimelineQuery(limit: _pageSize),
    );
    return GalleryState(posts: posts, hasMore: posts.length >= _pageSize);
  }

  Future<void> loadMore() async {
    final current = state.valueOrNull;
    if (current == null || current.isLoadingMore || !current.hasMore) return;

    state = AsyncData(current.copyWith(isLoadingMore: true));

    for (var attempt = 0; attempt <= loadMoreMaxRetries; attempt++) {
      try {
        final adapter = ref.read(currentAdapterProvider);
        if (adapter == null || adapter is! GallerySupport) {
          state = AsyncData(current.copyWith(isLoadingMore: false));
          return;
        }

        final base = state.valueOrNull ?? current;
        final lastId = base.posts.last.id;
        final older = await _fetch(
          adapter as GallerySupport,
          TimelineQuery(maxId: lastId, limit: _pageSize),
        );

        state = AsyncData(
          base.copyWith(
            posts: [...base.posts, ...older],
            isLoadingMore: false,
            hasMore: older.length >= _pageSize,
          ),
        );
        return;
      } catch (_) {
        if (attempt < loadMoreMaxRetries) {
          await Future<void>.delayed(loadMoreRetryDelay);
          continue;
        }
        state = AsyncData(
          (state.valueOrNull ?? current).copyWith(isLoadingMore: false),
        );
      }
    }
  }
}

final galleryPostsProvider = AsyncNotifierProvider.autoDispose
    .family<GalleryPostsNotifier, GalleryState, GalleryListKind>(
      GalleryPostsNotifier.new,
      dependencies: [currentAdapterProvider],
    );

/// Gallery posts for a specific user (for profile screen).
class UserGalleryPostsNotifier
    extends AutoDisposeFamilyAsyncNotifier<GalleryState, String> {
  static const _pageSize = 20;

  @override
  Future<GalleryState> build(String arg) async {
    final adapter = ref.watch(currentAdapterProvider);
    if (adapter == null || adapter is! GallerySupport) {
      return const GalleryState(hasMore: false);
    }

    final posts = await (adapter as GallerySupport).getUserGalleryPosts(
      arg,
      query: const TimelineQuery(limit: _pageSize),
    );
    return GalleryState(posts: posts, hasMore: posts.length >= _pageSize);
  }

  Future<void> loadMore() async {
    final current = state.valueOrNull;
    if (current == null || current.isLoadingMore || !current.hasMore) return;

    state = AsyncData(current.copyWith(isLoadingMore: true));

    for (var attempt = 0; attempt <= loadMoreMaxRetries; attempt++) {
      try {
        final adapter = ref.read(currentAdapterProvider);
        if (adapter == null || adapter is! GallerySupport) {
          state = AsyncData(current.copyWith(isLoadingMore: false));
          return;
        }

        final base = state.valueOrNull ?? current;
        final lastId = base.posts.last.id;
        final older = await (adapter as GallerySupport).getUserGalleryPosts(
          arg,
          query: TimelineQuery(maxId: lastId, limit: _pageSize),
        );

        state = AsyncData(
          base.copyWith(
            posts: [...base.posts, ...older],
            isLoadingMore: false,
            hasMore: older.length >= _pageSize,
          ),
        );
        return;
      } catch (_) {
        if (attempt < loadMoreMaxRetries) {
          await Future<void>.delayed(loadMoreRetryDelay);
          continue;
        }
        state = AsyncData(
          (state.valueOrNull ?? current).copyWith(isLoadingMore: false),
        );
      }
    }
  }
}

final userGalleryPostsProvider = AsyncNotifierProvider.autoDispose
    .family<UserGalleryPostsNotifier, GalleryState, String>(
      UserGalleryPostsNotifier.new,
      dependencies: [currentAdapterProvider],
    );

/// ギャラリーの投稿 1 つのいいねの状態 (#1420)。
///
/// [baseIsLiked] / [baseLikedCount] は、いいねを押したときに一覧が持っていた
/// 投稿の値（v2.15 のリリース前レビュー・#1428）。⚠ 写しは「一覧の投稿が古いまま」
/// のときだけ使う。一覧を取り直して値が変わっていれば、サーバーの新しい値の
/// ほうが正しいので写しを捨てる（でないと、詳細でいいね（5）→ 時間をおいて
/// 一覧を更新（12）→ 開くと 5 と出ていた）。
typedef GalleryLike = ({
  bool isLiked,
  int likedCount,
  bool? baseIsLiked,
  int baseLikedCount,
});

/// [post] を開いたときに使う、写しの値。一覧の投稿が写しを作ったときのままで
/// なければ null（一覧の値を使う）。
GalleryLike? galleryLikeFor(GalleryPost post, Map<String, GalleryLike> map) {
  final remembered = map[post.id];
  if (remembered == null) return null;
  if (remembered.baseIsLiked != post.isLiked ||
      remembered.baseLikedCount != post.likedCount) {
    return null;
  }
  return remembered;
}

/// 詳細で変えたいいねの、画面をまたいだ写し (#1420)。キーは投稿の id。
///
/// 一覧（人気・新着・プロフィール・デッキのカラム）が持つ [GalleryPost] は
/// 取得した時点のままなので、詳細でいいね → 戻る → 開き直すと「未いいね」で
/// 出ていた（押すと `ALREADY_LIKED` で揃うが、件数が 1 多く見える）。
/// 一覧を取り直すとスクロール位置を失うので、詳細はこの写しを初期値に使う。
///
/// ⚠ **アカウントごと**（[currentAdapterProvider] を見る）。いいねは自分の
/// 状態なので、別のアカウントの写しを出さない。⚠ autoDispose にしない ——
/// 詳細を閉じたあと誰も見ていない間に消えると、開き直したときに使えない。
final galleryLikeOverridesProvider = StateProvider<Map<String, GalleryLike>>((
  ref,
) {
  ref.watch(currentAdapterProvider);
  return const {};
}, dependencies: [currentAdapterProvider]);
