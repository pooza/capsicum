import 'attachment.dart';
import 'filter_match.dart';
import 'poll.dart';
import 'post_scope.dart';
import 'preview_card.dart';
import 'user.dart';

enum QuoteState {
  pending,
  accepted,
  rejected,

  /// 引用された側が、あとから引用を外した (#1213)。
  revoked,
  deleted,
  unauthorized,
}

/// 投稿ごとのリアクション受付条件（Misskey の `reactionAcceptance`）。#1044
///
/// ⚠ **サーバーは条件に合わないリアクションをエラーにせず ❤️ へ差し替える**
/// （`core/ReactionService.ts` の `FALLBACK = '❤'`）。成功扱いで返ってくるので
/// **クライアントからは失敗として観測できない**。ユーザーには「押し間違えた？」
/// に見えるため、送る前に出し分ける必要がある。
///
/// Mastodon には対応する概念が無いので、常に null になる。
enum ReactionAcceptance {
  /// 何を選んでも ❤️ になる。
  likeOnly,

  /// リアクションする側がリモートなら ❤️ になる。
  likeOnlyForRemote,

  /// センシティブなカスタム絵文字は ❤️ になる。
  nonSensitiveOnly,

  /// ローカルは [nonSensitiveOnly]、リモートは [likeOnly] 相当。
  nonSensitiveOnlyForLocalLikeOnlyForRemote,
}

class Post {
  final String id;
  final DateTime postedAt;
  final User author;
  final String? content;

  /// `content` が HTML（Mastodon）か MFM（Misskey）かを示す。
  /// バックエンドが確定的に持つ情報。本文表示側はこのフラグでレンダラを選ぶ
  /// （`<p>` 有無のヒューリスティックは Misskey 連合ノートで誤判定するため）。
  final bool isHtml;

  final PostScope scope;
  final List<Attachment> attachments;
  final int favouriteCount;
  final int reblogCount;
  final int replyCount;
  final int quoteCount;
  final bool favourited;
  final bool reblogged;
  final bool bookmarked;

  /// この投稿の会話（スレッド）をミュートしているか (#1208)。
  ///
  /// ⚠ **null は「分からない」**で、false ではない。Mastodon は投稿に `muted` が
  /// 載るが、Misskey の Note には載らない（`notes/state` を別に引く）。
  /// Misskey でも、ミュート / 解除の直後に返す投稿には入れる。
  final bool? threadMuted;
  final bool sensitive;
  final Map<String, int> reactions;
  final String? myReaction;

  /// 自分が付けたリアクションのすべて (#1449)。⚠ Akkoma は 1 人で複数付けられる
  /// （Misskey は 1 つだけなので [myReaction] だけで足りる）。空なら
  /// [myReaction] だけを見る（[isMyReaction]）。
  final Set<String> myReactions;
  final Map<String, String> reactionEmojis;
  final String? inReplyToId;
  final Post? reblog;
  final Post? quote;
  final QuoteState? quoteState;
  final String? spoilerText;
  final Map<String, String> emojis;
  final String? emojiHost;
  final PreviewCard? card;
  final Poll? poll;

  /// 投稿に一致したフィルター (#1289)。⚠ **どの画面で効くかは読む側が決める**
  /// （[filterVerdictFor]）。Mastodon は適用先つき、Misskey のワードミュートは全画面。
  final List<FilterMatch> filterMatches;
  final bool pinned;
  final String? channelId;
  final String? channelName;
  final bool localOnly;
  final bool quotable;

  /// 投稿者がこの投稿に設定した引用許可（`public` / `followers` / `nobody`）。
  /// Mastodon のみ。null はサーバーが引用許可を持たない（4.5 未満）。
  ///
  /// ⚠ **[quotable] とは別物。**あちらは「自分がこの投稿を引用できるか」
  /// （読む側）、こちらは「投稿者が誰に引用を許したか」（書く側の設定）。
  /// 削除して再編集で元の設定を戻すのに使う (#1113)。
  final String? quoteApprovalPolicy;
  final String? language;
  final String? url;

  /// リアクションの受付条件 (#1044)。Misskey のみ。null は制限なし。
  final ReactionAcceptance? reactionAcceptance;

  /// 投稿が最後に編集された時刻 (#1054)。編集されていなければ null。
  ///
  /// ⚠ **読む側の情報**。「投稿の更新」（自分の投稿を書き換える・実装しない方針）
  /// とは別物で、混同して消さないこと。
  ///
  /// ⚠ **Mastodon のみ非 null になる。**Misskey に投稿の編集機能は無く、Note の
  /// `updatedAt` は別の意味なので流用しない。
  final DateTime? editedAt;

  /// 投稿の宛先に入っているメンション (#1161)。返信の宛先を組むのに使う。
  ///
  /// ⚠ **Mastodon のみ非空になる**（API の `mentions`）。Misskey の API は
  /// ユーザー ID しか返さないので、Web UI と同じく本文の MFM から読む
  /// （capsicum 側の `buildReplyMentions`）。
  final List<PostMention> mentions;

  /// 指名（`specified`）ノートの宛先のユーザー ID (#1161)。Misskey のみ。
  ///
  /// ⚠ **指名への返信で引き継ぐ。**サーバーが宛先へ自動で足すのは返信先の
  /// 作者だけで、本文中のメンションは足さない（`NoteCreateService.ts`）。
  final List<String> visibleUserIds;

  /// サーバーが正規化して返したハッシュタグ (#1056・Mastodon `tag` / Misskey
  /// `tags`)。`#` は含まない。
  ///
  /// ⚠⚠ **表示にそのまま使わない。**サーバーは**小文字へ正規化**して持っている
  /// （索引のため）。2026-09-26 の実測では **230 投稿のうち 7 割で本文と大小が
  /// 違った**（`github` / `GitHub`・`spotify` / `Spotify`）。両 SNS の Web UI も
  /// 本文の形で出すので、そのまま出すと**見た目が劣化する**。
  ///
  /// ⚠ **「どのタグがあるか」の正本**として使い、**表示の形は本文のパースから**取る
  /// （`mergeHashtags`）。実測ではタグの**集合**は 1 件もズレなかったので、これは
  /// 取りこぼし（リンクにならずに連合してきたタグ）への備え。
  ///
  /// ⚠ 空はサーバーが返さなかった場合も含む。**空だからタグが無いとは限らない**
  /// ので、本文のパースを落とさない。
  final List<String> tags;

  const Post({
    required this.id,
    required this.postedAt,
    required this.author,
    this.content,
    this.isHtml = false,
    this.scope = PostScope.public,
    this.attachments = const [],
    this.favouriteCount = 0,
    this.reblogCount = 0,
    this.replyCount = 0,
    this.quoteCount = 0,
    this.favourited = false,
    this.reblogged = false,
    this.bookmarked = false,
    this.threadMuted,
    this.sensitive = false,
    this.reactions = const {},
    this.myReaction,
    this.myReactions = const {},
    this.reactionEmojis = const {},
    this.inReplyToId,
    this.reblog,
    this.quote,
    this.quoteState,
    this.spoilerText,
    this.emojis = const {},
    this.emojiHost,
    this.card,
    this.poll,
    this.filterMatches = const [],
    this.pinned = false,
    this.channelId,
    this.channelName,
    this.localOnly = false,
    this.quotable = true,
    this.quoteApprovalPolicy,
    this.language,
    this.url,
    this.reactionAcceptance,
    this.editedAt,
    this.mentions = const [],
    this.visibleUserIds = const [],
    this.tags = const [],
  });

  /// [context] の画面でこの投稿にかかるフィルター (#1289)。当たらなければ null。
  /// 解決の規則は [resolveFilterMatches]。
  FilterVerdict? filterVerdictFor(
    FilterContext? context, {
    bool weakenHide = false,
  }) => resolveFilterMatches(filterMatches, context, weakenHide: weakenHide);

  /// [context] の一覧からこの投稿を落とすか (#1289)。
  bool isHiddenIn(FilterContext context) =>
      filterVerdictFor(context)?.action == FilterAction.hide;

  /// [reaction] を自分が付けているか (#1449)。
  bool isMyReaction(String reaction) =>
      myReaction == reaction || myReactions.contains(reaction);

  /// 派生オブジェクトを生成する。enrich パイプライン（IsCatEnricher 等）の
  /// author / reblog 差し替え、添付説明（ALT）編集後の attachments 差し替え等で
  /// 使用。フィールド追加時の取りこぼし防止のため、新フィールドの追加はここに
  /// 追従する。
  Post copyWith({
    User? author,
    Post? reblog,
    bool? reblogged,
    int? reblogCount,
    List<Attachment>? attachments,
    bool? bookmarked,
    bool? threadMuted,
    List<FilterMatch>? filterMatches,
  }) => Post(
    id: id,
    postedAt: postedAt,
    author: author ?? this.author,
    content: content,
    isHtml: isHtml,
    scope: scope,
    attachments: attachments ?? this.attachments,
    favouriteCount: favouriteCount,
    reblogCount: reblogCount ?? this.reblogCount,
    replyCount: replyCount,
    quoteCount: quoteCount,
    favourited: favourited,
    reblogged: reblogged ?? this.reblogged,
    bookmarked: bookmarked ?? this.bookmarked,
    threadMuted: threadMuted ?? this.threadMuted,
    sensitive: sensitive,
    reactions: reactions,
    myReaction: myReaction,
    myReactions: myReactions,
    reactionEmojis: reactionEmojis,
    inReplyToId: inReplyToId,
    reblog: reblog ?? this.reblog,
    quote: quote,
    quoteState: quoteState,
    spoilerText: spoilerText,
    emojis: emojis,
    emojiHost: emojiHost,
    card: card,
    poll: poll,
    // ⚠ ワードミュートの判定結果を後から載せる (#1117-B)。⚠⚠ **これが無いと
    // Misskey adapter が `Post(...)` を手で組み直すしかなく、**quote / poll /
    // channel / localOnly / language 等を軒並み捨てていた**（再編集で消える）。
    filterMatches: filterMatches ?? this.filterMatches,
    pinned: pinned,
    channelId: channelId,
    channelName: channelName,
    localOnly: localOnly,
    quotable: quotable,
    quoteApprovalPolicy: quoteApprovalPolicy,
    language: language,
    url: url,
    reactionAcceptance: reactionAcceptance,
    editedAt: editedAt,
    mentions: mentions,
    visibleUserIds: visibleUserIds,
    tags: tags,
  );
}

/// 投稿の宛先に入っているメンション (#1161)。
class PostMention {
  /// 自サーバーでのアカウント ID。自分を除く判定に使う。
  final String id;

  /// 自サーバーから見た acct（ローカルは `user`、リモートは `user@host`）。
  final String acct;

  const PostMention({required this.id, required this.acct});
}
