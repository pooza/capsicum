import 'package:capsicum_core/capsicum_core.dart';
import 'package:fediverse_objects/fediverse_objects.dart';

import 'akkoma_filters.dart';

const mastodonVisibilityRosetta = <String, PostScope>{
  'public': PostScope.public,
  'unlisted': PostScope.unlisted,
  'private': PostScope.followersOnly,
  'direct': PostScope.direct,
};

String mastodonVisibilityFromScope(PostScope scope) =>
    mastodonVisibilityRosetta.entries.firstWhere((e) => e.value == scope).key;

/// Akkoma の公開範囲「ローカルのみ」(#1440)。公開と同じ見え方で、連合しない。
///
/// ⚠⚠ **[mastodonVisibilityRosetta] に足さない。**capsicum では公開範囲ではなく
/// 「公開 + [Post.localOnly]」（Misskey の「連合なし」と同じ形）で持つので、
/// 写すと `PostScope` が 2 つの文字列に当たり、送る側の逆引きが壊れる。
const akkomaLocalVisibility = 'local';

/// 受け取った `visibility` を公開範囲へ写す。⚠ `local` は公開（連合しないことは
/// [mastodonVisibilityIsLocalOnly] で見る）。知らない値は null。
///
/// ⚠⚠ #1440 より前は `local` を知らず、呼ぶ側の `?? PostScope.public` で**ただの
/// 公開**になっていた ＝ ローカルのみの投稿への返信・再編集が連合に出た。
PostScope? mastodonScopeFromVisibility(String? visibility) =>
    visibility == akkomaLocalVisibility
    ? PostScope.public
    : mastodonVisibilityRosetta[visibility];

/// ヘッダーの画像が「未設定のときの既定」か (#1362 / #1446)。
///
/// - Mastodon: `/headers/original/missing.png`（1×1 の透明な PNG）
/// - Akkoma: `/images/banner.png`（未設定でもこれを返す・#1446）
///
/// どちらも Web 版と同じく「なし」として扱う。⚠ アバターの既定はそのまま出す。
bool mastodonHeaderIsDefault(String header) =>
    header.endsWith('/headers/original/missing.png') ||
    header.endsWith('/images/banner.png');

/// Akkoma で本人がフォロー数（[list] が `hide_follows`）・フォロワー数
/// （`hide_followers`）を隠しているか (#1446)。
///
/// ⚠ Akkoma は「一覧を隠す」と「数を隠す」の**両方**が立つと数を 0 にする
/// （`AccountView`）。本人には本当の数を返すので、0 のときだけ隠したと読む。
bool akkomaCountHidden({
  required int count,
  required Map<String, dynamic>? pleroma,
  required String list,
}) => count == 0 && pleroma?['${list}_count'] == true && pleroma?[list] == true;

/// Akkoma の絵文字リアクション（`pleroma.emoji_reactions`）を読んだもの (#1449)。
class AkkomaReactions {
  /// キー → 数。キーはカスタム絵文字なら `:code:`（他サーバーのものは
  /// `:code@host:`）、Unicode の絵文字ならそのまま（Misskey の `reactions` と同じ形
  /// にして、リアクションのチップをそのまま使う）。
  final Map<String, int> counts;

  /// 自分が付けたもののキー（⚠ Akkoma は複数付けられる）。
  final Set<String> mine;

  /// `code`（`code@host`）→ 画像の URL。
  final Map<String, String> emojis;

  const AkkomaReactions({
    this.counts = const {},
    this.mine = const {},
    this.emojis = const {},
  });
}

/// `pleroma.emoji_reactions`（`[{name, count, me, url, account_ids}]`）を読む
/// (#1449)。⚠ 形の違う 1 件は読み捨てる。本家の Mastodon（`pleroma` が無い）は空。
///
/// ⚠ `name` は、他サーバーのカスタム絵文字なら `code@host`（`EmojiReactionView`）。
/// 送るときは `:code@host:` をそのまま返せば、Akkoma が同じ絵文字を探す
/// （`remote_custom_emoji_react`）。
AkkomaReactions akkomaReactions(Map<String, dynamic>? pleroma) {
  final list = pleroma?['emoji_reactions'];
  if (list is! List) return const AkkomaReactions();
  final counts = <String, int>{};
  final mine = <String>{};
  final emojis = <String, String>{};
  for (final r in list) {
    if (r is! Map<String, dynamic>) continue;
    final name = r['name'];
    final count = r['count'];
    if (name is! String || name.isEmpty || count is! int || count <= 0) {
      continue;
    }
    final url = r['url'];
    final custom = url is String && url.isNotEmpty;
    final key = custom ? ':$name:' : name;
    counts[key] = count;
    if (r['me'] == true) mine.add(key);
    if (custom) emojis[name] = url;
  }
  return AkkomaReactions(counts: counts, mine: mine, emojis: emojis);
}

/// チップのキー（`:code:` / `:code@host:` / Unicode の絵文字）を、Akkoma の
/// `emoji_reactions` の `name` に戻す (#1449)。
String akkomaReactionName(String key) =>
    key.length > 2 && key.startsWith(':') && key.endsWith(':')
    ? key.substring(1, key.length - 1)
    : key;

/// 投稿の会話をミュートしているか (#1442)。
///
/// ⚠⚠ **Akkoma の `muted` は「会話のミュート」または「投稿者のミュート」。**
/// ミュートした人の投稿で「会話のミュートを解除」が出て、押しても空振りしていた。
/// 会話だけを表すのは `pleroma.thread_muted` なので、あればそちらを使う
/// （本家 Mastodon は `pleroma` を返さないので従来どおり `muted`）。
bool? mastodonThreadMuted({
  required bool? muted,
  required Map<String, dynamic>? pleroma,
}) {
  final threadMuted = pleroma?['thread_muted'];
  return threadMuted is bool ? threadMuted : muted;
}

/// 受け取った `visibility` が「ローカルのみ」か (#1440)。
bool mastodonVisibilityIsLocalOnly(String? visibility) =>
    visibility == akkomaLocalVisibility;

/// 送る `visibility`。[localOnly] は**公開とだけ**組み合わさる（Akkoma の `local`）。
///
/// ⚠ 公開以外と組み合わせて呼ばれたら、その公開範囲のまま送る（`local` は公開より
/// 狭いが、フォロワーのみ・DM とは別の軸で、どちらが狭いとも言えない）。投稿画面は
/// そもそも組み合わせを作らない（[LocalOnlyPostSupport.localOnlyAllowedWith]）。
String mastodonVisibilityToSend(PostScope scope, {bool localOnly = false}) =>
    localOnly && scope == PostScope.public
    ? akkomaLocalVisibility
    : mastodonVisibilityFromScope(scope);

const mastodonAttachmentTypeMap = <String, AttachmentType>{
  'image': AttachmentType.image,
  'video': AttachmentType.video,
  'audio': AttachmentType.audio,
  'gifv': AttachmentType.gifv,
  'unknown': AttachmentType.unknown,
};

extension CapsicumMastodonAccountExtension on MastodonAccount {
  User toCapsicum(String localHost, {Set<String> adminRoleIds = const {}}) {
    final atHost = acct.contains('@') ? acct.split('@').last : null;
    return User(
      id: id,
      username: username,
      displayName: displayName.isEmpty ? null : displayName,
      host: atHost ?? localHost,
      avatarUrl: avatar,
      // ヘッダーが未設定でも Mastodon は既定の画像（1×1 の透明な PNG）を返す。
      // Web 版の `nullIfMissing` と同じく「なし」として扱う (#1362)。
      // ⚠ アバターの missing.png は既定のアバターとして表示するので、そのまま。
      bannerUrl: mastodonHeaderIsDefault(header) ? null : header,
      avatarDescription: avatarDescription,
      bannerDescription: headerDescription,
      description: note,
      followersCount: followersCount,
      followingCount: followingCount,
      // ⚠ Akkoma は隠した数を 0 で返す (#1446)。
      followingCountHidden: akkomaCountHidden(
        count: followingCount,
        pleroma: pleroma,
        list: 'hide_follows',
      ),
      followersCountHidden: akkomaCountHidden(
        count: followersCount,
        pleroma: pleroma,
        list: 'hide_followers',
      ),
      postCount: statusesCount,
      isBot: bot ?? false,
      // 標準 Mastodon API の `group` boolean を優先。`actor_type` は REST
      // シリアライザが公開しないためフォーク独自経路のフォールバック (#726)。
      isGroup: (group ?? false) || actorType == 'Group',
      roles: (roles ?? []).map((r) {
        final roleId = r['id']?.toString() ?? '';
        final perms = int.tryParse(r['permissions']?.toString() ?? '') ?? 0;
        return UserRole(
          id: roleId,
          name: r['name'] as String? ?? '',
          color: r['color'] as String?,
          isAdmin: (perms & 0x1) != 0 || adminRoleIds.contains(roleId),
        );
      }).toList(),
      fields: fields
          .map(
            (f) => UserField(
              name: f['name'] as String? ?? '',
              value: f['value'] as String? ?? '',
              verifiedAt: f['verified_at'] != null
                  ? DateTime.tryParse(f['verified_at'] as String)
                  : null,
            ),
          )
          .toList(),
      emojis: {
        for (final e in emojis ?? [])
          if (e['shortcode'] is String && e['url'] is String)
            e['shortcode'] as String: e['url'] as String,
      },
      url: url,
      createdAt: createdAt,
      defaultScope: mastodonScopeFromVisibility(source?['privacy'] as String?),
      defaultLocalOnly: mastodonVisibilityIsLocalOnly(
        source?['privacy'] as String?,
      ),
      // 投稿設定の既定 (#1194)。⚠⚠ **`privacy` と同じ画面で設定するのに、
      // これらだけ取り残されていた。**`source` は 4 つとも返している
      // （`REST::CredentialAccountSerializer#source`）。
      //
      // ⚠ **`/api/v1/accounts/:id` には `source` が無い**（`verify_credentials`
      // だけ）。他人の User では null になるが、既定は自分のものしか使わない
      // ので困らない。
      // ⚠⚠ **「サイトの表示言語に合わせる」は null ではなく `''` で来る
      // (#1194)。**WebUI の `<select>` は nil の選択肢を `value=""` で出し、
      // `UserSettings#[]=` は `''` を String へ type_cast したうえで
      // **nil でないので保存する**（nil のときだけ delete される）。`''` を
      // そのまま渡すと呼ぶ側の `?? 端末ロケール` が効かず、**投稿フォームの
      // 言語が空欄で開く**。
      //
      // ⚠ `quote_policy` / `privacy` は `setting ... in: %w(...)` の検証がある
      // ので `''` を保存できない（ArgumentError になる）。**正規化が要るのは
      // `in:` を持たない `language` だけ。**
      defaultLanguage: _blankToNull(source?['language'] as String?),
      defaultQuotePolicy: source?['quote_policy'] as String?,
      defaultSensitive: source?['sensitive'] as bool?,
      // 5.0〜 (#1322)。4.7 以前は `source` にキーが無く null になる。
      defaultSpoilerField: source?['spoiler_field'] as bool?,
      showMedia: showMedia,
      showMediaReplies: showMediaReplies,
      showFeatured: showFeatured,
      hideCollections: hideCollections,
      featureApproval: _parseFeatureApproval(featureApproval),
      locked: locked,
      discoverable: discoverable,
      movedTo: _movedTo(moved),
      // ⚠⚠ **Mastodon にも凍結 / サイレンスは来る (#1055)。**当初「REST の
      // Account に相当フィールドが無い」として Misskey だけに入れていたが誤り。
      // `account_serializer.rb` に `attribute :suspended, if: :unavailable?` と
      // `attribute :silenced, key: :limited, if: :silenced?` が実在する。
      // ⚠ **`silenced` の JSON キーは `limited`。**該当しないアカウントでは
      // キーごと来ない（＝null）ので false へ畳む。
      // ⚠ `deleted` は Mastodon では `unavailable?` 経由で `suspended` に
      // 畳まれるため、別に立てない。
      suspended: suspended ?? false,
      silenced: limited ?? false,
    );
  }
}

/// `moved`（入れ子の Account）から引っ越し先を組む (#1055)。
///
/// ⚠ **`url` が無い `moved` は捨てる。**遷移先が作れず、画面に出しても「引っ越し
/// ました」だけで行き先が示せないため。`acct` があれば `@user@host` を作る
/// （`acct` はリモートなら既に `user@host` の形）。
MovedTo? _movedTo(MastodonAccount? moved) {
  if (moved == null) return null;
  final url = moved.url;
  if (url == null || url.isEmpty) return null;
  return MovedTo(url: url, handle: '@${moved.acct}', userId: moved.id);
}

/// 空文字を「未設定」として扱う。
///
/// ⚠ Mastodon の `UserSettings` は `in:` の検証が無い設定で `''` をそのまま
/// 保存するので、「未設定」が null と `''` の 2 通りで来る（#1194）。
String? _blankToNull(String? value) =>
    value == null || value.isEmpty ? null : value;

FeatureApproval? _parseFeatureApproval(Map<String, dynamic>? raw) {
  if (raw == null) return null;
  List<String> keys(Object? v) =>
      v is List ? v.map((e) => e.toString()).toList() : const <String>[];
  return FeatureApproval(
    automatic: keys(raw['automatic']),
    manual: keys(raw['manual']),
    currentUser: raw['current_user']?.toString(),
  );
}

extension CapsicumMastodonStatusExtension on MastodonStatus {
  Post toCapsicum(
    String localHost, {
    bool pinned = false,
    Set<String> adminRoleIds = const {},
    List<AkkomaV1Filter> clientFilters = const [],
    // ⚠ 省略できるのはテストのため。lib の呼び出しは全部渡している（#1463 で
    // いったん必須にして、解析のエラーで洗い出した）。
    String? selfAccountId,
    DateTime? now,
  }) {
    // ⚠ Akkoma はサーバーがフィルターを当てないので、端末で本文と照らす (#1444)。
    // ブーストの外側は本文が空なので、中身で照らす（一覧から落とす判定は外側を見る）。
    final shown = reblog ?? this;
    // ⚠ 自分の投稿にはフィルターを当てない (#1463)。サーバーは自分の投稿にも
    // `filtered` を返すが、Mastodon の Web は作者が自分なら当てない
    // （`accountReblog || accountBase` ＝ ブーストなら中身の作者で見る）。
    // akkoma-fe も自分の投稿は隠さない。⚠ ブーストの外側が自分で中身が他人なら
    // 当てる（中身で判断する）。
    final ownPost = selfAccountId != null && shown.account.id == selfAccountId;
    final filterMatches = ownPost
        ? const <FilterMatch>[]
        : [
            ..._parseFilterMatches(filtered),
            ...akkomaFilterMatches(
              content: shown.content,
              spoilerText: shown.spoilerText,
              // 単語フィルタ（#1462）は画像の説明文も照らす（akkoma-fe と同じ）。
              descriptions: [
                for (final a in shown.mediaAttachments) ?a.description,
              ],
              filters: clientFilters,
              now: now ?? DateTime.now(),
            ),
          ];
    final quoteResult = _parseQuoteResult(
      quote,
      localHost,
      adminRoleIds: adminRoleIds,
    );
    final reactions = akkomaReactions(pleroma);
    return Post(
      id: id,
      postedAt: createdAt,
      author: account.toCapsicum(localHost, adminRoleIds: adminRoleIds),
      content: content,
      isHtml: true,
      scope: mastodonScopeFromVisibility(visibility) ?? PostScope.public,
      localOnly: mastodonVisibilityIsLocalOnly(visibility),
      attachments: mediaAttachments.map((a) => a.toCapsicum()).toList(),
      favouriteCount: favouritesCount,
      reblogCount: reblogsCount,
      replyCount: repliesCount,
      quoteCount: quotesCount ?? 0,
      favourited: favourited ?? false,
      reblogged: reblogged ?? false,
      bookmarked: bookmarked ?? false,
      threadMuted: mastodonThreadMuted(muted: muted, pleroma: pleroma),
      sensitive: sensitive ?? false,
      // Akkoma の絵文字リアクション (#1449)。
      reactions: reactions.counts,
      myReaction: reactions.mine.firstOrNull,
      myReactions: reactions.mine,
      reactionEmojis: reactions.emojis,
      inReplyToId: inReplyToId,
      reblog: reblog?.toCapsicum(
        localHost,
        adminRoleIds: adminRoleIds,
        clientFilters: clientFilters,
        selfAccountId: selfAccountId,
        now: now,
      ),
      quote: quoteResult?.post,
      quoteState: quoteResult?.state,
      spoilerText: spoilerText?.isNotEmpty == true ? spoilerText : null,
      emojis: {
        ..._extractHtmlCustomEmojis(content),
        for (final e in emojis ?? [])
          if (e['shortcode'] is String &&
              (e['url'] is String || e['static_url'] is String))
            e['shortcode'] as String:
                (e['url'] as String?) ?? (e['static_url'] as String),
      },
      card: _parseCard(card),
      poll: _parseMastodonPoll(poll),
      filterMatches: filterMatches,
      pinned: pinned,
      quotable: _isQuotable(quoteApproval),
      quoteApprovalPolicy: parseMastodonQuoteApprovalPolicy(quoteApproval),
      language: language,
      url: url,
      editedAt: editedAt,
      mentions: _parseMentions(mentions),
      tags: _parseTags(tags),
    );
  }
}

/// 投稿者が設定した引用許可を、投稿時の `quote_approval_policy` の値へ戻す
/// (#1113)。削除して再編集で元の設定を引き継ぐのに使う。
///
/// `quote_approval.automatic` はフラグ名の配列（`InteractionPolicy::POLICY_FLAGS`）
/// で、Mastodon の API から付けられるのは `public` / `followers` / 空（＝`nobody`）
/// の 3 通り。Mastodon WebUI の REDRAFT も `automatic[0] || 'nobody'` で読む。
///
/// ⚠ **知らないフラグだけのときは `nobody` へ倒す。**再編集で許可を**広げない**
/// ほうが安全（広がっても画面からは気づけない）。WebUI の `automatic[0]` は
/// 先頭が `unsupported_policy` だとそれを返すので、ここは真似ない。
///
/// `quote_approval` 自体が無いサーバー（4.5 未満）は null ＝何も送らない。
String? parseMastodonQuoteApprovalPolicy(Map<String, dynamic>? quoteApproval) {
  if (quoteApproval == null) return null;
  final raw = quoteApproval['automatic'];
  final automatic = raw is List
      ? raw.map((e) => e.toString()).toSet()
      : const <String>{};
  if (automatic.contains('public')) return 'public';
  if (automatic.contains('followers')) return 'followers';
  return 'nobody';
}

/// 宛先のメンション (#1161)。`id` か `acct` が欠けた要素は捨てる。
List<PostMention> _parseMentions(List<Map<String, dynamic>>? raw) => [
  for (final m in raw ?? const <Map<String, dynamic>>[])
    if (m['id'] is String && m['acct'] is String)
      PostMention(id: m['id'] as String, acct: m['acct'] as String),
];

bool _isQuotable(Map<String, dynamic>? quoteApproval) {
  if (quoteApproval == null) return true;
  final currentUser = quoteApproval['current_user'] as String?;
  // ホワイトリスト方式: 明示的な許可値のみ引用可能とする
  // unknown やその他の未知の値は引用不可として扱う (#205)
  return currentUser == null ||
      currentUser == 'automatic' ||
      currentUser == 'manual';
}

({Post? post, QuoteState? state})? _parseQuoteResult(
  Object? quoteRaw,
  String localHost, {
  Set<String> adminRoleIds = const {},
}) {
  if (quoteRaw == null) return null;
  if (quoteRaw is! Map<String, dynamic>) return null;

  // Parse state from Mastodon 4.5 quote object.
  final stateStr = quoteRaw['state'] as String?;
  final quoteState = switch (stateStr) {
    'pending' => QuoteState.pending,
    'accepted' => QuoteState.accepted,
    'rejected' => QuoteState.rejected,
    'revoked' => QuoteState.revoked,
    'deleted' => QuoteState.deleted,
    'unauthorized' => QuoteState.unauthorized,
    _ => null,
  };

  // Mastodon latest: quote is { "state": "...", "quoted_status": {...} }
  // Use quoted_status if present (regardless of state — "pending" also has data).
  // If the object has a "state" key but no "quoted_status", return state only.
  // Otherwise treat quoteRaw itself as a status object (older format fallback).
  final Map<String, dynamic>? quote;
  if (quoteRaw.containsKey('quoted_status')) {
    quote = quoteRaw['quoted_status'] as Map<String, dynamic>?;
  } else if (quoteRaw.containsKey('state')) {
    return (post: null, state: quoteState);
  } else {
    quote = quoteRaw;
  }
  if (quote == null) return (post: null, state: quoteState);
  final id = quote['id'] as String?;
  final account = quote['account'] as Map<String, dynamic>?;
  if (id == null || account == null) return (post: null, state: quoteState);
  final username = account['username'] as String? ?? '';
  final acct = account['acct'] as String? ?? username;
  final atHost = acct.contains('@') ? acct.split('@').last : null;
  final emojis = account['emojis'] as List<dynamic>? ?? [];
  final postEmojis = quote['emojis'] as List<dynamic>? ?? [];
  return (
    post: Post(
      id: id,
      postedAt:
          DateTime.tryParse(quote['created_at'] as String? ?? '') ??
          DateTime.now(),
      author: User(
        id: account['id'] as String? ?? '',
        username: username,
        displayName: (account['display_name'] as String?)?.isNotEmpty == true
            ? account['display_name'] as String
            : null,
        host: atHost ?? localHost,
        avatarUrl: account['avatar'] as String?,
        emojis: {
          for (final e in emojis)
            if (e is Map<String, dynamic> &&
                e['shortcode'] is String &&
                e['url'] is String)
              e['shortcode'] as String: e['url'] as String,
        },
      ),
      content: quote['content'] as String? ?? '',
      isHtml: true,
      spoilerText: (quote['spoiler_text'] as String?)?.isNotEmpty == true
          ? quote['spoiler_text'] as String
          : null,
      scope:
          mastodonScopeFromVisibility(quote['visibility'] as String?) ??
          PostScope.public,
      localOnly: mastodonVisibilityIsLocalOnly(quote['visibility'] as String?),
      attachments: ((quote['media_attachments'] as List<dynamic>?) ?? [])
          .whereType<Map<String, dynamic>>()
          .map(
            (a) => Attachment(
              id: a['id'] as String? ?? '',
              type:
                  mastodonAttachmentTypeMap[a['type'] as String?] ??
                  AttachmentType.unknown,
              url: a['url'] as String? ?? '',
              previewUrl: a['preview_url'] as String?,
              description: a['description'] as String?,
              placeholderColor: blurhashAverageColor(a['blurhash'] as String?),
            ),
          )
          .toList(),
      emojis: {
        for (final e in postEmojis)
          if (e is Map<String, dynamic> &&
              e['shortcode'] is String &&
              e['url'] is String)
            e['shortcode'] as String: e['url'] as String,
      },
      // ⚠ 引用カードから直接返信できるので、宛先も運ぶ (#1166)。入れないと、
      // 引用元に含まれるメンションが返信の宛先から落ち、投稿者だけになる。
      mentions: _parseMentions(
        (quote['mentions'] as List<dynamic>?)
            ?.whereType<Map<String, dynamic>>()
            .toList(),
      ),
    ),
    state: quoteState ?? QuoteState.accepted,
  );
}

Poll? _parseMastodonPoll(Map<String, dynamic>? poll) {
  if (poll == null) return null;
  final id = poll['id'] as String?;
  final options = poll['options'] as List<dynamic>?;
  if (id == null || options == null) return null;
  final expiresAtStr = poll['expires_at'] as String?;
  final emojis = poll['emojis'] as List<dynamic>? ?? [];
  return Poll(
    id: id,
    options: options
        .map(
          (o) => PollOption(
            title: (o as Map<String, dynamic>)['title'] as String? ?? '',
            votesCount: o['votes_count'] as int? ?? 0,
          ),
        )
        .toList(),
    votersCount: poll['voters_count'] as int? ?? 0,
    multiple: poll['multiple'] as bool? ?? false,
    expired: poll['expired'] as bool? ?? false,
    expiresAt: expiresAtStr != null ? DateTime.tryParse(expiresAtStr) : null,
    voted: poll['voted'] as bool? ?? false,
    ownVotes:
        (poll['own_votes'] as List<dynamic>?)?.map((v) => v as int).toList() ??
        const [],
    emojis: {
      for (final e in emojis)
        if (e is Map<String, dynamic> &&
            e['shortcode'] is String &&
            e['url'] is String)
          e['shortcode'] as String: e['url'] as String,
    },
  );
}

PreviewCard? _parseCard(Map<String, dynamic>? card) {
  if (card == null) return null;
  final url = card['url'] as String?;
  final title = card['title'] as String?;
  if (url == null || title == null || title.isEmpty) return null;
  final parsed = PreviewCard(
    url: url,
    title: title,
    description: card['description'] as String?,
    imageUrl: card['image'] as String?,
  );
  return _isBlankXCard(parsed) ? null : parsed;
}

/// X が中身を返さず、題名が「X」だけになったカードか (#1476)。
///
/// X は、認めた一部のボット以外には OGP の無い空の外枠を返す。サーバーはそれを
/// 「X」とだけ書かれたカードにして配るので、描かずに本文のリンクだけにする。
///
/// ⚠ 行き先が X のものに限る。ほかのサイトの題名だけのカードはこれまでどおり出す。
/// ⚠ Misskey は題名だけのプレビューをもともと出さない（`fetchUrlPreview`）。
bool _isBlankXCard(PreviewCard card) {
  if (card.title.trim() != 'X') return false;
  if (card.description?.trim().isNotEmpty ?? false) return false;
  if (card.imageUrl?.isNotEmpty ?? false) return false;
  final host = Uri.tryParse(card.url)?.host.toLowerCase();
  if (host == null) return false;
  return const [
    'x.com',
    'twitter.com',
  ].any((domain) => host == domain || host.endsWith('.$domain'));
}

/// Status の `filtered[]` を、適用先つきの一致の一覧にする (#1289)。
///
/// ⚠⚠ **`context` を落とさない。**サーバーは一致したフィルターを適用先に関係なく
/// すべて返すので、どの画面で効かせるかはここで持った `contexts` を見て読む側が
/// 決める（以前は `filter_action` と最初の `title` だけを読み、全画面で効かせていた）。
///
/// - `filter_action` は `warn` / `hide` / `blur`。知らない値は warn（伏せる側に倒す）
/// - `context` が無い・読めない要素は「全画面」（null）。⚠ 知らない値だけが並んで
///   空集合になったものは、どの画面にも効かせない（サーバーが新しい適用先を足した
///   場合に、関係ない画面で伏せないため）
List<FilterMatch> _parseFilterMatches(List<Map<String, dynamic>>? filtered) {
  if (filtered == null || filtered.isEmpty) return const [];
  return [
    for (final entry in filtered)
      if (entry['filter'] case final Map<String, dynamic> filter)
        FilterMatch(
          action: switch (filter['filter_action']) {
            'hide' => FilterAction.hide,
            'blur' => FilterAction.blur,
            _ => FilterAction.warn,
          },
          title: filter['title'] as String?,
          contexts: switch (filter['context']) {
            final List<dynamic> names => {
              for (final name in names)
                if (name is String) ?FilterContext.fromName(name),
            },
            _ => null,
          },
        ),
  ];
}

const mastodonNotificationTypeMap = <String, NotificationType>{
  'mention': NotificationType.mention,
  'reblog': NotificationType.reblog,
  'favourite': NotificationType.favourite,
  'follow': NotificationType.follow,
  'follow_request': NotificationType.followRequest,
  'poll': NotificationType.poll,
  'update': NotificationType.update,
  // Mastodon 4.6 Collections (FEP-7aa9) の被フィーチャー通知 (#741)。
  'added_to_collection': NotificationType.addedToCollection,
  'collection_update': NotificationType.collectionUpdate,
  // 関係の切断・モデレーション警告 (#1084)。
  'severed_relationships': NotificationType.severedRelationships,
  'moderation_warning': NotificationType.moderationWarning,
  // #1177 で足した 6 種。⚠⚠ **この表は絞り込みに送る名前の正本でもある**
  // （`mastodonNotificationWireNames` が導出・#1042）ので、足した種別は
  // **自動的に種別フィルタの候補にも出る。**
  // ⚠ `filterable: false` の種別も `types[]` では使える（`Notification.browserable`
  // が `TYPES` と交差するだけ。`filterable` は通知ポリシー用・2026-09-28 実測）。
  'status': NotificationType.newPost,
  'quote': NotificationType.quote,
  'quoted_update': NotificationType.quotedUpdate,
  'annual_report': NotificationType.annualReport,
  // Akkoma の絵文字リアクション (#1449)。⚠ 本家の Mastodon には無い種別なので、
  // 絞り込みの候補からは Akkoma のときだけ出す（adapter の
  // `filterableNotificationTypes`）。`supported_types[]` / `types[]` に載っても、
  // 本家は知らない名前を読み捨てる。
  'pleroma:emoji_reaction': NotificationType.reaction,
  // Akkoma の引っ越し (#1449)。⚠ リアクションと同じく、絞り込みの候補は Akkoma
  // のときだけ。
  'move': NotificationType.move,
  // ⚠⚠ **`admin.sign_up` / `admin.report` はここに入れない (#1177)。**
  //
  // この表は `supported_types[]` の正本でもある（#1042）。**載せると「capsicum が
  // 描ける」と申告したことになり、サーバーが `fallback` を送らなくなる**
  // （`NotificationFallbackConcern#needs_fallback?`・非 baseline の種別だけに付く）。
  // ⚠ capsicum は通報や新規登録の中身を読まないので、**自前のラベルより
  // サーバーの文言のほうが情報量が多い。**載せると今より悪くなる。
  //
  // ⚠ `severed_relationships` / `moderation_warning` が載っているのは、
  // **あちらは中身（`event` / `moderation_warning`）を実際に読んでいる**から（#1084）。
};

/// 起点となる相手がいない通知 (#1084)。
///
/// ⚠ **サーバーは `account` に受信者本人を入れて返す**（`Notification#set_from_account`
/// のコメント「originating account が無いが data model 上必須なので受信者を入れる」）。
/// そのまま渡すと見出しに自分のアイコンと名前が出て、自分が何かしたように読める。
const _mastodonNotificationTypesWithoutActor = {
  'severed_relationships',
  'moderation_warning',
};

/// [type] に対応するサーバー側の通知種別名 (#1042)。
///
/// ⚠⚠ **[mastodonNotificationTypeMap] から導出する。**送信用の表を別に書くと、
/// 片方だけ増えたときに「チェックしても効かない絞り込み」や「絞り込んだ覚えの
/// ない種別が消える」が出る。**1 つの capsicum 種別に複数の送信名が対応しうる**
/// （将来 `quote` を [NotificationType.mention] へ寄せた場合など）ので Set。
Set<String> mastodonNotificationWireNames(NotificationType type) => {
  for (final entry in mastodonNotificationTypeMap.entries)
    if (entry.value == type) entry.key,
};

/// capsicum が名前を知っている種別（`supported_types[]` に送る値・#1042）。
List<String> get mastodonSupportedNotificationTypes =>
    mastodonNotificationTypeMap.keys.toList();

/// 絞り込みの候補に出せる種別 (#1042)。
///
/// ⚠ [NotificationType.other] は表の値に現れないので自動的に外れる。
Set<NotificationType> get mastodonFilterableNotificationTypes =>
    mastodonNotificationTypeMap.values.toSet();

extension CapsicumMastodonNotificationExtension on MastodonNotification {
  /// ⚠ [clientFilters] は Akkoma のフィルター (#1444)。Akkoma は v2 の通知を
  /// 持たないので、束ねた通知（v2）の側には渡さない。
  Notification toCapsicum(
    String localHost, {
    Set<String> adminRoleIds = const {},
    List<AkkomaV1Filter> clientFilters = const [],
    String? selfAccountId,
  }) {
    return Notification(
      id: id,
      type: mastodonNotificationTypeMap[type] ?? NotificationType.other,
      createdAt: createdAt,
      user: _mastodonNotificationTypesWithoutActor.contains(type)
          ? null
          : account.toCapsicum(localHost, adminRoleIds: adminRoleIds),
      post: status?.toCapsicum(
        localHost,
        adminRoleIds: adminRoleIds,
        clientFilters: clientFilters,
        selfAccountId: selfAccountId,
      ),
      collection: collection?.toCapsicum(),
      severance: event?.toCapsicum(),
      moderationWarning: moderationWarning?.toCapsicum(),
      fallbackTitle: fallback?.title,
      fallbackBody: fallback?.summary,
      reaction: emoji,
      reactionUrl: emojiUrl,
      moveTarget: target?.toCapsicum(localHost, adminRoleIds: adminRoleIds),
    );
  }
}

extension CapsicumMastodonNotificationGroupExtension
    on MastodonNotificationGroup {
  /// 束ねられた通知 1 グループを capsicum の 1 件へ畳む (#1048)。
  ///
  /// [accounts] / [statuses] は [MastodonGroupedNotifications] のトップレベル
  /// 配列を ID で引ける形にしたもの。⚠ **引けなかった参照は落とす**（サーバーが
  /// 一貫していない場合に 1 グループで一覧全体を落とさない）。
  Notification toCapsicum(
    String localHost, {
    required Map<String, MastodonAccount> accounts,
    required Map<String, MastodonStatus> statuses,
    Set<String> adminRoleIds = const {},
    String? selfAccountId,
  }) {
    // ⚠⚠ **v2 のグループに `created_at` は無い。**時刻はこれだけなので、
    // 無ければこのグループは並べ替えも相対時刻も出せない。`_safeConvert` に
    // 拾わせて 1 グループだけ落とす（⚠ 例外に生の JSON を載せない・#1027-A5）。
    final createdAt = latestPageNotificationAt;
    if (createdAt == null) {
      throw const FormatException(
        'notification group without latest_page_notification_at',
      );
    }
    // ⚠ **同じ相手が複数回並ぶことがある。**`sample_account_ids` は通知の
    // `from_account_id` を新しい順に 8 件取ったもので、フォロー → 解除 →
    // 再フォローのように同じ相手が複数の通知を作る種別では重複する。重ねて
    // 並べると同じアイコンが 3 つ出るので、ここで畳む。
    // ⚠ **`notificationsCount` は畳まない**（サーバーが数えた通知の件数で、
    // 本家 WebUI の「X and N others」も同じ数え方）。
    final seen = <String>{};
    final samples = [
      for (final id in sampleAccountIds)
        if (seen.add(id) && accounts[id] != null)
          accounts[id]!.toCapsicum(localHost, adminRoleIds: adminRoleIds),
    ];
    // ⚠ 起点となる相手がいない種別は v1 と同じ扱い（受信者本人が代表として
    // 入ってくるので、そのまま出すと自分が何かしたように読める・#1084）。
    final withoutActor = _mastodonNotificationTypesWithoutActor.contains(type);
    return Notification(
      // ⚠ **`group_key` ではなく通知 ID を `id` に置く。**既読マーカーと
      // バックグラウンド取得の last-seen が通知 ID を前提にしている。
      id: mostRecentNotificationId,
      type: mastodonNotificationTypeMap[type] ?? NotificationType.other,
      createdAt: createdAt,
      user: withoutActor ? null : samples.firstOrNull,
      post: statuses[statusId]?.toCapsicum(
        localHost,
        adminRoleIds: adminRoleIds,
        selfAccountId: selfAccountId,
      ),
      collection: collection?.toCapsicum(),
      severance: event?.toCapsicum(),
      moderationWarning: moderationWarning?.toCapsicum(),
      groupKey: groupKey,
      groupCount: notificationsCount,
      sampleUsers: withoutActor ? const [] : samples,
      fallbackTitle: fallback?.title,
      fallbackBody: fallback?.summary,
    );
  }
}

extension CapsicumMastodonRelationshipSeveranceExtension
    on MastodonRelationshipSeveranceEvent {
  RelationshipSeverance toCapsicum() => RelationshipSeverance(
    kind: switch (type) {
      'domain_block' => RelationshipSeveranceKind.domainBlock,
      'user_domain_block' => RelationshipSeveranceKind.userDomainBlock,
      'account_suspension' => RelationshipSeveranceKind.accountSuspension,
      _ => RelationshipSeveranceKind.unknown,
    },
    targetName: targetName,
    followersCount: followersCount ?? 0,
    followingCount: followingCount ?? 0,
  );
}

extension CapsicumMastodonAccountWarningExtension on MastodonAccountWarning {
  ModerationWarning toCapsicum() => ModerationWarning(
    id: id,
    action: switch (action) {
      'none' => ModerationWarningAction.none,
      'disable' => ModerationWarningAction.disable,
      'mark_statuses_as_sensitive' =>
        ModerationWarningAction.markStatusesAsSensitive,
      'delete_statuses' => ModerationWarningAction.deleteStatuses,
      'sensitive' => ModerationWarningAction.sensitive,
      'silence' => ModerationWarningAction.silence,
      'suspend' => ModerationWarningAction.suspend,
      _ => ModerationWarningAction.unknown,
    },
    text: (text?.trim().isEmpty ?? true) ? null : text!.trim(),
  );
}

extension CapsicumMastodonFeaturedTagExtension on MastodonFeaturedTag {
  /// ⚠ 件数は文字列で来る・日付は日付だけ（#1075）。読めなければ 0 / null に倒し、
  /// 掲載タグそのものは落とさない（表示の主役はタグ名）。
  FeaturedTag toCapsicum() => FeaturedTag(
    id: id,
    name: name,
    statusesCount: int.tryParse(statusesCount ?? '') ?? 0,
    lastStatusAt: lastStatusAt == null
        ? null
        : DateTime.tryParse(lastStatusAt!),
  );
}

extension CapsicumMastodonCollectionExtension on MastodonCollection {
  Collection toCapsicum() =>
      Collection(id: id, name: name, url: url, itemCount: itemCount);
}

extension CapsicumMastodonAnnouncementExtension on MastodonAnnouncement {
  Announcement toCapsicum() {
    return Announcement(
      id: id,
      content: content,
      publishedAt: publishedAt,
      updatedAt: updatedAt,
      read: read,
      isHtml: true,
      reactions: reactions.map((r) => r.toCapsicum()).toList(),
      reactionsAllowed: reactionsAllowed,
      startsAt: startsAt,
      endsAt: endsAt,
      allDay: allDay,
    );
  }
}

extension CapsicumMastodonAnnouncementReactionExtension
    on MastodonAnnouncementReaction {
  AnnouncementReaction toCapsicum() {
    return AnnouncementReaction(name: name, count: count, me: me, url: url);
  }
}

Map<String, String> _extractHtmlCustomEmojis(String html) {
  final map = <String, String>{};
  final imgRegex = RegExp(r'<img[^>]+>');
  for (final match in imgRegex.allMatches(html)) {
    final img = match.group(0)!;
    final altMatch = RegExp(r'alt=":([a-zA-Z0-9_-]+):"').firstMatch(img);
    final srcMatch = RegExp(r'src="([^"]+)"').firstMatch(img);
    if (altMatch != null && srcMatch != null) {
      map[altMatch.group(1)!] = srcMatch.group(1)!;
    }
  }
  return map;
}

extension CapsicumMastodonListExtension on MastodonList {
  PostList toCapsicum() {
    return PostList(
      id: id,
      title: title,
      repliesPolicy: ListRepliesPolicy.fromApi(repliesPolicy),
      exclusive: exclusive,
    );
  }
}

extension CapsicumMastodonMediaAttachmentExtension on MastodonMediaAttachment {
  Attachment toCapsicum() {
    return Attachment(
      id: id,
      type: mastodonAttachmentTypeMap[type] ?? AttachmentType.unknown,
      url: url ?? '',
      previewUrl: previewUrl,
      description: description,
      // Mastodon は平均色を返さないので、blurhash の平均色を使う (#1186)。
      placeholderColor: blurhashAverageColor(blurhash),
    );
  }
}

/// 更新履歴の 1 版（Mastodon の `StatusEdit`・Akkoma も同じ形）(#1454)。
PostRevision mastodonPostRevision(Map<String, dynamic> json) {
  final content = json['content'] as String? ?? '';
  final spoiler = json['spoiler_text'] as String?;
  final options = (json['poll'] as Map<String, dynamic>?)?['options'];
  return PostRevision(
    createdAt: DateTime.parse(json['created_at'] as String),
    content: content,
    spoilerText: spoiler?.isNotEmpty == true ? spoiler : null,
    sensitive: json['sensitive'] as bool? ?? false,
    attachments: [
      for (final a in json['media_attachments'] as List? ?? const [])
        MastodonMediaAttachment.fromJson(
          a as Map<String, dynamic>,
        ).toCapsicum(),
    ],
    pollOptions: [
      if (options is List)
        for (final o in options)
          if (o case {'title': final String title}) title,
    ],
    emojis: {
      ..._extractHtmlCustomEmojis(content),
      for (final e in json['emojis'] as List? ?? const [])
        if (e case {
          'shortcode': final String shortcode,
          'url': final String url,
        })
          shortcode: url,
    },
  );
}

/// サーバーが正規化して返したハッシュタグ (#1056)。`name` から `#` を除いた形。
///
/// ⚠ `name` は**小文字へ正規化済み**（索引のため）。表示には使わない
/// （`Post.tags` の注記・`mergeHashtags`）。
///
/// ⚠ 先頭の `#` は付かないのが仕様だが、**念のため落としておく**（付いた形で
/// 返すフォークがあっても `#` が二重にならない）。
List<String> _parseTags(List<Map<String, dynamic>>? raw) => [
  for (final t in raw ?? const <Map<String, dynamic>>[])
    if (t['name'] case final String name when name.isNotEmpty)
      name.startsWith('#') ? name.substring(1) : name,
];
