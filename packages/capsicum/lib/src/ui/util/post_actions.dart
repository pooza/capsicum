import 'dart:async';

import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import '../../constants.dart';
import '../../provider/account_manager_provider.dart';
import '../../provider/server_config_provider.dart';
import '../../util/action_labels.dart';
import '../../util/exception_scrub.dart';
import '../../util/latest_tap.dart';
import '../widget/desktop_menu_model.dart';
import 'post_action_error.dart';
import 'visible_timeline.dart';

/// 投稿アクション（お気に入り / ブースト / ブックマーク / リアクション等）の
/// 実行と結果反映を 1 箇所へ寄せたもの (#943)。
///
/// ## なぜ寄せたか
///
/// 同じ実装が `post_tile` / `post_touch_action_row` / `notification_tile` に
/// **同名・同構造で並んでいた**。片方だけ直すと `phase: post_action` の母数から
/// その導線が欠け、失敗文言も導線ごとに変わる。実際にリリース前レビューで
/// 「3 巡目でこちらだけ直し、4 巡目で向こうの取りこぼしを指摘された」が起きており、
/// 各ファイルのコメントが「次に触るときは対で見ること」と警告していた。
///
/// #943 でアクションをタイルの外（デスクトップメニューバー）からも起こすことに
/// なり、**4 つ目の写しを作るか寄せるかの分かれ道**になったので寄せた。
///
/// ## 使い方
///
/// タイル側は `messenger` と `ref` を渡して 1 つ持つ。⚠ **`messenger` と
/// notifier は await の前に確定させる**のがこのクラスの存在理由の半分で、
/// await 中にタイルが dispose されると `ref.read` が StateError を投げる
/// (#665)。[run] 系は入口で [readVisibleTimelinesOrDetached] を呼んでから
/// スタートする。
///
/// ## await が呼び出し元の外にある経路 (#990)
///
/// 「入口で確定させる」だけでは足りない場合がある。リアクションはボトムシートで
/// 絵文字を選んでもらう形で、**runner が作られる時点で既にタイルが dispose 済み**
/// になりうる（シートが開いている間に背後の TL が更新されると起きる）。この形は
/// 入口の呼び出し自体が投げるので、`action()` へ辿り着かない。
///
/// 対策は 2 段に分けている:
///
/// 1. 呼び出し側が [timeline] を**シートを開く前に**捕まえて渡す（規約どおりの直し方）
/// 2. それでも取れなかったときは [VisibleTimelineMutator.detached] へ落とし、
///    **画面反映だけを諦めてアクションは実行する**
///
/// ⚠ **同じ 2 段構えを [PostActionRunner.reblogLabel] にも適用している**
/// (#1027-C2)。`ref` を触るものを await のあとに増やすときは、必ずこの形に
/// 揃えること。
class PostActionRunner {
  const PostActionRunner({
    required this.ref,
    required this.messenger,
    this.timeline,
    this.reblogLabel,
    this.onPostUpdated,
    this.onActionCompleted,
  });

  /// リアクションの取り直しの順序 (#1472)。⚠ runner は操作のたびに作り直すので、
  /// アカウントごとに 1 つのアダプターに結び付けて持つ。
  static final _readbacks = Expando<ResponseOrder<String>>();

  final WidgetRef ref;
  final ScaffoldMessengerState messenger;

  /// 反映先の TL。**シート等で await をまたぐ導線は、開く前に捕まえて渡す** (#990)。
  /// null なら実行時に [readVisibleTimelinesOrDetached] で取りにいく。
  final VisibleTimelineMutator? timeline;

  /// 失敗文言に使う「ブースト / リノート」ラベル ([reblogLabelProvider] の値)。
  ///
  /// ⚠ **[timeline] とまったく同じ理由で optional にしてある。** これを使うのは
  /// [_report] ＝ **await のあとの catch** なので、そこで `ref.read` すると
  /// dispose 済みのタイルで StateError を投げる。**シート等で await をまたぐ
  /// 導線は、開く前に捕まえて渡すこと**（[post_tile] の絵文字メニューが
  /// 先例）。null なら [_reblogLabel] が実行時に安全側で取りにいく。
  final String? reblogLabel;

  /// 更新後の投稿を呼び出し側へ返す口（タイルのローカル表示更新用）。
  final void Function(Post updated)? onPostUpdated;

  /// アクションが 1 つ完了するたびに呼ぶ（スレッド再取得等）。
  final VoidCallback? onActionCompleted;

  /// 更新後の [Post] を返すアクション（お気に入り / ブースト / ブックマーク /
  /// ピン留め等）。結果をタイムラインへ反映する。
  Future<void> run(
    Future<Post> Function() action,
    String successMessage,
  ) async {
    final timeline = _timeline;
    try {
      final updated = await action();
      timeline.updatePost(updated);
      _notifyPostUpdated(updated);
      _notifyCompleted();
      messenger.showSnackBar(SnackBar(content: Text(successMessage)));
    } catch (e, st) {
      _report('run', e, st, phase: ReactionPhase.post);
    }
  }

  /// 投稿を返さないアクション（チャンネルへのリノート等）。タイムラインへ
  /// 反映するものが無いので通知だけ。
  Future<void> runVoid(
    Future<void> Function() action,
    String successMessage,
  ) async {
    try {
      await action();
      _notifyCompleted();
      messenger.showSnackBar(SnackBar(content: Text(successMessage)));
    } catch (e, st) {
      _report('runVoid', e, st, phase: ReactionPhase.post);
    }
  }

  /// 会話（スレッド）のミュートを掛ける / 外す (#1208)。
  ///
  /// - [Post.threadMuted] が分かっている（Mastodon）なら、その逆へ倒す。項目の
  ///   文面が「ミュート」「解除」を出し分けているので、確認は挟まない
  /// - 分からない（Misskey・null）なら、**押した時点で状態を引く。**未ミュートなら
  ///   そのままミュートし、ミュート中なら [confirmUnmute] で確かめてから外す
  ///   （「ミュート」のつもりで押して解除になるのを防ぐ）
  ///
  /// [confirmUnmute] は、**確かめられなかったら null** を返す（押したタイルが
  /// 状態を引いている間に破棄された回）。⚠ そのときは解除しない側に倒すが、
  /// **黙って終わらせない** —— 何も出さないと、利用者には「ミュートした」のか
  /// 「何も起きなかった」のかが分からない (#1283)。
  ///
  /// ⚠ シートを開くたびに状態を引かないのは、Misskey では 1 リクエスト増える
  /// ため（2026-10-12 pooza）。
  Future<void> toggleThreadMute({
    required ThreadMuteSupport adapter,
    required Post post,
    required Future<bool?> Function() confirmUnmute,
  }) async {
    final timeline = _timeline;
    try {
      final known = post.threadMuted;
      final muted = known ?? await adapter.isThreadMuted(post.id);
      final Post updated;
      final String message;
      if (muted) {
        if (known == null) {
          final answer = await confirmUnmute();
          if (answer == null) {
            messenger.showSnackBar(
              const SnackBar(content: Text('この会話は既にミュートしています')),
            );
            return;
          }
          if (!answer) return;
        }
        updated = await adapter.unmuteThread(post.id);
        message = '会話のミュートを解除しました';
      } else {
        updated = await adapter.muteThread(post.id);
        message = '会話をミュートしました。この会話の通知は届かなくなります';
      }
      timeline.updatePost(updated);
      _notifyPostUpdated(updated);
      _notifyCompleted();
      messenger.showSnackBar(SnackBar(content: Text(message)));
    } catch (e, st) {
      _report('toggleThreadMute', e, st, phase: ReactionPhase.post);
    }
  }

  /// リアクションの付与 / 取り消し。API が投稿を返さないので、成功後に
  /// [BackendAdapter.getPostById] で取り直してタイムラインへ反映する。
  ///
  /// [phase] は付与 (`reaction_add`) と取り消し (`reaction_remove`) で分ける
  /// (#924)。両方が `reaction_add` に畳まれると Sentry でどちらの失敗か混ざる。
  ///
  /// ⚠ **取り直し ([BackendAdapter.getPostById]) をアクション本体と同じ `try` に
  /// 置かない。** 置くと、リアクションはサーバーに入っているのに「失敗しました」
  /// が出て、Sentry の [phase] にも偽の失敗が 1 件乗る。ユーザーが押し直すと
  /// Misskey が `ALREADY_REACTED` を返して 2 度目も失敗表示になる。
  /// [_notifyCompleted] / [_notifyPostUpdated] を本体から切り離したのと同じ理由。
  Future<void> runReaction(
    BackendAdapter adapter,
    String postId,
    Future<void> Function() action,
    String successMessage, {
    String phase = ReactionPhase.add,
  }) async {
    final timeline = _timeline;
    try {
      await action();
    } catch (e, st) {
      _report('runReaction', e, st, phase: phase);
      return;
    }
    // ここから先は**アクションが成立した後**。失敗しても成功として見せる。
    _notifyCompleted();
    messenger.showSnackBar(SnackBar(content: Text(successMessage)));
    // ⚠ 素早く 2 つ付けると、先の取り直しが後から着いて、後に付けた分のチップを
    // 消しうる（Akkoma は 1 人で複数付けられる・#1472）。古い応答は捨てる。
    final canApply = (_readbacks[adapter] ??= ResponseOrder()).begin(postId);
    try {
      final updated = await adapter.getPostById(postId);
      if (canApply()) timeline.updatePost(updated);
    } catch (e, st) {
      _reportQuietly('runReaction.readback', e, st, phase: '${phase}_readback');
    }
  }

  /// ブースト / リノートの取り消し (#561)。
  ///
  /// ⚠ **Misskey と Mastodon で消す対象が違う。** Misskey は自分のリノート
  /// note 表示そのものを delete するので [outerPost]（タイムラインに並んでいる
  /// リノート行）を渡し、成功したらその行を消す。Mastodon は元 status の id で
  /// `/unreblog` するので [targetPost] を渡す。
  Future<void> unrepeat({
    required BackendAdapter adapter,
    required Post outerPost,
    required Post targetPost,
    required bool isOwnRenote,
    required String boostLabel,
  }) async {
    final timeline = _timeline;
    try {
      await adapter.unrepeatPost(isOwnRenote ? outerPost : targetPost);
      if (isOwnRenote) {
        timeline.removePost(outerPost.id);
      }
      if (targetPost.reblogged) {
        final updated = targetPost.copyWith(
          reblogged: false,
          reblogCount: targetPost.reblogCount > 0
              ? targetPost.reblogCount - 1
              : 0,
        );
        timeline.updatePost(updated);
      }
      _notifyCompleted();
      messenger.showSnackBar(SnackBar(content: Text('$boostLabelを取り消しました')));
    } catch (e, st) {
      _report('unrepeat', e, st, phase: ReactionPhase.post);
    }
  }

  /// 反映先の TL を決める (#990)。
  ///
  /// 呼び出し側が [timeline] を渡していればそれを使い、無ければその場で取りにいく。
  /// ⚠ **取れなくても投げない。** ここで投げると `action()` の手前で止まり、
  /// 操作が送信されないまま成功も失敗も出ずに消える（Sentry CAPSICUM-4N）。
  VisibleTimelineMutator get _timeline =>
      timeline ?? readVisibleTimelinesOrDetached(ref);

  /// 失敗文言のラベルを決める (#1027-C2)。
  ///
  /// ⚠ **[_timeline] と同じく、取れなくても投げない。** ここは失敗を伝える
  /// ための経路なので、投げると **失敗の SnackBar が出ないまま** 未処理の非同期
  /// 例外に化け、本来の失敗を覆い隠す。ラベルが多少ずれることより、失敗が
  /// ユーザーに伝わることを優先する。
  String get _reblogLabel => reblogLabel ?? readReblogLabelOrDefault(ref);

  /// 更新後の投稿を呼び出し側へ渡す。
  ///
  /// ⚠ **[_notifyCompleted] と同じ理由で本体の `try` から切り離す。** 渡ってくる
  /// のはタイルのローカル表示更新（多くは `setState`）で、応答が返る前に画面を
  /// 離れると dispose 済みの State に触れて投げる。本体の `try` の中で投げると
  /// **API は成功しているのに「失敗しました」**が出て、Sentry の `post_action`
  /// にも偽の失敗が 1 件乗る。
  void _notifyPostUpdated(Post updated) {
    try {
      onPostUpdated?.call(updated);
    } catch (e) {
      debugLogException('PostActionRunner onPostUpdated error', e);
    }
  }

  /// 成功後の後始末（スレッドの取り直し等）を呼ぶ。
  ///
  /// ⚠ **アクション本体の失敗と混ぜない。** 渡ってくるのは呼び出し側の再取得で、
  /// スレッド画面は `ref.invalidate` を渡している。応答が返る前に画面を離れると
  /// dispose 済みの `ref` に触れて投げるため、本体の `try` に直接置くと
  /// **API は成功しているのに「失敗しました」**が出て、Sentry の `post_action`
  /// にも偽の失敗が 1 件乗る。投票の導線 ([post_tile] の `_PollCard`) が同じ理由で
  /// 個別に包んでいたものを、集約したこちらでも同じ形にする。
  void _notifyCompleted() {
    try {
      onActionCompleted?.call();
    } catch (e) {
      debugLogException('PostActionRunner onActionCompleted error', e);
    }
  }

  /// 失敗の扱いを 1 箇所に閉じる。
  ///
  /// ⚠ **[phase] は「操作の種類」を表す軸で、導線は名乗らない。** v1.53 までは
  /// 導線名（`touch_action` 等）を出していたため、同じお気に入り / ブーストの
  /// 失敗が導線ごとに別系列へ散り、**どちらで絞っても母数にならない**状態だった。
  /// 規約は [describePostActionError] の doc が正本。
  void _report(String label, Object e, StackTrace st, {required String phase}) {
    _reportQuietly(label, e, st, phase: phase);
    messenger.showSnackBar(
      SnackBar(
        content: Text(describePostActionError(e, reblogLabel: _reblogLabel)),
      ),
    );
  }

  /// 観測だけして、ユーザーには何も出さない失敗。
  ///
  /// **アクションが成立した後の後始末**（取り直し等）に使う。ここで snackbar を
  /// 出すと「操作は成功しているのに失敗と伝える」ことになる。[phase] は本体と
  /// 別系列にして、母数が混ざらないようにする。
  void _reportQuietly(
    String label,
    Object e,
    StackTrace st, {
    required String phase,
  }) {
    debugLogException('PostActionRunner.$label failed', e);
    // scrub 済みの表現は type / status / path までで、失敗の理由（Mastodon の
    // `{"error": "..."}`）が落ちる。手元で原因を追うにはこれが要るので、
    // debug ビルドに限って生の body を出す。
    //
    // ⚠ **`kDebugMode` で足りる。**sentry_flutter の `DebugPrintIntegration`
    // は **debug では早期 return して `debugPrint` を差し替えない**
    // (`debug_print_integration.dart` の `if (isDebug || !enablePrintBreadcrumbs)
    // return;`)。差し替わるのは release と profile。
    //
    // ⚠⚠ **登録されること（`integrations.add`）と、差し替えることは別。**
    // v1.60 のレビューで、登録箇所だけを見て「build mode で分岐しない」と
    // 誤読していたのを正した。integration の本体まで読むこと。
    if (kDebugMode && e is DioException) {
      // scrub-guard: allow — debug 限定。この build mode では breadcrumb 化しない
      debugPrint('Response body: ${e.response?.data}');
    }
    unawaited(
      Sentry.captureException(
        scrubException(e),
        stackTrace: st,
        withScope: (scope) => scope.setTag('phase', phase),
      ),
    );
  }
}

/// 選択中の投稿に対する操作を、デスクトップメニューの項目として組む (#943)。
///
/// #912 でスレッド画面にメニューを足したとき、リプライ / ブースト / お気に入り /
/// ブックマークは**外から開く口が無い**という理由で載せられなかった。実行側を
/// [PostActionRunner] へ、判定を [PostActionAvailability] へ寄せたので、ここは
/// 項目を並べるだけで済む。
///
/// [availability] が null は**未選択**（↑ ↓ でまだ辿っていない）。#835 の
/// 「使えない操作をメニューにだけ見せない」に従い、項目は残して無効化する。
/// 消す方を採らないのは #912 / #939 と同じ理由で、選択のたびに項目数が変わると
/// 場所が動いて探しにくいため。
///
/// ⚠ **お気に入り / ブックマークに取り消しを置いていないのは、シート
/// （`post_tile._showActionMenu`）にも無いから。** シートは追加のみで、
/// 取り消しはタッチ操作行 (`post_touch_action_row`) だけが持つ。ここで足すと
/// 「メニューからは外せるがシートからは外せない」という新しい非対称が生まれる
/// ので、揃えるならシートごと別途。ブーストだけ取り消しがあるのはシートに
/// 「$boostLabel を取り消す」があるため。
///
/// ⚠ **[supportsFavorite] / [supportsBookmark] が false の項目は「無効化」では
/// なく「非表示」にする** (#980)。#835 の「無効化して残す」は *その場の状態で
/// 一時的に使えない* ものが対象で、根拠は「選択のたびに項目数が変わると場所が
/// 動いて探しにくい」。バックエンドに概念自体が無い場合はこの根拠が立たない:
///
/// - `canFavorite` / `canBookmark` は `adapter is FavoriteSupport` /
///   `BookmarkSupport` だけで決まり、**投稿ごとには変わらない**。項目数が動くのは
///   アカウントを切り替えたときだけなので、位置は安定したまま
/// - 「あるが押せない方が理由を推測しやすい」という compose_screen の理由づけも
///   ここでは逆に働く。Misskey は `bookmarkLabel` も「お気に入り」なので、
///   **同じラベルが 2 行並び上だけ常にグレー**という読めない並びになる
/// - 長押しシートも Misskey では favorite を出していない。隠す方がシートと揃う
///
/// **選択状態ではなくアダプタの能力で決める**ため、[availability] とは別引数で
/// 受ける。`availability` は未選択のとき null になるので、そこから引くと
/// 「選択するまで項目が無い」という #835 が避けたい挙動そのものになる。
List<MenuEntry> buildPostActionMenuEntries({
  required String boostLabel,
  required String favoriteLabel,
  required String bookmarkLabel,
  required bool supportsFavorite,
  required bool supportsBookmark,
  required PostActionAvailability? availability,
  required VoidCallback onReply,
  required VoidCallback onQuote,
  required VoidCallback onBoost,
  required VoidCallback onUnboost,
  required VoidCallback onFavorite,
  required VoidCallback onBookmark,
}) {
  // 未選択なら全項目を無効。個別条件は選択があるときだけ見る。
  VoidCallback? enabledIf(bool condition, VoidCallback action) =>
      availability != null && condition ? action : null;

  return [
    MenuActionEntry(
      label: '返信',
      icon: Icons.reply,
      onSelected: enabledIf(availability?.canReply ?? false, onReply),
    ),
    MenuActionEntry(
      label: '引用',
      icon: Icons.format_quote,
      onSelected: enabledIf(availability?.canQuote ?? false, onQuote),
    ),
    const MenuGroupSeparator(),
    MenuActionEntry(
      label: boostLabel,
      icon: Icons.repeat,
      onSelected: enabledIf(availability?.canBoost ?? false, onBoost),
    ),
    MenuActionEntry(
      label: '$boostLabelを取り消す',
      icon: Icons.repeat_on,
      onSelected: enabledIf(availability?.canUnrepeat ?? false, onUnboost),
    ),
    // 両方とも概念が無いバックエンドでは、区切り線だけが残らないようにする。
    if (supportsFavorite || supportsBookmark) const MenuGroupSeparator(),
    if (supportsFavorite)
      MenuActionEntry(
        label: favoriteLabel,
        icon: Icons.star_outline,
        onSelected: enabledIf(availability?.canFavorite ?? false, onFavorite),
      ),
    if (supportsBookmark)
      MenuActionEntry(
        label: bookmarkLabel,
        icon: Icons.bookmark_outline,
        onSelected: enabledIf(availability?.canBookmark ?? false, onBookmark),
      ),
  ];
}

/// ある投稿に対して「いま何ができるか」(#943)。
///
/// 判定はアクションシート (`post_tile._showActionMenu`) が持っていたものを
/// そのまま写した。**シートとメニューバーで条件が割れないよう**、両方がここを
/// 通る（#835 の「使えない操作をメニューにだけ見せない」は、条件が 2 か所に
/// 分かれていると守りようがない）。
@immutable
class PostActionAvailability {
  const PostActionAvailability({
    required this.outerPost,
    required this.targetPost,
    required this.isOwn,
    required this.isOwnRenote,
    required this.canUnrepeat,
    required this.canBoost,
    required this.canReply,
    required this.canQuote,
    required this.canFavorite,
    required this.canBookmark,
    required this.canReact,
    required this.boostLabel,
    required this.bookmarkLabels,
  });

  /// [post] に対する判定を組む。[post] はタイムラインに並んでいる行そのもの
  /// （ブーストなら「誰かがブーストした」の外側）。
  factory PostActionAvailability.of(WidgetRef ref, Post post) {
    final adapter = ref.read(currentAdapterProvider);
    final currentUser = ref.read(currentAccountProvider)?.user;
    final targetPost = post.reblog ?? post;
    final isOwn = currentUser != null && targetPost.author.id == currentUser.id;
    final isOwnRenote =
        post.reblog != null &&
        currentUser != null &&
        post.author.id == currentUser.id;
    // ブーストは公開 / ひかえめな公開のみ。シートの出し分けと同じ条件。
    final boostable =
        targetPost.scope == PostScope.public ||
        targetPost.scope == PostScope.unlisted;
    return PostActionAvailability(
      outerPost: post,
      targetPost: targetPost,
      isOwn: isOwn,
      isOwnRenote: isOwnRenote,
      canUnrepeat: isOwnRenote || targetPost.reblogged,
      canBoost: adapter != null && boostable,
      canReply: adapter != null,
      canQuote: adapter != null && targetPost.quotable,
      canFavorite: adapter is FavoriteSupport,
      canBookmark: adapter is BookmarkSupport,
      canReact: reactionSupportOf(adapter) != null,
      boostLabel: ref.read(reblogLabelProvider),
      bookmarkLabels: ref.read(bookmarkLabelsProvider),
    );
  }

  /// タイムラインに並んでいる行（ブーストなら外側）。
  final Post outerPost;

  /// 実際に操作する対象（ブーストなら中身）。
  final Post targetPost;

  final bool isOwn;
  final bool isOwnRenote;
  final bool canUnrepeat;
  final bool canBoost;
  final bool canReply;
  final bool canQuote;
  final bool canFavorite;
  final bool canBookmark;
  final bool canReact;

  /// 「ブースト」/「リノート」。サーバー種別で変わる。
  final String boostLabel;

  /// 「投稿を保存」/「お気に入り」まわりの文言 (#1373)。
  final BookmarkLabels bookmarkLabels;
}

/// [reblogLabelProvider] を **投げずに** 読む (#1027-C2)。
///
/// 失敗文言を組み立てる catch は await のあとに走るため、素の `ref.read` だと
/// dispose 済みのタイルで StateError を投げる。**そこで投げると失敗の SnackBar
/// が出ないまま未処理の非同期例外に化け、本来の失敗を覆い隠す**。ラベルは表示の
/// 見た目でしかないので、取れなければ既定へ落として失敗そのものは必ず伝える。
///
/// ⚠ **「ブースト」と決め打ちする代わりに使ってはいけない。** await をまたぐ
/// 導線は、シートを開く前に [reblogLabelProvider] を捕まえて渡すのが本筋
/// ([PostActionRunner.reblogLabel])。これは取れなかったときの最後の砦。
String readReblogLabelOrDefault(WidgetRef ref) {
  try {
    return ref.read(reblogLabelProvider);
  } on StateError catch (e) {
    debugLogException(
      'capsicum: reblog label unavailable (widget disposed)',
      e,
    );
    // Mastodon 既定。`ReactionSupport` か否かも `ref` 無しでは判定できない。
    return 'ブースト';
  }
}

/// 会話のミュートの項目に出す文面 (#1208)。
///
/// 状態が分からない（Misskey）ときは「…」を付ける —— 押すと状態を引き、
/// ミュート中なら解除するかを尋ねる（[PostActionRunner.toggleThreadMute]）。
String threadMuteLabel(Post post) => switch (post.threadMuted) {
  true => '会話のミュートを解除',
  false => '会話をミュート',
  null => '会話をミュート…',
};

/// モロヘイヤの「投稿し直す」口（「削除してタグづけ」「NowPlaying を削除」）を
/// 出してよいか (#1439)。
///
/// **アンケート付きの投稿には出さない。**投稿し直す本文はアンケートを持てないので、
/// モロヘイヤ 5.50.0 からは 422 で断られる（それより前は、アンケートが票ごと
/// 消えていた）。押せてから断られるより、出さないほうがよい。⚠ 古いモロヘイヤでも
/// 出さなければ、アンケートが消える事故も起きない。
bool mulukhiyaRepostApplies(Post post) => post.poll == null;

/// 投稿の長押しシートに、会話のミュートを出すか (#1208・2026-10-12 pooza)。
///
/// **自分の投稿と、自分宛ての投稿にだけ出す。**API はどの投稿でも受けるが、
/// 通知が来るのは自分が関わっている会話だけで、全投稿に出すとシートが伸びる。
/// ⚠ 通知の長押しシートはこれを通さない（通知が来ている時点で関わっている）。
///
/// - Mastodon: 宛先のメンション（[Post.mentions]）に自分が居る
/// - Misskey: 指名の宛先（[Post.visibleUserIds]）に自分が居るか、本文に自分への
///   メンションがある。⚠ API がメンションをユーザー ID でしか返さず、
///   [Post.mentions] は空なので、本文から読む。同じユーザー名の別サーバーの
///   人宛てでも当たるが、項目が 1 つ余分に出るだけで害は無い
bool threadMuteApplies(Post post, User? me) {
  if (me == null) return false;
  if (post.author.id == me.id) return true;
  if (post.mentions.any((m) => m.id == me.id)) return true;
  if (post.visibleUserIds.contains(me.id)) return true;
  final content = post.content;
  if (post.isHtml || content == null) return false;
  return RegExp(
    '(^|[^\\w@])@${RegExp.escape(me.username)}(?![\\w-])',
    caseSensitive: false,
  ).hasMatch(content);
}

/// ミュート中の会話を解除するかを確かめる (#1208)。状態を押した時点で引いた
/// 回（Misskey）にだけ出す。
///
/// ⚠ **確かめられなかったら null**（状態を引いている間にタイルが破棄された回）。
/// 「キャンセル」（false）と分けるのは、呼び出し側が「既にミュートしています」
/// と知らせるため (#1283)。ダイアログを枠の外で閉じたのはキャンセルと同じ。
Future<bool?> confirmThreadUnmute(BuildContext context) async {
  if (!context.mounted) return null;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('会話のミュート'),
      content: const Text('この会話は既にミュートしています。ミュートを解除しますか？'),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('キャンセル'),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('解除'),
        ),
      ],
    ),
  );
  return ok ?? false;
}
