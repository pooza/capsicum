import 'dart:async';
import 'dart:developer' as developer;

import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:fediverse_objects/fediverse_objects.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../privacy_settings_mapping.dart';
import '../probing.dart' show isAkkomaFamily, knownSoftwareName;
import 'akkoma_filters.dart';
import 'client.dart';
import 'extensions.dart';
import 'filters.dart';
import 'notification_streaming.dart';
import 'oauth_pkce.dart';
import 'streaming.dart';

/// Convert a list of items, skipping any that throw during conversion.
/// Returns the converted results, original item count, raw last ID, and
/// details of any items that failed conversion. [toRaw] を渡すと、変換に成功した
/// 要素の生 JSON を results と同じ並びで受け取れる（起動時キャッシュ用 / #890）。
({
  List<T> results,
  List<Map<String, dynamic>> raws,
  int rawCount,
  String? rawLastId,
  List<SkippedPost> skipped,
})
_safeConvert<S, T>(
  List<S> items,
  T Function(S) convert,
  String Function(S) getId, {
  Map<String, dynamic> Function(S)? toRaw,
}) {
  final results = <T>[];
  final raws = <Map<String, dynamic>>[];
  final skipped = <SkippedPost>[];
  for (final item in items) {
    try {
      // 起動時キャッシュ用の生 JSON は変換の前に作る (#890)。変換が落ちた要素は
      // results にも raws にも入らないので、両者の 1:1 が崩れない。
      final raw = toRaw?.call(item);
      results.add(convert(item));
      if (raw != null) raws.add(raw);
    } catch (e) {
      // ⚠ 生の `$e` を出さない (#1027-A5)。FormatException は source（＝生 JSON
      // の断片＝投稿本文）を、NoSuchMethodError は receiver の toString を含む。
      developer.log(
        'skipping item during conversion: ${describeConversionFailure(e)}',
        name: 'capsicum',
      );
      try {
        skipped.add(
          SkippedPost(id: getId(item), error: describeConversionFailure(e)),
        );
      } catch (_) {}
    }
  }
  return (
    results: results,
    raws: raws,
    rawCount: items.length,
    rawLastId: items.isNotEmpty ? getId(items.last) : null,
    skipped: skipped,
  );
}

class MastodonCapabilities extends AdapterCapabilities {
  Set<TimelineType> _supportedTimelines = {
    TimelineType.home,
    TimelineType.local,
    TimelineType.federated,
    TimelineType.remote,
    TimelineType.directMessages,
  };

  @override
  Set<PostScope> get supportedScopes => {
    PostScope.public,
    PostScope.unlisted,
    PostScope.followersOnly,
    PostScope.direct,
  };

  @override
  Set<Formatting> get supportedFormattings => {Formatting.html};

  @override
  Set<TimelineType> get supportedTimelines => _supportedTimelines;

  set supportedTimelines(Set<TimelineType> value) =>
      _supportedTimelines = value;

  /// ⚠ **500 は既定値で、サーバーの値で上書きする (#1144)。**Mastodon の上限は
  /// `MAX_CHARS` で変えられ（pooza のフォークは 3000）、`/api/v2/instance` の
  /// `configuration.statuses.max_characters` に出る。決め打ちのままだと、
  /// 非プリセットの日本語 Mastodon でカウンタが `/500` になる（モロヘイヤが
  /// 上限を返すサーバーはそちらが勝つので影響しない）。
  int _maxPostContentLength = 500;

  @override
  int? get maxPostContentLength => _maxPostContentLength;

  set maxPostContentLength(int? value) {
    if (value != null && value > 0) _maxPostContentLength = value;
  }

  /// `StatusLengthValidator` は書記素で数え、URL を 23 文字・メンションを
  /// ドメイン部なしへ短縮し、CW も同じ枠に含める (#1034)。
  @override
  PostLengthRule get postLengthRule => PostLengthRule.shortenedGraphemes;

  // 宛先は本文のメンションで決まる。一覧を送る口は無い。
  @override
  bool get directRecipientsAsIdList => false;
}

class MastodonAdapter extends DecentralizedBackendAdapter
    with
        FavoriteSupport,
        BookmarkSupport,
        ThreadMuteSupport,
        RepostMuteSupport,
        // 引用の一覧 (#1072)。Misskey には無いので Mastodon adapter だけが持つ。
        QuoteSupport,
        // サーバー側の投稿の既定 (#1210)。Misskey には今回は作らない。
        PostingDefaultsSupport,
        // ローカルのみ (#1440)。⚠ Akkoma 系のときだけ効く（[supportsLocalOnlyPosts]）。
        LocalOnlyPostSupport,
        // 絵文字リアクション (#1449)。⚠ Akkoma 系のときだけ効く（[supportsReactions]）。
        ReactionSupport,
        AnnouncementSupport,
        AnnouncementReactionSupport,
        // 年間まとめ（Wrapstodon）への導線 (#1467)。口が無いサーバー（古い
        // Mastodon・Akkoma）では状態が null になり、項目が出ない。
        AnnualReportSupport,
        FollowSupport,
        FollowRequestSupport,
        NotificationSupport,
        NotificationUnreadCountSupport,
        SearchSupport,
        // 検索の続き (#1202)。Misskey は続きの口が種別ごとに違うので未対応。
        SearchPagingSupport,
        // DM の会話の既読・削除 (#1206)。Misskey の DM は chat で別実装。
        ConversationSupport,
        CustomEmojiSupport,
        ListSupport,
        HashtagSupport,
        PollSupport,
        LoginSupport,
        StreamSupport,
        NotificationStreamSupport,
        MarkerSupport,
        ProfileEditSupport,
        ReportSupport,
        PinSupport,
        PushSubscriptionSupport,
        // プライバシーとつながりやすさ (#1375)。
        PrivacySettingsSupport,
        ScheduleSupport,
        CollectionsSupport,
        // プロフィールの掲載タグ (#1075)。Misskey には無い。
        FeaturedTagSupport,
        TimelineCacheSupport,
        MulukhiyaRepostSupport,
        TranslationSupport,
        // 更新履歴 (#1454) とドメインブロック (#1455)。
        EditHistorySupport,
        ServerBlockSupport,
        MediaUpdateSupport,
        FilterSupport,
        // アカウントの削除でトークンを取り消す (#1401)。
        TokenRevokeSupport {
  final MastodonClient client;

  /// 本線 TL の購読。キーごとに 1 本ずつソケットを張る (#1090)。
  ///
  /// ⚠ 以前は単数で持っており、2 本目の購読が 1 本目を黙って止めていた（B-1）。
  /// ⚠ `subscribe` フレームで 1 本に多重化する方式にはしていない（設計書 2-C）。
  /// 接続数が実測で問題になったら、呼び出し側を変えずにここだけ差し替えられる。
  final Map<String, MastodonStreaming> _streamings = {};

  /// 本線 TL の WebSocket を開く手段。**テスト用**（ローカルのサーバーへ向ける）。
  /// null なら実際に [host] へ接続する。
  WebSocketChannel Function(Uri uri)? timelineChannelFactory;
  MastodonNotificationStreaming? _notificationStreaming;
  bool _translationAvailable = false;

  /// 管理者ロール ID のセット（verify_credentials + モロヘイヤから学習）。
  final Set<String> _adminRoleIds = {};

  /// モロヘイヤの about API から取得した管理者ロール ID をマージする。
  void applyAdminRoleIds(List<String> ids) => _adminRoleIds.addAll(ids);

  @override
  final String host;

  @override
  final MastodonCapabilities capabilities = MastodonCapabilities();

  static const _scopes = ['read', 'write', 'follow', 'push'];

  /// Cached client credentials to reuse across login attempts.
  /// Set via [setCachedClientCredentials] before calling [startLogin].
  ClientSecretData? _cachedClientCredentials;

  /// Pre-set client credentials so [startLogin] can skip `POST /api/v1/apps`.
  void setCachedClientCredentials(ClientSecretData? credentials) {
    _cachedClientCredentials = credentials;
  }

  MastodonAdapter._(this.client, this.host);

  static Future<MastodonAdapter> create(String host) async {
    final client = MastodonClient(host);
    return MastodonAdapter._(client, host);
  }

  /// Detect which public timelines are available on this server.
  ///
  /// First tries Mastodon 4.5+ `timelines_access` from `/api/v2/instance`.
  /// Falls back to probing the public timeline API with 403 detection.
  Future<void> detectTimelineAvailability() async {
    var localEnabled = true;
    var federatedEnabled = true;

    try {
      // Try v2 instance API (Mastodon 4.5+).
      final instance = await client.getInstanceV2();
      final config = instance['configuration'] as Map<String, dynamic>?;
      final statuses = config?['statuses'] as Map<String, dynamic>?;
      final maxCharacters = statuses?['max_characters'];
      if (maxCharacters is int) {
        capabilities.maxPostContentLength = maxCharacters;
      } else {
        // ⚠ v2 が 200 でも上限を欠くサーバーがありうる（#1396）。そのときは
        // v1 を見る（Akkoma 3.20 は v2 が 404 なので下の catch 側を通る）。
        await _detectMaxCharactersFromV1();
      }
      final translation = config?['translation'] as Map<String, dynamic>?;
      _translationAvailable = translation?['enabled'] as bool? ?? false;
      final access = config?['timelines_access'] as Map<String, dynamic>?;
      if (access != null) {
        final liveFeeds = access['live_feeds'] as Map<String, dynamic>?;
        if (liveFeeds != null) {
          localEnabled = liveFeeds['local'] != 'disabled';
          federatedEnabled = liveFeeds['remote'] != 'disabled';
        }
      } else {
        // No timelines_access field — fall back to probing.
        localEnabled = await client.probePublicTimeline(local: true);
        federatedEnabled = await client.probePublicTimeline();
      }
    } catch (_) {
      // v2 instance API failed — fall back to probing.
      await _detectMaxCharactersFromV1();
      try {
        localEnabled = await client.probePublicTimeline(local: true);
        federatedEnabled = await client.probePublicTimeline();
      } catch (_) {
        // Probing also failed; keep defaults.
      }
    }

    capabilities.supportedTimelines = {
      TimelineType.home,
      if (localEnabled) TimelineType.local,
      if (federatedEnabled) TimelineType.federated,
      // リモートのみは連合と同じ設定（`live_feeds.remote`）に従う (#1278)。
      if (federatedEnabled) TimelineType.remote,
      TimelineType.directMessages,
    };
  }

  /// `/api/v2/instance` が無いサーバー（Akkoma などの Pleroma 系・#1287）の
  /// 投稿の上限を `/api/v1/instance` から読む。
  ///
  /// Mastodon の v1 は `configuration.statuses.max_characters`、Pleroma 系は
  /// `max_toot_chars` に出す（Akkoma 3.20 は後者だけ・既定 5000）。⚠ 読めなければ
  /// 既定の 500 のまま（上限は付加情報なので、ここで TL の判定を壊さない）。
  Future<void> _detectMaxCharactersFromV1() async {
    try {
      final instance = await client.getInstanceV1();
      final config = instance['configuration'] as Map<String, dynamic>?;
      final statuses = config?['statuses'] as Map<String, dynamic>?;
      final maxCharacters =
          statuses?['max_characters'] ?? instance['max_toot_chars'];
      if (maxCharacters is int) {
        capabilities.maxPostContentLength = maxCharacters;
      }
    } catch (_) {
      // v1 も読めなければ既定値のまま。
    }
  }

  // BackendAdapter

  @override
  FutureOr<void> applySecrets(
    ClientSecretData? clientSecret,
    UserSecret userSecret,
  ) {
    client.setAccessToken(userSecret.accessToken);
  }

  /// verify_credentials のレスポンスから管理者ロール ID を学習する。
  void _learnAdminRoles(MastodonAccount account) {
    // verify_credentials の role（単数形）に permissions が含まれる。
    final role = account.role;
    if (role != null) {
      final perms = int.tryParse(role['permissions']?.toString() ?? '') ?? 0;
      if ((perms & 0x1) != 0) {
        _adminRoleIds.add(role['id']?.toString() ?? '');
      }
    }
  }

  /// Akkoma のフィルター (#1444)。投稿を変換するとき本文と照らす。
  ///
  /// ⚠ Akkoma はサーバーが当てない（`filtered` を返さない）。本家 Mastodon は v2 の
  /// `filtered` で届くので空のまま。⚠ adapter ごとに持つ（同じサーバーの別の
  /// アカウントのフィルターを混ぜない）。
  List<AkkomaV1Filter> _clientFilters = const [];

  /// 自分のアカウントの id (#1463)。自分の投稿にフィルターを当てないために、
  /// 投稿を変換するとき渡す。⚠ [getMyself] とログインで覚える（どちらも
  /// タイムラインより先に通る）。覚える前（null）は従来どおり当てる。
  String? _selfAccountId;

  /// 投稿を capsicum の形へ変換する (#1461)。
  ///
  /// ⚠⚠ **投稿の変換はここを通す。**以前は `toCapsicum(host, adminRoleIds:,
  /// clientFilters:)` を約 30 か所で手で渡していて、v2.17 で `clientFilters` の
  /// 渡し漏れが 3 か所あった（e898b3bd）。変換に要る値を足すときは、ここだけ直す。
  /// ⚠ 通知（v1 / 束ねた v2）とストリーミングは別の口から渡している。
  Post _toPost(MastodonStatus status, {bool pinned = false}) =>
      status.toCapsicum(
        host,
        pinned: pinned,
        adminRoleIds: _adminRoleIds,
        clientFilters: _clientFilters,
        selfAccountId: _selfAccountId,
      );

  /// このセッションでフィルターを読めたか (#1444)。
  bool _clientFiltersLoaded = false;

  /// v1 のフィルターの読み込みの最後の失敗（成功したら null）。⚠ backends からは
  /// Sentry を呼べないので、復元する側・保存する側が拾って記録する（v2.17 の
  /// リリース前レビュー）。
  Object? _clientFiltersError;
  Object? get clientFiltersError => _clientFiltersError;

  /// 単語フィルタの読み込みの最後の失敗 (#1471)。無い（404）は失敗ではない。
  /// 形が変わっていたら [AkkomaMuteWordsFormatException]。
  Object? _muteWordsError;
  Object? get muteWordsError => _muteWordsError;

  /// 自分の既定の公開範囲として `local` を受け取ったか（v2.17 のリリース前レビュー）。
  ///
  /// ⚠ `local` を返すのは Akkoma 系だけなので、NodeInfo の判別に失敗した起動でも
  /// Akkoma 系と読める。⚠ これが無いと、判別に失敗した回は既定の「ローカルのみ」が
  /// 落ちて**連合に出る**（投稿の既定の画面で保存すると、サーバーの既定まで公開に
  /// 書き換わる）。
  bool _sawLocalVisibility = false;

  /// Akkoma 系か。⚠ 判定は [knownSoftwareName]（メモリ上・起動ごとに probe）と
  /// [_sawLocalVisibility]。読めていなければ Mastodon として扱う。
  bool get _isAkkoma =>
      isAkkomaFamily(knownSoftwareName(host)) || _sawLocalVisibility;

  /// Akkoma のフィルターを読み直す (#1444)。⚠ 失敗しても投稿の表示は止めない
  /// （フィルターが効かないだけ・それまでと同じ）。
  Future<void> _loadClientFilters() async {
    if (!_isAkkoma) return;
    await _loadV1Filters();
    // ⚠ 単語フィルタは別に読む（片方の失敗でもう片方を止めない）。
    await _loadMuteWords();
  }

  /// v1 のフィルターの読み込みの世代 (#1471)。セッションの読み込みと、保存の後の
  /// 読み直しが重なったとき、後から着いた古い応答で作成前の一覧に戻さないため。
  int _v1FiltersEpoch = 0;

  /// v1 のフィルターだけを読み直す (#1471)。読めなければ前の値のまま。
  Future<void> _loadV1Filters() async {
    final epoch = ++_v1FiltersEpoch;
    try {
      final filters = await client.getAkkomaV1Filters();
      if (epoch != _v1FiltersEpoch) return;
      _v1Filters = filters;
      _clientFiltersLoaded = true;
      _clientFiltersError = null;
    } catch (e) {
      if (epoch != _v1FiltersEpoch) return;
      _clientFiltersError = e;
    }
    _combineClientFilters();
  }

  void _combineClientFilters() =>
      _clientFilters = [..._v1Filters, ..._muteWords];

  bool _muteWordsLoaded = false;

  /// 端末側でフィルターを当てているか (#1461)。Akkoma で、v1 のフィルターか
  /// 単語フィルタのどちらかを読めたとき true。
  ///
  /// ⚠ フィルターの画面の「表示に当てています」はこれで出す。以前は host の判定
  /// （Akkoma か）だけで出していて、読み込めていなくても「当てています」と出た。
  bool get appliesClientFilters =>
      _isAkkoma && (_clientFiltersLoaded || _muteWordsLoaded);

  /// akkoma-fe の「単語フィルタ」を読めて、表示に当てているか（v2.18 の
  /// リリース前レビュー）。
  ///
  /// ⚠⚠ フィルターの画面の「単語フィルタも当てています」はこれで出す。#1445 で
  /// 案内を移したときに「Akkoma か」だけの判定へ戻り、読めていなくても
  /// 「当てています」と出ていた（#1461 で直したものの退行）。
  @override
  bool get appliesMuteWords => _isAkkoma && _muteWordsLoaded;

  /// v1 のフィルター（`/api/v1/filters`・#1444）。
  List<AkkomaV1Filter> _v1Filters = const [];

  /// akkoma-fe の「単語フィルタ」（#1462）。
  List<AkkomaV1Filter> _muteWords = const [];

  /// 単語フィルタの読み込みの世代 (#1471・[_v1FiltersEpoch] と同じ理由)。
  int _muteWordsEpoch = 0;

  /// akkoma-fe の「単語フィルタ」を読む (#1462)。通信に失敗したら前の値を残す。
  Future<void> _loadMuteWords() async {
    final epoch = ++_muteWordsEpoch;
    List<AkkomaV1Filter>? words;
    Object? error;
    try {
      words = await _fetchMuteWords();
    } catch (e) {
      error = e;
    }
    if (epoch != _muteWordsEpoch) return;
    _muteWordsError = error;
    if (words != null) {
      _muteWords = words;
      _muteWordsLoaded = true;
    } else if (error == null || error is AkkomaMuteWordsFormatException) {
      // ⚠ どのプロファイルか分からない・形が違う ＝ 読めていない扱い（「当てて
      // います」と出さない・v2.18 のリリース前レビュー）。前の語も当てない。
      _muteWords = const [];
      _muteWordsLoaded = false;
    }
    _combineClientFilters();
  }

  /// 単語フィルタをサーバーから読む。どのプロファイルか決められなければ null。
  ///
  /// ⚠ プロファイルは `default` を読む。無ければ、プロファイルが 1 つしか無い
  /// ときだけそれを読む（2026-12-12 pooza）。どれを使うかはブラウザごとに決まって
  /// いて、capsicum からは分からない。
  Future<List<AkkomaV1Filter>?> _fetchMuteWords() async {
    try {
      return parseAkkomaMuteWords(
        await client.getAkkomaFrontendSettingsProfile('default'),
      );
    } on DioException catch (e) {
      if (e.response?.statusCode != 404) rethrow;
    }
    final List<String> names;
    try {
      names = await client.listAkkomaFrontendSettingsProfiles();
    } on DioException catch (e) {
      // 設定プロファイルの口が無い。失敗ではない。
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
    if (names.length != 1) return null;
    return parseAkkomaMuteWords(
      await client.getAkkomaFrontendSettingsProfile(names.single),
    );
  }

  /// まだ読めていなければ、フィルターを読む (#1444)。
  ///
  /// ⚠⚠ **起動時の復元は、サーバーの判別（probe）が済んでから呼ぶこと**
  /// （v2.17 のリリース前レビュー 🔴）。復元は [getMyself] と probe を並列に
  /// 走らせるので、[getMyself] の中の読み込みは、たいてい判別より先に来て
  /// Akkoma と分からずに抜ける。ログインのときは先に probe するので起きない。
  Future<void> ensureClientFilters() async {
    if (_clientFiltersLoaded) return;
    await _loadClientFilters();
  }

  @override
  Future<User> getMyself() async {
    final account = await client.verifyCredentials();
    _learnAdminRoles(account);
    _selfAccountId = account.id;
    final user = account.toCapsicum(host, adminRoleIds: _adminRoleIds);
    if (user.defaultLocalOnly) _sawLocalVisibility = true;
    // ⚠ セッションの開始（と自分の取り直し）で読む。タイムラインより先に呼ばれる。
    // ⚠ 起動時の復元では判別が間に合わないことがある → [ensureClientFilters]。
    await _loadClientFilters();
    return user;
  }

  @override
  Future<User?> getUser(String username, [String? remoteHost]) async {
    final acct = remoteHost != null ? '$username@$remoteHost' : username;
    final account = await client.lookupAccount(acct);
    return account?.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  @override
  Future<User> getUserById(String id) async {
    final account = await client.getAccount(id);
    return account.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  Future<List<Post>> getUserPosts(
    String id, {
    String? maxId,
    bool? onlyMedia,
    bool? excludeReplies,
  }) async {
    final statuses = await client.getAccountStatuses(
      id,
      maxId: maxId,
      limit: 20,
      onlyMedia: onlyMedia,
      excludeReplies: excludeReplies,
    );
    return _safeConvert(statuses, (s) => _toPost(s), (s) => s.id).results;
  }

  @override
  Future<List<FeaturedTag>> getFeaturedTags(String accountId) async {
    final tags = await client.getFeaturedTags(accountId);
    return tags.map((t) => t.toCapsicum()).toList();
  }

  @override
  Future<FeaturedTag> featureTag(String name) async =>
      (await client.createFeaturedTag(name)).toCapsicum();

  @override
  Future<void> unfeatureTag(String id) => client.deleteFeaturedTag(id);

  @override
  Future<List<String>> getFeaturedTagSuggestions() async {
    final tags = await client.getFeaturedTagSuggestions();
    return [
      for (final t in tags)
        if (!t.featuring) t.name,
    ];
  }

  Future<List<Post>> getPinnedPosts(String id) async {
    final statuses = await client.getAccountStatuses(id, pinned: true);
    return _safeConvert(
      statuses,
      (s) => _toPost(s, pinned: true),
      (s) => s.id,
    ).results;
  }

  /// モロヘイヤの再投稿レスポンスは `POST /api/v1/statuses` と同じ形で、
  /// **トップレベルがそのまま status**（mulukhiya#4491）。
  @override
  Post? parseRepostedPost(Map<String, dynamic> json) {
    try {
      return _toPost(MastodonStatus.fromJson(json));
    } catch (_) {
      // 版差で形が違っても、サーバー側では再投稿は成功している。素通しして
      // streaming / リフレッシュに委ねる。
      return null;
    }
  }

  @override
  Future<Post?> postStatus(PostDraft draft) async {
    if (draft.scheduledAt != null) {
      await client.scheduleStatus(
        status: draft.content ?? '',
        visibility: mastodonVisibilityToSend(
          draft.scope,
          localOnly: draft.localOnly && supportsLocalOnlyPosts,
        ),
        scheduledAt: draft.scheduledAt!.toUtc().toIso8601String(),
        inReplyToId: draft.inReplyToId,
        quoteId: draft.quoteId,
        spoilerText: draft.spoilerText,
        mediaIds: draft.mediaIds.isNotEmpty ? draft.mediaIds : null,
        // ⚠ false を送るのは「既定を読めた」ときだけ (#1194)。常に送ると、
        // source を返さないサーバーで「サーバー既定に任せる」が壊れる。
        sensitive: draft.sensitive
            ? true
            : (draft.sensitiveExplicit ? false : null),
        language: draft.language,
        quoteApprovalPolicy: draft.quoteApprovalPolicy,
        extraHeaders: draft.skipMulukhiya ? {'X-Mulukhiya': 'capsicum'} : null,
      );
      return null;
    }
    try {
      final status = await client.postStatus(
        status: draft.content ?? '',
        visibility: mastodonVisibilityToSend(
          draft.scope,
          localOnly: draft.localOnly && supportsLocalOnlyPosts,
        ),
        inReplyToId: draft.inReplyToId,
        quoteId: draft.quoteId,
        spoilerText: draft.spoilerText,
        mediaIds: draft.mediaIds.isNotEmpty ? draft.mediaIds : null,
        // ⚠ false を送るのは「既定を読めた」ときだけ (#1194)。常に送ると、
        // source を返さないサーバーで「サーバー既定に任せる」が壊れる。
        sensitive: draft.sensitive
            ? true
            : (draft.sensitiveExplicit ? false : null),
        language: draft.language,
        pollOptions: draft.pollOptions,
        pollExpiresIn: draft.pollExpiresIn,
        pollMultiple: draft.pollMultiple ? true : null,
        pollHideTotals: draft.pollHideTotals ? true : null,
        quoteApprovalPolicy: draft.quoteApprovalPolicy,
        extraHeaders: draft.skipMulukhiya ? {'X-Mulukhiya': 'capsicum'} : null,
      );
      return _toPost(status);
    } on DioException {
      rethrow;
    } catch (_) {
      // The mulukhiya proxy may rewrite the response (e.g. NowPlaying
      // handler), making it unparseable. The post itself succeeded.
      return null;
    }
  }

  @override
  Future<List<ScheduledPost>> getScheduledPosts() async {
    // ⚠ **全件を読み切る** (#1202)。素の 1 回だと 20 件で黙って切れる。
    // サーバーは予約投稿の総数を 300 件に制限している
    // （`ScheduledStatus::TOTAL_LIMIT`）ので、40 件ずつなら 8 回で終わる。
    // 回数の上限は、`Link` が同じ `max_id` を返し続けた場合の歯止め。
    final posts = <ScheduledPost>[];
    String? maxId;
    for (var page = 0; page < _scheduledMaxPages; page++) {
      final result = await client.getScheduledStatuses(
        maxId: maxId,
        limit: _scheduledPageSize,
      );
      posts.addAll(result.posts);
      final next = result.nextMaxId;
      if (next == null || next == maxId) break;
      maxId = next;
    }
    return posts;
  }

  static const _scheduledPageSize = 40;
  static const _scheduledMaxPages = 10;

  @override
  Future<void> cancelScheduledPost(String id) async {
    await client.deleteScheduledStatus(id);
  }

  @override
  Future<void> rescheduleScheduledPost(String id, DateTime scheduledAt) async {
    await client.updateScheduledStatusTime(id, scheduledAt);
  }

  @override
  Future<void> deletePost(String id) async {
    await client.deleteStatus(id);
  }

  // ConversationSupport

  /// DM 一覧で取得した投稿 id → その会話 (#1206)。
  ///
  /// ⚠ **投稿のモデルに持たせない理由**は [ConversationSupport.conversationOf]。
  /// DM 一覧を取得するたびに上書きするので、未読は最後に取得した時点の値。
  final Map<String, ConversationRef> _conversations = {};

  @override
  ConversationRef? conversationOf(String postId) => _conversations[postId];

  @override
  Future<void> markConversationRead(String conversationId) async {
    await client.markConversationRead(conversationId);
    // ⚠ 手元も既読へ倒す。倒さないと、同じ DM を開くたびに呼び直す。
    _conversations.updateAll(
      (_, ref) => ref.id == conversationId
          ? ConversationRef(id: ref.id, unread: false)
          : ref,
    );
  }

  @override
  Future<void> deleteConversation(String conversationId) async {
    await client.deleteConversation(conversationId);
    _conversations.removeWhere((_, ref) => ref.id == conversationId);
  }

  @override
  Future<TimelineResponse> getTimeline(
    TimelineType type, {
    TimelineQuery? query,
  }) async {
    // DM の一覧は会話の列だが、カーソル（max_id）は**会話の最後の投稿の id**
    // (#1266)。会話の id を送ると空が返るので、client が返す nextMaxId を使う。
    if (type == TimelineType.directMessages) {
      final result = await client.getConversations(
        maxId: query?.maxId,
        sinceId: query?.sinceId,
        limit: query?.limit,
      );
      for (final c in result.conversations) {
        _conversations[c.lastStatusId] = ConversationRef(
          id: c.id,
          unread: c.unread,
        );
      }
      final converted = _safeConvert(
        result.statuses,
        (s) => _toPost(s),
        (s) => s.id,
      );
      return TimelineResponse(
        posts: converted.results,
        rawCount: result.rawCount,
        rawLastId: result.nextMaxId,
        skippedPosts: converted.skipped,
      );
    }

    final statuses = switch (type) {
      TimelineType.home => await client.getHomeTimeline(
        maxId: query?.maxId,
        sinceId: query?.sinceId,
        minId: query?.minId,
        limit: query?.limit,
      ),
      TimelineType.local => await client.getPublicTimeline(
        local: true,
        maxId: query?.maxId,
        sinceId: query?.sinceId,
        limit: query?.limit,
      ),
      TimelineType.federated => await client.getPublicTimeline(
        maxId: query?.maxId,
        sinceId: query?.sinceId,
        limit: query?.limit,
      ),
      TimelineType.remote => await client.getPublicTimeline(
        remote: true,
        maxId: query?.maxId,
        sinceId: query?.sinceId,
        limit: query?.limit,
      ),
      _ => throw UnimplementedError('Timeline type $type not supported'),
    };
    final converted = _safeConvert(
      statuses,
      (s) => _toPost(s),
      (s) => s.id,
      toRaw: (s) => s.toJson(),
    );
    return TimelineResponse(
      posts: converted.results,
      rawCount: converted.rawCount,
      rawLastId: converted.rawLastId,
      skippedPosts: converted.skipped,
      rawJson: converted.raws,
    );
  }

  @override
  List<Post> decodeCachedPosts(List<Map<String, dynamic>> raw) {
    // 壊れた要素は捨てる。キャッシュは先出しの表示でしかなく、直後に REST の
    // 結果で置き換わるため、1 件でも読めれば得になる (#890)。
    return _safeConvert(
      raw,
      (json) => _toPost(MastodonStatus.fromJson(json)),
      (json) => '${json['id']}',
    ).results;
  }

  @override
  Future<Post> getPostById(String id) async {
    final status = await client.getStatus(id);
    return _toPost(status);
  }

  @override
  Future<List<Post>> getThread(String postId) async {
    final ctx = await client.getStatusContext(postId);
    final target = await client.getStatus(postId);
    return [
      ...ctx.ancestors.map((s) => _toPost(s)),
      _toPost(target),
      ...ctx.descendants.map((s) => _toPost(s)),
    ];
  }

  @override
  Future<Post> repeatPost(String id, {PostScope? visibility}) async {
    final status = await client.reblogStatus(
      id,
      visibility: visibility != null
          ? mastodonVisibilityRosetta.entries
                .firstWhere((e) => e.value == visibility)
                .key
          : null,
    );
    final post = _toPost(status);
    return post.reblog ?? post;
  }

  @override
  Future<void> unrepeatPost(Post post) async {
    // Mastodon の /unreblog は「元 status の id」を要求する。
    // post が自分のブースト status の場合は post.reblog に元 status が入る。
    final originalId = post.reblog?.id ?? post.id;
    await client.unreblogStatus(originalId);
  }

  @override
  Future<Instance> getInstance() async {
    final foundedAt = await _fetchFoundedAt();
    try {
      return _parseInstanceV2(
        await client.getInstanceV2(),
        foundedAt: foundedAt,
      );
    } on DioException {
      return _parseInstanceV1(
        await client.getInstanceV1(),
        foundedAt: foundedAt,
      );
    }
  }

  /// 設立日 = 最初に作られたアカウント `accounts/1` の作成日 (#815 サーバー情報)。
  ///
  /// Mastodon のアカウント id は **2021-03 の timestamp_id 移行より前は連番**
  /// だったため、それ以前に開設された鯖には id=1（＝最初のローカルアカウント）が
  /// 残っており、その created_at が真の設立日になる（管理者が創立者と異なる 2 代目
  /// 管理人の鯖でも accounts/1 なら正しく取れる）。移行後に作られたアカウントは
  /// snowflake（大きな整数）id になるため、**近年フレッシュに開設された鯖では
  /// id=1 が存在せず 404** になる。その場合や凍結/削除時は null を返し、parse 側で
  /// contact_account（管理者・新規個人鯖では創立者と一致しがち）の作成日に
  /// フォールバックする。リモート（管理者権限なし）から「最古アカウント」を確実に
  /// 引く公開 API は無いため、これが実用的な最善。
  Future<DateTime?> _fetchFoundedAt() async {
    try {
      return (await client.getAccount('1')).createdAt;
    } catch (_) {
      // 設立日は付加情報。id=1 が無い(snowflake 世代)/凍結/削除でも
      // getInstance 本体を壊さない。
      return null;
    }
  }

  Instance _parseInstanceV2(Map<String, dynamic> data, {DateTime? foundedAt}) {
    final contact = data['contact'] as Map<String, dynamic>? ?? {};
    final config = data['configuration'] as Map<String, dynamic>? ?? {};
    final urls = config['urls'] as Map<String, dynamic>? ?? {};
    final media = config['media_attachments'] as Map<String, dynamic>? ?? {};
    final accountData = contact['account'] as Map<String, dynamic>?;
    User? contactAccount;
    if (accountData != null) {
      contactAccount = MastodonAccount.fromJson(
        accountData,
      ).toCapsicum(host, adminRoleIds: _adminRoleIds);
    }
    final rulesRaw = data['rules'] as List<dynamic>? ?? [];
    final rules = rulesRaw
        .map((r) => (r as Map<String, dynamic>)['text'] as String? ?? '')
        .where((t) => t.isNotEmpty)
        .toList();
    return Instance(
      name: data['title'] as String? ?? host,
      description: data['description'] as String?,
      iconUrl: _extractIconUrl(data),
      version: data['version'] as String?,
      themeColor:
          (config['accent_color'] as String?) ??
          (data['accent_color'] as String?),
      contactEmail: contact['email'] as String?,
      contactAccount: contactAccount,
      rules: rules,
      privacyPolicyUrl: 'https://$host/privacy-policy',
      statusUrl: urls['status'] as String?,
      foundedAt: foundedAt ?? contactAccount?.createdAt,
      imageSizeLimit: (media['image_size_limit'] as num?)?.toInt(),
      videoSizeLimit: (media['video_size_limit'] as num?)?.toInt(),
      audioSizeLimit: (media['audio_size_limit'] as num?)?.toInt(),
    );
  }

  Instance _parseInstanceV1(Map<String, dynamic> data, {DateTime? foundedAt}) {
    final contactData = data['contact_account'] as Map<String, dynamic>?;
    User? contactAccount;
    if (contactData != null) {
      contactAccount = MastodonAccount.fromJson(
        contactData,
      ).toCapsicum(host, adminRoleIds: _adminRoleIds);
    }
    final rulesRaw = data['rules'] as List<dynamic>? ?? [];
    final rules = rulesRaw
        .map((r) => (r as Map<String, dynamic>)['text'] as String? ?? '')
        .where((t) => t.isNotEmpty)
        .toList();

    return Instance(
      name: data['title'] as String? ?? host,
      description: data['description'] as String?,
      version: data['version'] as String?,
      contactEmail: data['email'] as String?,
      contactAccount: contactAccount,
      rules: rules,
      privacyPolicyUrl: 'https://$host/privacy-policy',
      foundedAt: foundedAt ?? contactAccount?.createdAt,
    );
  }

  String? _extractIconUrl(Map<String, dynamic> v2Data) {
    final icon = v2Data['icon'];
    if (icon is List && icon.isNotEmpty) {
      return (icon.first as Map<String, dynamic>)['src'] as String?;
    }
    if (icon is Map<String, dynamic>) {
      return icon['src'] as String?;
    }
    final thumbnail = v2Data['thumbnail'] as Map<String, dynamic>?;
    return thumbnail?['url'] as String?;
  }

  @override
  Future<Attachment> uploadAttachment(AttachmentDraft draft) async {
    var media = await client.uploadMedia(
      draft.filePath,
      mimeType: draft.mimeType,
    );
    if (draft.description != null && draft.description!.isNotEmpty) {
      media = await client.updateMedia(
        media.id,
        description: draft.description,
      );
    }
    return media.toCapsicum();
  }

  // LoginSupport

  @override
  Future<LoginResult> startLogin(
    ApplicationInfo application, {
    bool forceLogin = true,
  }) async {
    try {
      String clientId;
      String clientSecret;

      final cached = _cachedClientCredentials;
      if (cached != null) {
        clientId = cached.clientId;
        clientSecret = cached.clientSecret;
      } else {
        // Register with both the custom scheme and OOB redirect URIs so
        // the OOB fallback can reuse the same client credentials.
        final redirectUris = [
          application.redirectUri.toString(),
          'urn:ietf:wg:oauth:2.0:oob',
        ].join('\n');
        final app = await client.createApplication(
          clientName: application.name,
          redirectUris: redirectUris,
          scopes: _scopes.join(' '),
          website: application.website?.toString(),
        );
        clientId = app.clientId!;
        clientSecret = app.clientSecret!;
      }

      // PKCE + state (#790)。loopback / カスタムスキーム callback への認可コード
      // 注入（同一端末の別アプリ/ページによる login-CSRF）を防ぐ。verifier は
      // extra に退避し token 交換で送る。state は callback 照合用に持ち回る。
      final pkce = OAuthPkceParams.generate();

      final authUrl = Uri.https(host, '/oauth/authorize', {
        'response_type': 'code',
        'client_id': clientId,
        'redirect_uri': application.redirectUri.toString(),
        'scope': _scopes.join(' '),
        // ⚠ **付けるとブラウザのセッションを無視してログインを強制する** (#1109)。
        // 認可待ちの keep-alive は約 3 分で打ち切られる（#1108）ので、パスワード
        // マネージャや 2FA の往復をそのぶん強制することになる。呼び出し側が
        // 「このサーバーに既にアカウントを持っているか」で切り替える。
        if (forceLogin) 'force_login': 'true',
        'state': pkce.state,
        'code_challenge': pkce.codeChallenge,
        'code_challenge_method': OAuthPkceParams.codeChallengeMethod,
      });

      return LoginNeedsOAuth(
        authorizationUrl: authUrl,
        extra: {
          'client_id': clientId,
          'client_secret': clientSecret,
          'redirect_uri': application.redirectUri.toString(),
          'scopes': _scopes.join(' '),
          'state': pkce.state,
          'code_verifier': pkce.codeVerifier,
        },
      );
    } on DioException catch (e, s) {
      if (e.response?.statusCode == 429) {
        return LoginFailure('サーバーのアクセス制限に達しました。しばらく待ってから再試行してください', s);
      }
      return LoginFailure(e, s);
    } catch (e, s) {
      return LoginFailure(e, s);
    }
  }

  @override
  Future<LoginResult> completeLogin(
    Uri callbackUri,
    Map<String, String> extra,
  ) async {
    try {
      // state 照合 (#790): 全プラットフォーム共通のバックストップ。startLogin で
      // 生成した state と callback の state が一致しなければ、別アプリ/別ページから
      // のコード注入（login-CSRF）とみなして token 交換に進まない。iOS カスタム
      // スキームや desktop の flutter_web_auth_2 経路（loopback server 側の照合が
      // 効かない経路）もここで守る。
      final expectedState = extra['state'];
      if (expectedState != null &&
          callbackUri.queryParameters['state'] != expectedState) {
        return LoginFailure(StateError('OAuth state mismatch'));
      }

      final code = callbackUri.queryParameters['code'];
      if (code == null) {
        return LoginFailure(StateError('No code in callback'));
      }

      final token = await client.getToken(
        grantType: 'authorization_code',
        clientId: extra['client_id']!,
        clientSecret: extra['client_secret']!,
        redirectUri: extra['redirect_uri']!,
        code: code,
        scope: extra['scopes'],
        codeVerifier: extra['code_verifier'],
      );

      client.setAccessToken(token.accessToken!);
      // 承認待ち・メール未確認は MastodonAccountNotFunctional になり、下の
      // catch で LoginFailure に包まれる (#1320)。
      final MastodonAccount account;
      try {
        account = await client.verifyCredentials(allowNonfunctional: true);
      } on MastodonAccountNotFunctional catch (e, st) {
        final revoke = await _revokeUnusableToken(e, token.accessToken!, extra);
        if (revoke == null) rethrow;
        // 無効にできたかを、画面の breadcrumb まで運ぶ (#1379)。
        Error.throwWithStackTrace(e.withTokenRevoke(revoke), st);
      }
      _learnAdminRoles(account);
      _selfAccountId = account.id;

      return LoginSuccess(
        userSecret: UserSecret(accessToken: token.accessToken!),
        clientSecret: ClientSecretData(
          clientId: extra['client_id']!,
          clientSecret: extra['client_secret']!,
        ),
        user: account.toCapsicum(host, adminRoleIds: _adminRoleIds),
      );
    } catch (e, s) {
      return LoginFailure(e, s);
    }
  }

  /// ログインを止めたときに、発行したばかりのトークンを無効にする (#1372)。
  /// 端末には保存しないが、放っておくとログインを試すたびにサーバーに使える
  /// トークンが 1 本ずつ残る。
  ///
  /// ⚠⚠ **メール未確認・承認待ちに限る。**この 2 つは一度もログインできていない
  /// 状態なので、同じトークンで動いているセッションが無い。凍結・ログイン停止
  /// （4.7 以前は区別できず `login_disabled`）は、ログイン済みのアカウントが後から
  /// そうなった場合があり、client_id を使い回しているので `reuse_access_token`
  /// で**手元のセッションと同じトークン**が返っていることがある。そちらは従来
  /// どおり残す。
  ///
  /// 失敗は握りつぶす（ログインを止めた理由のほうを利用者へ出す）。⚠ 結果は
  /// 返す（[MastodonAccountNotFunctional.tokenRevoke]・試さなかったら null）。
  Future<String?> _revokeUnusableToken(
    MastodonAccountNotFunctional e,
    String accessToken,
    Map<String, String> extra,
  ) async {
    if (!revokesTokenOn(e.errorCode)) return null;
    try {
      await client.revokeToken(
        clientId: extra['client_id']!,
        clientSecret: extra['client_secret']!,
        token: accessToken,
      );
      return MastodonAccountNotFunctional.tokenRevokeOk;
    } catch (_) {
      return MastodonAccountNotFunctional.tokenRevokeFailed;
    }
  }

  /// [_revokeUnusableToken] がトークンを無効にする状態か (#1372)。テスト用に
  /// 公開している。
  static bool revokesTokenOn(String errorCode) =>
      errorCode == MastodonAccountNotFunctional.pendingConfirmation ||
      errorCode == MastodonAccountNotFunctional.pendingApproval;

  // TokenRevokeSupport (#1401)

  /// アカウントを削除したときに、トークンを `/oauth/revoke` で取り消す。
  ///
  /// ⚠ #1372 で取り消しを絞った理由（凍結などは手元のセッションと同じトークン
  /// でありうる）は、ここには当たらない。削除は手元から消す前提で、同じ
  /// `@user@host` のオフライン保持も同時に消える。Akkoma も同じ口で通る。
  @override
  Future<void> revokeOwnToken(
    UserSecret userSecret, {
    ClientSecretData? clientSecret,
  }) async {
    if (clientSecret == null) return;
    await client.revokeToken(
      clientId: clientSecret.clientId,
      clientSecret: clientSecret.clientSecret,
      token: userSecret.accessToken,
    );
  }

  // FavoriteSupport

  @override
  Future<Post> favoritePost(String id) async {
    final status = await client.favouriteStatus(id);
    return _toPost(status);
  }

  @override
  Future<Post> unfavoritePost(String id) async {
    final status = await client.unfavouriteStatus(id);
    return _toPost(status);
  }

  @override
  Future<({List<Post> posts, String? nextCursor})> getFavorites({
    TimelineQuery? query,
  }) async {
    final result = await client.getFavourites(
      maxId: query?.maxId,
      limit: query?.limit,
    );
    return (
      posts: _safeConvert(
        result.statuses,
        (s) => _toPost(s),
        (s) => s.id,
      ).results,
      nextCursor: result.nextMaxId,
    );
  }

  @override
  Future<Post> revokeQuote({
    required String quotedPostId,
    required String quotingPostId,
  }) async {
    final status = await client.revokeQuote(quotedPostId, quotingPostId);
    return _toPost(status);
  }

  @override
  Future<Post> setQuoteApprovalPolicy(String postId, String policy) async {
    final status = await client.updateInteractionPolicy(
      postId,
      quoteApprovalPolicy: policy,
    );
    return _toPost(status);
  }

  @override
  Future<({List<Post> posts, String? nextCursor})> getQuotesOf(
    String postId, {
    TimelineQuery? query,
  }) async {
    final result = await client.getQuotes(
      postId,
      maxId: query?.maxId,
      limit: query?.limit,
    );
    return (
      posts: _safeConvert(
        result.statuses,
        (s) => _toPost(s),
        (s) => s.id,
      ).results,
      nextCursor: result.nextMaxId,
    );
  }

  // BookmarkSupport

  @override
  Future<Post> bookmarkPost(String id) async {
    final status = await client.bookmarkStatus(id);
    return _toPost(status);
  }

  @override
  Future<Post> unbookmarkPost(String id) async {
    final status = await client.unbookmarkStatus(id);
    return _toPost(status);
  }

  // ThreadMuteSupport (#1208)

  @override
  Future<Post> muteThread(String postId) async {
    final status = await client.muteConversation(postId);
    return _toPost(status);
  }

  @override
  Future<Post> unmuteThread(String postId) async {
    final status = await client.unmuteConversation(postId);
    return _toPost(status);
  }

  @override
  Future<bool> isThreadMuted(String postId) async =>
      (await client.getStatus(postId)).muted ?? false;

  // PinSupport

  @override
  Future<Post> pinPost(String id) async {
    final status = await client.pinStatus(id);
    return _toPost(status);
  }

  @override
  Future<Post> unpinPost(String id) async {
    final status = await client.unpinStatus(id);
    return _toPost(status);
  }

  @override
  Future<List<Post>> getBookmarks({TimelineQuery? query}) async {
    final statuses = await client.getBookmarks(
      maxId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
    );
    return _safeConvert(statuses, (s) => _toPost(s), (s) => s.id).results;
  }

  // AnnouncementSupport

  @override
  Future<List<Announcement>> getAnnouncements() async {
    final announcements = await client.getAnnouncements();
    return announcements.reversed.map((a) => a.toCapsicum()).toList();
  }

  @override
  Future<void> dismissAnnouncement(String id) => client.dismissAnnouncement(id);

  @override
  Future<void> addAnnouncementReaction(String id, String name) =>
      client.putAnnouncementReaction(id, name);

  @override
  Future<void> removeAnnouncementReaction(String id, String name) =>
      client.deleteAnnouncementReaction(id, name);

  // AnnualReportSupport (#1467)

  @override
  Future<AnnualReportState?> getAnnualReportState(int year) async {
    final String? raw;
    try {
      raw = await client.getAnnualReportState(year);
    } on DioException catch (e) {
      // ⚠ 口が無い・使えないと読むのは 4xx の決まった値と 501 だけ（古い
      // Mastodon・Akkoma は 404）。401 / 429 / 5xx は一時的な失敗なので投げる。
      final status = e.response?.statusCode;
      if (status == 400 ||
          status == 403 ||
          status == 404 ||
          status == 422 ||
          status == 501) {
        return null;
      }
      rethrow;
    }
    return switch (raw) {
      'available' => AnnualReportState.available,
      'eligible' => AnnualReportState.eligible,
      'generating' => AnnualReportState.generating,
      'ineligible' => AnnualReportState.ineligible,
      // 知らない値（将来の追加）は出さない側に倒す。
      _ => null,
    };
  }

  @override
  Future<void> generateAnnualReport(int year) =>
      client.generateAnnualReport(year);

  @override
  Future<Uri?> getAnnualReportShareUrl(int year) async {
    final raw = await client.getAnnualReportShareUrl(year);
    if (raw == null || raw.isEmpty) return null;
    return Uri.tryParse(raw);
  }

  // FollowSupport

  @override
  Future<UserRelationship> getRelationship(String userId) async {
    final rels = await client.getRelationships([userId]);
    if (rels.isEmpty) return const UserRelationship();
    final r = rels.first;
    return UserRelationship(
      following: r['following'] as bool? ?? false,
      requested: r['requested'] as bool? ?? false,
      followedBy: r['followed_by'] as bool? ?? false,
      muting: r['muting'] as bool? ?? false,
      blocking: r['blocking'] as bool? ?? false,
      mutingExpiresAt: r['muting_expires_at'] is String
          ? DateTime.tryParse(r['muting_expires_at'] as String)
          : null,
      showingReposts: r['showing_reblogs'] as bool? ?? true,
    );
  }

  // RepostMuteSupport (#1245)

  @override
  bool get repostMuteRequiresFollow => true;

  @override
  Future<void> setShowReposts(String userId, {required bool show}) =>
      client.followAccount(userId, reblogs: show);

  @override
  Future<void> followUser(String id) => client.followAccount(id);

  @override
  Future<void> unfollowUser(String id) => client.unfollowAccount(id);

  /// ⚠ Mastodon は `unfollow` がリクエストの取り下げも兼ねる (#1400)。
  @override
  Future<void> cancelFollowRequest(String id) => client.unfollowAccount(id);

  @override
  Future<void> muteUser(String id, {Duration? duration}) =>
      client.muteAccount(id, duration: duration?.inSeconds);

  @override
  Future<void> unmuteUser(String id) => client.unmuteAccount(id);

  @override
  Future<void> blockUser(String id) => client.blockAccount(id);

  @override
  Future<void> unblockUser(String id) => client.unblockAccount(id);

  @override
  Future<({List<User> users, String? nextCursor})> getFollowers(
    String userId, {
    TimelineQuery? query,
  }) async {
    final result = await client.getAccountFollowers(
      userId,
      maxId: query?.maxId,
      limit: query?.limit,
    );
    return (
      users: result.accounts
          .map((a) => a.toCapsicum(client.host, adminRoleIds: _adminRoleIds))
          .toList(),
      nextCursor: result.nextMaxId,
    );
  }

  // FollowRequestSupport (#1040)

  @override
  Future<({List<User> users, String? nextCursor})> getFollowRequests({
    TimelineQuery? query,
  }) async {
    final result = await client.getFollowRequests(
      maxId: query?.maxId,
      limit: query?.limit,
    );
    return (
      users: result.accounts
          .map((a) => a.toCapsicum(client.host, adminRoleIds: _adminRoleIds))
          .toList(),
      nextCursor: result.nextMaxId,
    );
  }

  @override
  Future<void> authorizeFollowRequest(String userId) =>
      client.authorizeFollowRequest(userId);

  @override
  Future<void> rejectFollowRequest(String userId) =>
      client.rejectFollowRequest(userId);

  @override
  Future<({List<User> users, String? nextCursor})> getBlockedUsers({
    TimelineQuery? query,
  }) async {
    final result = await client.getBlocks(
      maxId: query?.maxId,
      limit: query?.limit,
    );
    return (
      users: result.accounts
          .map((a) => a.toCapsicum(client.host, adminRoleIds: _adminRoleIds))
          .toList(),
      nextCursor: result.nextMaxId,
    );
  }

  @override
  Future<({List<User> users, String? nextCursor})> getMutedUsers({
    TimelineQuery? query,
  }) async {
    // ⚠ **「一覧に出ない」ではなく「種別を出し分けられない」 (#1083-F)。**
    // `MutesController#paginated_mutes` は `hide_notifications` で絞っていない
    // （フォークのソースで確認）ので、**通知だけミュートした相手もここに出る**。
    // 出ないのは種別の情報のほうで、`MutedAccountSerializer` は
    // `mute_expires_at` しか足さない。
    //
    // ⚠ その `mute_expires_at` も capsicum は読んでいないので、**期限付き
    // ミュートが無期限と同じ見た目になる**。対応するなら Misskey の
    // `expiresAt` と対称に両方いっぺんに。
    final result = await client.getMutes(
      maxId: query?.maxId,
      limit: query?.limit,
    );
    return (
      users: result.accounts
          .map((a) => a.toCapsicum(client.host, adminRoleIds: _adminRoleIds))
          .toList(),
      nextCursor: result.nextMaxId,
    );
  }

  @override
  Future<({List<User> users, String? nextCursor})> getFollowing(
    String userId, {
    TimelineQuery? query,
  }) async {
    final result = await client.getAccountFollowing(
      userId,
      maxId: query?.maxId,
      limit: query?.limit,
    );
    return (
      users: result.accounts
          .map((a) => a.toCapsicum(client.host, adminRoleIds: _adminRoleIds))
          .toList(),
      nextCursor: result.nextMaxId,
    );
  }

  Future<({List<User> users, String? nextCursor})> getFavouritedBy(
    String postId, {
    TimelineQuery? query,
  }) async {
    final result = await client.getFavouritedBy(
      postId,
      maxId: query?.maxId,
      limit: query?.limit,
    );
    return (
      users: result.accounts
          .map((a) => a.toCapsicum(client.host, adminRoleIds: _adminRoleIds))
          .toList(),
      nextCursor: result.nextMaxId,
    );
  }

  Future<({List<User> users, String? nextCursor})> getRebloggedBy(
    String postId, {
    TimelineQuery? query,
  }) async {
    final result = await client.getRebloggedBy(
      postId,
      maxId: query?.maxId,
      limit: query?.limit,
    );
    return (
      users: result.accounts
          .map((a) => a.toCapsicum(client.host, adminRoleIds: _adminRoleIds))
          .toList(),
      nextCursor: result.nextMaxId,
    );
  }

  // NotificationSupport

  /// ⚠ 「リアクション」「引っ越し」は Akkoma のときだけ (#1449)。本家の Mastodon
  /// には無い。
  @override
  Set<NotificationType> get filterableNotificationTypes => _isAkkoma
      ? mastodonFilterableNotificationTypes
      : (mastodonFilterableNotificationTypes
          ..remove(NotificationType.reaction)
          ..remove(NotificationType.move));

  /// このサーバーに `GET /api/v2/notifications` が無いと分かったか (#1048)。
  ///
  /// ⚠ **ページごとに v2 を叩き直さない。**1 ページ目で 404 を踏んだら、以降は
  /// 最初から v1 で取る。立てっぱなしにしてよいのは、アダプタがアカウント
  /// 1 つ・サーバー 1 台に対応しているため（サーバーが更新されたら再ログイン
  /// までは v1 のまま、という保守側に倒れる）。
  bool _groupingUnsupported = false;

  @override
  Future<NotificationResponse> getNotifications({
    TimelineQuery? query,
    NotificationQuery? filter,
  }) async {
    final excludeTypes = <String>[
      for (final type in filter?.excludeTypes ?? const <NotificationType>{})
        ...mastodonNotificationWireNames(type),
    ];
    if ((filter?.grouped ?? false) && !_groupingUnsupported) {
      try {
        return await _getGroupedNotifications(
          query: query,
          excludeTypes: excludeTypes,
        );
      } on DioException catch (e) {
        // ⚠ **v2 が無いサーバーでは通知が丸ごと出なくなる**ので、必ず v1 へ
        // 落とす。Mastodon 4.3 未満と、v1 だけ実装した互換サーバーが該当する。
        // ⚠ 401 / 429 等は落とさない（認証切れやレート制限を「v2 が無い」と
        // 読むと、グループ表示が一度の失敗で永久に無効化される）。
        final status = e.response?.statusCode;
        if (status != 404 && status != 400 && status != 501) rethrow;
        _groupingUnsupported = true;
      } on MastodonGroupedNotificationsUnsupported {
        // ⚠ 200 で束ねた形（Map）以外が返った (#1251)。v2 のパスに別の形を返す
        // 互換サーバーで、「v2 が無い」と同じ扱いにする。
        _groupingUnsupported = true;
      }
    }
    // クライアント層（fromJson）で読めなかった要素 (#1251)。アダプター層の
    // `_safeConvert` が落としたぶんと合わせて返し、Sentry まで届ける。
    final unreadable = <SkippedPost>[];
    final notifications = await client.getNotifications(
      maxId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
      excludeTypes: excludeTypes,
      supportedTypes: mastodonSupportedNotificationTypes,
      skipped: unreadable,
    );
    final converted = _safeConvert(
      notifications,
      (n) => n.toCapsicum(
        host,
        adminRoleIds: _adminRoleIds,
        clientFilters: _clientFilters,
        selfAccountId: _selfAccountId,
      ),
      (n) => n.id,
    );
    return NotificationResponse(
      notifications: converted.results,
      rawCount: converted.rawCount,
      rawLastId: converted.rawLastId,
      skippedPosts: [...unreadable, ...converted.skipped],
    );
  }

  Future<NotificationResponse> _getGroupedNotifications({
    TimelineQuery? query,
    required List<String> excludeTypes,
  }) async {
    // クライアント層で読めなかった要素（グループ / アカウント / 投稿）(#1251)。
    final unreadable = <SkippedPost>[];
    final grouped = await client.getGroupedNotifications(
      maxId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
      excludeTypes: excludeTypes,
      supportedTypes: mastodonSupportedNotificationTypes,
      skipped: unreadable,
    );
    final accounts = {for (final a in grouped.accounts) a.id: a};
    final statuses = {for (final st in grouped.statuses) st.id: st};
    // ⚠ **参照先だけ欠けたグループは、黙って痩せる** (#1251)。`accounts[]` の
    // 1 件が読めないと顔ぶれから無言で外れ、`statuses[]` の 1 件が読めないと
    // 投稿なしの通知になる。グループ自体は出す（落とすより情報が残る）が、
    // 痩せたことは記録する。
    final thinned = <SkippedPost>[
      for (final g in grouped.notificationGroups)
        if (_missingReferences(g, accounts, statuses) case final missing?)
          SkippedPost(id: g.groupKey, error: missing),
    ];
    final converted = _safeConvert(
      grouped.notificationGroups,
      (g) => g.toCapsicum(
        host,
        accounts: accounts,
        statuses: statuses,
        adminRoleIds: _adminRoleIds,
        selfAccountId: _selfAccountId,
      ),
      // ⚠⚠ **次ページのカーソルはグループ内の最も古い通知 ID。**
      // `most_recent_notification_id` を渡すと、末尾のグループの古いぶんを
      // 読み飛ばす。`group_key` では辿れない（`max_id` は通知 ID を取る）。
      (g) => g.pageMinId ?? g.mostRecentNotificationId,
    );
    return NotificationResponse(
      notifications: converted.results,
      rawCount: converted.rawCount,
      rawLastId: converted.rawLastId,
      skippedPosts: [...unreadable, ...thinned, ...converted.skipped],
      // ⚠⚠ **グループ数と limit を比べてはいけない**理由は
      // [NotificationResponse.hasMore] の doc が正本。
      hasMore: grouped.notificationGroups.isNotEmpty,
    );
  }

  /// [group] が指しているのに応答に無いアカウント / 投稿があれば、その説明を返す
  /// (#1251)。揃っていれば null。⚠ id は載せない（件数だけ）。
  static String? _missingReferences(
    MastodonNotificationGroup group,
    Map<String, MastodonAccount> accounts,
    Map<String, MastodonStatus> statuses,
  ) {
    final missingAccounts = group.sampleAccountIds
        .where((id) => !accounts.containsKey(id))
        .length;
    final statusId = group.statusId;
    final missingStatus = statusId != null && !statuses.containsKey(statusId);
    if (missingAccounts == 0 && !missingStatus) return null;
    return 'notification group shown with missing references: '
        'accounts=$missingAccounts status=${missingStatus ? 1 : 0}';
  }

  @override
  Future<void> clearAllNotifications() => throw UnimplementedError();

  // NotificationUnreadCountSupport

  /// 未読数の口（`/api/v1/notifications/unread_count`）がこのサーバーに無いと
  /// 分かったら立てる (#1267)。Mastodon 4.3 未満と、実装していない互換サーバー。
  ///
  /// ⚠ **立てないと、バッジの更新のたび（30 秒ごと）に 404 を打ち続ける。**
  /// 立てっぱなしでよい理由は [_groupingUnsupported] と同じ（アダプタは
  /// アカウント 1 つ・サーバー 1 台。サーバーが更新されても、次に作り直される
  /// までは 0 のまま、という保守側に倒れる）。
  bool _unreadCountUnsupported = false;

  @override
  Future<int> getUnreadNotificationCount() async {
    if (_unreadCountUnsupported) return 0;
    try {
      return await client.getNotificationUnreadCount();
    } on DioException catch (e) {
      // ⚠ 「口が無い・使えない」と読むのは 404 / 501 / 400 だけ。401 / 429 / 5xx
      // は一時的な失敗で、ここで立てると未読数が二度と出なくなる。
      final status = e.response?.statusCode;
      if (status == 404 || status == 501) {
        _unreadCountUnsupported = true;
        return 0;
      }
      // ⚠ 400 は、口はあるのにこのサーバーが受け付けない（互換サーバー・
      // フォーク）。止めないと 30 秒ごとに打ち続けていた（#1370・10-29 から
      // Linux の記録に並んでいた）。どのサーバーかを呼び出し側が記録できるよう、
      // 最初の 1 回だけ投げる。
      if (status == 400) {
        _unreadCountUnsupported = true;
        throw NotificationUnreadCountUnavailable(status!);
      }
      rethrow;
    }
  }

  // SearchSupport

  @override
  Future<SearchResults> search(String query) async {
    final isUrl = Uri.tryParse(query)?.hasScheme ?? false;
    final data = await client.search(
      query,
      resolve: isUrl ? true : null,
      limit: searchPageSize,
    );
    return _searchResultsFrom(data);
  }

  SearchResults _searchResultsFrom(Map<String, dynamic> data) {
    final accounts = (data['accounts'] as List? ?? [])
        .map((e) => MastodonAccount.fromJson(e as Map<String, dynamic>))
        .map((a) => a.toCapsicum(host, adminRoleIds: _adminRoleIds))
        .toList();
    final statuses = (data['statuses'] as List? ?? [])
        .map((e) => MastodonStatus.fromJson(e as Map<String, dynamic>))
        .map((s) => _toPost(s))
        .toList();
    final hashtags = (data['hashtags'] as List? ?? [])
        .map((e) => (e as Map<String, dynamic>)['name'] as String)
        .toList();
    return SearchResults(users: accounts, posts: statuses, hashtags: hashtags);
  }

  // SearchPagingSupport

  @override
  int get searchPageSize => 20;

  @override
  Future<SearchResults> searchMore(
    String query,
    SearchKind kind, {
    required int offset,
  }) async {
    // ⚠ **`resolve` は送らない。**URL の解決は 1 件を返す操作で、続きが無い
    // （サーバーも offset が正のときは解決結果を混ぜない）。
    final data = await client.search(
      query,
      type: switch (kind) {
        SearchKind.users => 'accounts',
        SearchKind.posts => 'statuses',
        SearchKind.hashtags => 'hashtags',
      },
      limit: searchPageSize,
      offset: offset,
    );
    return _searchResultsFrom(data);
  }

  @override
  Future<List<User>> searchUsers(String query, {int? limit}) async {
    final accounts = await client.searchAccounts(query, limit: limit);
    return accounts
        .map((a) => a.toCapsicum(host, adminRoleIds: _adminRoleIds))
        .toList();
  }

  @override
  Future<List<String>> searchHashtags(String query, {int? limit}) async {
    final data = await client.search(query, type: 'hashtags', limit: limit);
    return (data['hashtags'] as List? ?? [])
        .map((e) => (e as Map<String, dynamic>)['name'] as String)
        .toList();
  }

  // CustomEmojiSupport

  @override
  Future<List<CustomEmoji>> getEmojis() async {
    // visible_in_picker フィルタは picker 側に閉じ込めて、ここでは全件返す。
    // shortcode 警告判定 / プレビュー / sabacan 探索は picker 非表示の絵文字も
    // 投稿に使えるため、フィルタ済みリストを共有すると #609 警告で false
    // positive が出ていた (#622)。
    final emojis = await client.getCustomEmojis();
    return emojis
        .map(
          (e) => CustomEmoji(
            shortcode: e['shortcode'] as String,
            url: (e['static_url'] as String?) ?? (e['url'] as String?) ?? '',
            category: e['category'] as String?,
            visibleInPicker: e['visible_in_picker'] != false,
            featured: e['featured'] == true,
          ),
        )
        .toList();
  }

  // CollectionsSupport (Mastodon 4.6, FEP-7aa9, #722 / #742)

  /// index 応答は adapter によって `{ "collections": [...] }` で包まれる場合と
  /// 素の List の場合があるため defensive にアンラップする。
  List<Map<String, dynamic>> _collectionMapList(Object? data) {
    if (data is List) return data.whereType<Map<String, dynamic>>().toList();
    if (data is Map<String, dynamic> && data['collections'] is List) {
      return (data['collections'] as List)
          .whereType<Map<String, dynamic>>()
          .toList();
    }
    return const [];
  }

  /// 単体応答は `{ "<key>": {...} }` で包まれることも素のオブジェクトのことも
  /// あるためアンラップする。
  Map<String, dynamic> _unwrapMap(Object? data, String key) {
    if (data is Map<String, dynamic>) {
      final inner = data[key];
      if (inner is Map<String, dynamic>) return inner;
      return data;
    }
    return const {};
  }

  CollectionItem _collectionItemFromMap(Map<String, dynamic> m) =>
      CollectionItem(
        id: m['id']?.toString() ?? '',
        state: collectionItemStateFromString(m['state'] as String?),
        accountId: m['account_id']?.toString(),
      );

  Collection _collectionFromMap(Map<String, dynamic> m) {
    final itemsRaw = m['items'];
    return Collection(
      id: m['id']?.toString() ?? '',
      name: m['name'] as String? ?? '',
      url: m['url'] as String?,
      itemCount: (m['item_count'] as num?)?.toInt(),
      description: m['description'] as String?,
      ownerAccountId: m['account_id']?.toString(),
      discoverable: m['discoverable'] as bool?,
      sensitive: m['sensitive'] as bool?,
      tagName: (m['tag'] as Map<String, dynamic>?)?['name'] as String?,
      items: itemsRaw is List
          ? itemsRaw
                .whereType<Map<String, dynamic>>()
                .map(_collectionItemFromMap)
                .toList()
          : const [],
    );
  }

  @override
  Future<CollectionPage> getAccountCollections(
    String accountId, {
    int? offset,
  }) async {
    final page = await client.getAccountCollections(accountId, offset: offset);
    return (
      collections: _collectionMapList(
        page.data,
      ).map(_collectionFromMap).toList(),
      nextOffset: page.nextOffset,
    );
  }

  @override
  Future<CollectionPage> getInCollections(
    String accountId, {
    int? offset,
  }) async {
    final page = await client.getInCollections(accountId, offset: offset);
    return (
      collections: _collectionMapList(
        page.data,
      ).map(_collectionFromMap).toList(),
      nextOffset: page.nextOffset,
    );
  }

  @override
  Future<CollectionDetail> getCollection(String id) async {
    final data = await client.getCollection(id);
    final collectionMap = data['collection'] as Map<String, dynamic>? ?? data;
    final accountsRaw = data['accounts'];
    final accounts = accountsRaw is List
        ? accountsRaw
              .whereType<Map<String, dynamic>>()
              .map(
                (a) => MastodonAccount.fromJson(
                  a,
                ).toCapsicum(host, adminRoleIds: _adminRoleIds),
              )
              .toList()
        : <User>[];
    return CollectionDetail(
      collection: _collectionFromMap(collectionMap),
      accounts: accounts,
    );
  }

  @override
  Future<Collection> createCollection({
    required String name,
    String? description,
    String? tagName,
    bool? discoverable,
    bool? sensitive,
    List<String> accountIds = const [],
  }) async {
    final body = <String, dynamic>{'name': name};
    if (description != null) body['description'] = description;
    if (tagName != null) body['tag_name'] = tagName;
    if (discoverable != null) body['discoverable'] = discoverable;
    if (sensitive != null) body['sensitive'] = sensitive;
    if (accountIds.isNotEmpty) body['account_ids'] = accountIds;
    final data = await client.createCollection(body);
    return _collectionFromMap(_unwrapMap(data, 'collection'));
  }

  @override
  Future<Collection> updateCollection(
    String id, {
    String? name,
    String? description,
    String? tagName,
    bool? discoverable,
    bool? sensitive,
  }) async {
    final body = <String, dynamic>{};
    if (name != null) body['name'] = name;
    if (description != null) body['description'] = description;
    if (tagName != null) body['tag_name'] = tagName;
    if (discoverable != null) body['discoverable'] = discoverable;
    if (sensitive != null) body['sensitive'] = sensitive;
    final data = await client.updateCollection(id, body);
    return _collectionFromMap(_unwrapMap(data, 'collection'));
  }

  @override
  Future<void> deleteCollection(String id) => client.deleteCollection(id);

  @override
  Future<CollectionItem> addCollectionItem(
    String collectionId,
    String accountId,
  ) async {
    final data = await client.addCollectionItem(collectionId, accountId);
    return _collectionItemFromMap(_unwrapMap(data, 'collection_item'));
  }

  @override
  Future<void> removeCollectionItem(String collectionId, String itemId) =>
      client.removeCollectionItem(collectionId, itemId);

  @override
  Future<void> revokeCollectionItem(String collectionId, String itemId) =>
      client.revokeCollectionItem(collectionId, itemId);

  // ListSupport

  @override
  Future<List<PostList>> getLists() async {
    final lists = await client.getLists();
    return lists.map((l) => l.toCapsicum()).toList();
  }

  @override
  Future<List<Post>> getListTimeline(
    String listId, {
    TimelineQuery? query,
  }) async {
    final statuses = await client.getListTimeline(
      listId,
      maxId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
    );
    return _safeConvert(statuses, (s) => _toPost(s), (s) => s.id).results;
  }

  @override
  Future<PostList> createList(String title) async {
    final list = await client.createList(title);
    return list.toCapsicum();
  }

  @override
  Future<PostList> updateList(String id, String title) async {
    final list = await client.updateList(id, title);
    return list.toCapsicum();
  }

  /// ⚠ [isPublic] は Mastodon に無い項目なので送らない。
  @override
  Future<PostList> updateListSettings(
    String id, {
    ListRepliesPolicy? repliesPolicy,
    bool? exclusive,
    bool? isPublic,
  }) async {
    final list = await client.updateListSettings(
      id,
      repliesPolicy: repliesPolicy?.apiValue,
      exclusive: exclusive,
    );
    return list.toCapsicum();
  }

  @override
  Future<void> deleteList(String id) async {
    await client.deleteList(id);
  }

  // FilterSupport (#1047)

  /// Akkoma は v1 の形（1 件 1 語）(#1445)。
  @override
  FilterShape get filterShape =>
      _isAkkoma ? FilterShape.akkomaV1 : FilterShape.mastodonV2;

  /// Akkoma の v1 のフィルターを、作る・変える・消すのあとに読み直す (#1445)。
  /// ⚠ 端末で当てているので、読み直さないと次に起動するまで効かない。
  ///
  /// ⚠⚠ **先に手元の一覧を [change] で書き換える** (#1471)。読み直しが失敗しても、
  /// いま保存したものは効かせる。⚠ 読み込み済みの印は落とさない（落とすと、読み
  /// 直しに失敗しただけで「当てていない」側の表示になる）。
  Future<void> _reloadAkkomaFilters(
    List<AkkomaV1Filter> Function(List<AkkomaV1Filter> current) change,
  ) async {
    _v1Filters = change(_v1Filters);
    _combineClientFilters();
    await _loadV1Filters();
  }

  /// [saved] を一覧へ入れる（同じ id があれば置き換える）。応答が読めなかった
  /// 回（null）は変えない。
  static List<AkkomaV1Filter> _withAkkomaFilter(
    List<AkkomaV1Filter> current,
    AkkomaV1Filter? saved,
  ) => saved == null
      ? current
      : [
          for (final f in current)
            if (f.id != saved.id) f,
          saved,
        ];

  @override
  Future<List<ServerFilter>> getFilters() async {
    // Akkoma は v1 だけ（#1445）。⚠ 端末で当てている分と同じものを読む。
    if (_isAkkoma) {
      return [
        for (final f in await client.getAkkomaV1Filters())
          akkomaFilterToServerFilter(f),
      ];
    }
    try {
      return (await client.getFilters()).map(parseMastodonFilter).toList();
    } on DioException catch (e) {
      // v2 のフィルターの口が無いサーバー（Akkoma などの Pleroma 系・#1287）。
      // ⚠ 404 だけを写す。401 / 5xx は失敗のまま上げる（取り違えると、
      // 本家 Mastodon の一時的な不調を「使えない」と見せてしまう）。
      if (e.response?.statusCode == 404) throw const FiltersUnavailable();
      rethrow;
    }
  }

  @override
  Future<ServerFilter> createFilter(FilterDraft draft) async {
    if (_isAkkoma) {
      final created = await client.createAkkomaV1Filter(
        akkomaFilterBody(draft),
      );
      await _reloadAkkomaFilters((c) => _withAkkomaFilter(c, created));
      return _akkomaSaved(created);
    }
    return parseMastodonFilter(
      await client.createFilter(mastodonFilterBody(draft)),
    );
  }

  @override
  Future<ServerFilter> updateFilter(String id, FilterDraft draft) async {
    if (_isAkkoma) {
      final updated = await client.updateAkkomaV1Filter(
        id,
        akkomaFilterBody(draft),
      );
      await _reloadAkkomaFilters((c) => _withAkkomaFilter(c, updated));
      return _akkomaSaved(updated);
    }
    return parseMastodonFilter(
      await client.updateFilter(id, mastodonFilterBody(draft)),
    );
  }

  @override
  Future<void> deleteFilter(String id) async {
    if (_isAkkoma) {
      await client.deleteAkkomaV1Filter(id);
      await _reloadAkkomaFilters(
        (c) => [
          for (final f in c)
            if (f.id != id) f,
        ],
      );
      return;
    }
    await client.deleteFilter(id);
  }

  /// 保存の応答を読む。⚠ 形が違えば投げる（保存できたかが分からないまま
  /// 「保存しました」と閉じない）。
  ServerFilter _akkomaSaved(AkkomaV1Filter? filter) {
    if (filter == null) {
      throw const FormatException('unexpected Akkoma filter response');
    }
    return akkomaFilterToServerFilter(filter);
  }

  @override
  Future<List<User>> getListAccounts(String listId) async {
    final accounts = await client.getListAccounts(listId);
    return accounts
        .map((a) => a.toCapsicum(host, adminRoleIds: _adminRoleIds))
        .toList();
  }

  @override
  Future<void> addListAccounts(String listId, List<String> accountIds) async {
    // Mastodon (pre-4.2) requires following accounts before adding to a list.
    // Follow any unfollowed accounts first.
    final rels = await client.getRelationships(accountIds);
    for (final rel in rels) {
      if (rel['following'] != true) {
        await client.followAccount(rel['id'] as String);
      }
    }
    await client.addListAccounts(listId, accountIds);
  }

  @override
  Future<void> removeListAccounts(
    String listId,
    List<String> accountIds,
  ) async {
    await client.removeListAccounts(listId, accountIds);
  }

  // MarkerSupport

  @override
  Future<MarkerSet> getMarkers() async {
    final data = await client.getMarkers(['home', 'notifications']);
    return MarkerSet(
      home: _parseMarker(data['home'] as Map<String, dynamic>?),
      notifications: _parseMarker(
        data['notifications'] as Map<String, dynamic>?,
      ),
    );
  }

  Marker? _parseMarker(Map<String, dynamic>? data) {
    if (data == null) return null;
    return Marker(
      lastReadId: data['last_read_id'] as String,
      version: data['version'] as int,
      updatedAt: DateTime.parse(data['updated_at'] as String),
    );
  }

  @override
  Future<void> saveHomeMarker(String lastReadId) async {
    await client.saveMarkers(homeLastReadId: lastReadId);
  }

  @override
  Future<void> saveNotificationMarker(String lastReadId) async {
    await client.saveMarkers(notificationLastReadId: lastReadId);
  }

  // HashtagSupport

  @override
  Future<bool> isFollowingHashtag(String hashtag) async {
    final data = await client.getTag(hashtag);
    return data['following'] as bool? ?? false;
  }

  @override
  Future<void> followHashtag(String hashtag) => client.followTag(hashtag);

  @override
  Future<void> unfollowHashtag(String hashtag) => client.unfollowTag(hashtag);

  @override
  Future<({List<String> tags, String? nextCursor})> getFollowedHashtags({
    TimelineQuery? query,
  }) async {
    final result = await client.getFollowedTags(
      maxId: query?.maxId,
      limit: query?.limit,
    );
    return (tags: result.names, nextCursor: result.nextMaxId);
  }

  @override
  Future<List<Post>> getPostsByHashtag(
    HashtagQuery condition, {
    TimelineQuery? query,
  }) async {
    final request = condition.tagFeedRequest;
    // 含む側の条件が無い（パスに置くタグが決まらない）。
    if (request == null) return const [];
    // ⚠⚠ **パスに置いたタグがサーバーに無いと、`any[]` を見ずに空が返る**
    // （`Api::V1::Timelines::TagController` は、パスのタグを引けなければ
    // そこで空を返す・v2.2 のリリース前レビュー）。「既にあるタグ または
    // これから使われるタグ」で後者が先頭だと、前者に投稿があっても TL が空に
    // なる。空だった回は、「いずれか」の残りのタグを順にパスへ回して引き直す。
    // ⚠ 引き直しは「いずれか」の数まで。本当に空の回（TL の終端）でも、
    // 余分な問い合わせはその数で止まる。
    final primaries = condition.any.isEmpty ? [request.primary] : condition.any;
    var statuses = const <MastodonStatus>[];
    for (final primary in primaries) {
      statuses = await client.getTagTimeline(
        primary,
        maxId: query?.maxId,
        sinceId: query?.sinceId,
        limit: query?.limit,
        all: request.all,
        any: [
          for (final tag in condition.any)
            if (tag != primary) tag,
        ],
        none: condition.none,
      );
      if (statuses.isNotEmpty) break;
    }
    return _safeConvert(statuses, (s) => _toPost(s), (s) => s.id).results;
  }

  // PollSupport

  @override
  Future<void> votePoll(String pollId, List<int> choices) async {
    await client.votePoll(pollId, choices);
  }

  // StreamSupport

  @override
  Stream<Post> streamTimeline(
    String key,
    TabType tab, {
    void Function(Object error, StackTrace stack)? onParseError,
    void Function(Object error, StackTrace stack)? onStreamError,
    void Function()? onReconnectExhausted,
    void Function(StreamConnectionState state)? onConnectionState,
    void Function(int? closeCode, String? closeReason)? onDisconnect,
  }) {
    // 同じキーの前の購読だけを閉じる。他のキーには触らない (#1090)。
    _streamings.remove(key)?.dispose();
    // 対応するストリームが無いタブ (DM / チャンネル) では
    // 接続そのものを作らない。'user' へ落とすと別の TL を隠れ購読する (#793)。
    // ⚠ Akkoma は張れない購読がある（複数タグ・リモートのみ・#1441）。
    final akkoma = _isAkkoma;
    if (!mastodonCanStream(tab, akkoma: akkoma)) return const Stream.empty();
    final token = client.accessToken;
    if (token == null) return const Stream.empty();
    final streaming = MastodonStreaming(
      host: host,
      accessToken: token,
      akkoma: akkoma,
      clientFilters: () => _clientFilters,
      selfAccountId: () => _selfAccountId,
      adminRoleIds: _adminRoleIds,
      onParseError: onParseError,
      onStreamError: onStreamError,
      onReconnectExhausted: onReconnectExhausted,
      onConnectionState: onConnectionState,
      onDisconnect: onDisconnect,
      channelFactory: timelineChannelFactory,
    );
    _streamings[key] = streaming;
    return streaming.connect(tab);
  }

  @override
  void disposeStream(String key) {
    _streamings.remove(key)?.dispose();
  }

  // NotificationStreamSupport (#569)

  @override
  Stream<Notification> streamNotifications({
    void Function(Object error, StackTrace stack)? onParseError,
    void Function(Object error, StackTrace stack)? onStreamError,
    void Function()? onReconnectExhausted,
    void Function(String event)? onConnectionEvent,
  }) {
    _notificationStreaming?.dispose();
    final token = client.accessToken;
    if (token == null) return const Stream.empty();
    _notificationStreaming = MastodonNotificationStreaming(
      clientFilters: () => _clientFilters,
      selfAccountId: () => _selfAccountId,
      host: host,
      accessToken: token,
      adminRoleIds: _adminRoleIds,
      onParseError: onParseError,
      onStreamError: onStreamError,
      onReconnectExhausted: onReconnectExhausted,
      onConnectionEvent: onConnectionEvent,
    );
    return _notificationStreaming!.connect();
  }

  @override
  void disposeNotificationStream() {
    _notificationStreaming?.dispose();
    _notificationStreaming = null;
  }

  // ProfileEditSupport

  @override
  Future<int?> getMaxProfileFields() async {
    // 補足情報の件数上限はクライアント仕様にハードコードしない（フォーク差を尊重。
    // 本家は DEFAULT_FIELDS_SIZE=10、4 に絞ったフォークもある）。
    //
    // 注意: 本家 Mastodon は上限件数を **どの instance API でも露出しない**
    // （v1/v2 とも accounts に max_profile_fields は存在しない。実体は
    // Account::DEFAULT_FIELDS_SIZE でサーバー内部値）。そのため通常は null になり、
    // 呼び出し側はクライアント側の件数強制をせずサーバーの検証 (422) に委ねる。
    // 将来フォークが v2 の configuration.accounts に上限を露出した場合のみ拾えるよう
    // v2 を試しておく（露出が無ければ null）。
    try {
      final instance = await client.getInstanceV2();
      final config = instance['configuration'] as Map<String, dynamic>?;
      final accounts = config?['accounts'] as Map<String, dynamic>?;
      return accounts?['max_profile_fields'] as int?;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<User> updateProfile({
    String? displayName,
    String? description,
    String? avatarFilePath,
    String? bannerFilePath,
    List<UserField>? fields,
    bool removeAvatar = false,
    bool removeHeader = false,
    bool? locked,
    bool? discoverable,
    String? avatarDescription,
    String? headerDescription,
  }) async {
    var account = await client.updateCredentials(
      displayName: displayName,
      note: description,
      avatarPath: avatarFilePath,
      headerPath: bannerFilePath,
      fieldsAttributes: fields
          ?.map((f) => {'name': f.name, 'value': f.value})
          .toList(),
      locked: locked,
      discoverable: discoverable,
      avatarDescription: avatarDescription,
      headerDescription: headerDescription,
    );
    // 画像削除は update_credentials では表現できないため 4.6 の destroy
    // エンドポイントで行い、最新の account を返す（#736）。差し替えとは排他。
    // 本文更新は上で成功済みなので、削除ステップの失敗はまとめて捕捉し、
    // 部分成功として呼び出し側に返す（全失敗表示にしない、#806）。
    final failedSteps = <String>[];
    Object? firstError;
    StackTrace? firstStack;
    // ⚠ Akkoma は削除の口が無く（404）、update_credentials に空文字で消す (#1447)。
    final akkoma = _isAkkoma;
    if (akkoma && (removeAvatar || removeHeader)) {
      try {
        account = await client.resetAkkomaProfileImage(
          avatar: removeAvatar,
          header: removeHeader,
        );
      } catch (e, st) {
        if (removeAvatar) failedSteps.add('avatar_remove');
        if (removeHeader) failedSteps.add('header_remove');
        firstError ??= e;
        firstStack ??= st;
      }
    }
    if (removeAvatar && !akkoma) {
      try {
        account = await client.deleteProfileAvatar();
      } catch (e, st) {
        failedSteps.add('avatar_remove');
        firstError ??= e;
        firstStack ??= st;
      }
    }
    if (removeHeader && !akkoma) {
      try {
        account = await client.deleteProfileHeader();
      } catch (e, st) {
        failedSteps.add('header_remove');
        firstError ??= e;
        firstStack ??= st;
      }
    }
    final user = account.toCapsicum(host, adminRoleIds: _adminRoleIds);
    if (failedSteps.isNotEmpty) {
      throw ProfileUpdatePartialException(
        user: user,
        failedSteps: failedSteps,
        cause: firstError!,
        stackTrace: firstStack!,
      );
    }
    return user;
  }

  @override
  bool get supportsProfileImageRemoval => true;

  /// 削除（[supportsProfileImageRemoval]）と同じく 4.6 の口。古いサーバーは
  /// 知らない項目を permit で読み捨てるので、送っても害は無い (#1210)。
  @override
  bool get supportsProfileImageDescription => true;

  /// Mastodon の `Account::Avatar` / `Header` の `MAX_DESCRIPTION_LENGTH`（定数で、
  /// 運用者は変えられない）。超えると `update_credentials` 全体が 422 になり、
  /// 表示名や画像の差し替えまで巻き添えで保存されない。
  @override
  int get maxProfileImageDescriptionLength => 150;

  // LocalOnlyPostSupport (#1440)

  /// ⚠⚠ **Akkoma 系のときだけ。**本家の Mastodon は `visibility=local` を 422 で
  /// 断る。⚠ 判定は NodeInfo の名前（セッションの復元で全アカウントの host を
  /// probe する）で、読めていなければ Mastodon として扱う（出さない側）。
  @override
  bool get supportsLocalOnlyPosts => _isAkkoma;

  /// 絵文字リアクションは Akkoma 系だけ (#1449)。本家の Mastodon には口が無い。
  @override
  bool get supportsReactions => _isAkkoma;

  /// Akkoma の絵文字リアクションを付ける (#1449)。[emoji] は Unicode の絵文字か
  /// `:code:` / `:code@host:`。
  @override
  Future<void> addReaction(String postId, String emoji) =>
      client.putAkkomaReaction(postId, emoji);

  @override
  Future<void> removeReaction(String postId, String emoji) =>
      client.deleteAkkomaReaction(postId, emoji);

  @override
  Future<List<PostRevision>> getPostRevisions(String postId) async => [
    for (final json in await client.getStatusHistory(postId))
      mastodonPostRevision(json),
  ];

  @override
  ServerBlockKind get serverBlockKind => ServerBlockKind.block;

  /// ⚠ Akkoma はフォロー関係を外さず、フォロー中の人は遮らない
  /// （`User.blocks?`）。
  @override
  bool get serverBlockRemovesFollows => !_isAkkoma;

  @override
  Future<({List<String> hosts, String? nextCursor})> getBlockedServers({
    String? cursor,
  }) async {
    final result = await client.getDomainBlocks(maxId: cursor);
    return (hosts: result.domains, nextCursor: result.nextMaxId);
  }

  @override
  Future<void> blockServer(String host) => client.blockDomain(host);

  @override
  Future<void> unblockServer(String host) => client.unblockDomain(host);

  /// Akkoma で、リアクションを付けた人 (#1449)。[type] はチップのキー
  /// （`:code:` / `:code@host:` / Unicode の絵文字）で、null なら全部。
  ///
  /// ⚠ 口は `code` でしか絞れず、他サーバーの同名の絵文字も混ざるので、応答の
  /// `name`（他サーバーなら `code@host`）で絞り直す。⚠ ページ送りは無い
  /// （一度に全員が返る）。
  @override
  Future<({List<User> users, String? nextCursor})> getReactedBy(
    String postId, {
    TimelineQuery? query,
    String? type,
  }) async {
    if (query?.maxId != null) return (users: const <User>[], nextCursor: null);
    final name = type == null ? null : akkomaReactionName(type);
    final raw = await client.getAkkomaReactions(
      postId,
      code: name?.split('@').first,
    );
    final seen = <String>{};
    final users = <User>[];
    for (final r in raw) {
      if (r is! Map<String, dynamic>) continue;
      if (name != null && r['name'] != name) continue;
      for (final a in r['accounts'] as List? ?? const []) {
        if (a is! Map<String, dynamic>) continue;
        final account = MastodonAccount.fromJson(a);
        if (seen.add(account.id)) {
          users.add(account.toCapsicum(host, adminRoleIds: _adminRoleIds));
        }
      }
    }
    // ⚠ 件数（`query.limit`）で切らない。続きを取る手段が無いので、切ると
    // 一覧から消える。
    return (users: users, nextCursor: null);
  }

  /// Akkoma の `local` は公開とだけ組み合わさる（フォロワーのみ・DM には無い）。
  @override
  bool localOnlyAllowedWith(PostScope scope) => scope == PostScope.public;

  /// Akkoma の `local` は 5 つめの公開範囲（WebUI でも排他）なので、投稿フォーム
  /// でもスイッチではなく公開範囲の選択肢として見せる (#1458)。
  @override
  bool get localOnlyIsExclusiveScope => true;

  /// ⚠ Akkoma は「連合」の REST にもローカルのみを載せる（ログイン時）。
  /// ストリーミングの `public` には流さない（`public:local` だけ）ので、
  /// 自分の投稿は楽観挿入で入れないと再読み込みまで出ない。
  @override
  bool get federatedTimelineIncludesLocalOnly => supportsLocalOnlyPosts;

  // PostingDefaultsSupport (#1210)

  /// ⚠ Akkoma は保存しない (#1443)。
  @override
  bool get supportsDefaultSensitive => !_isAkkoma;

  /// ⚠ Akkoma は持たない (#1443)。
  @override
  bool get supportsDefaultLanguage => !_isAkkoma;

  @override
  Future<User> updatePostingDefaults({
    PostScope? scope,
    bool? sensitive,
    String? language,
    String? quotePolicy,
    bool? spoilerField,
    bool localOnly = false,
  }) async {
    final account = await client.updateCredentials(
      sourcePrivacy: scope == null
          ? null
          : mastodonVisibilityToSend(
              scope,
              localOnly: localOnly && supportsLocalOnlyPosts,
            ),
      sourceSensitive: sensitive,
      sourceLanguage: language,
      sourceQuotePolicy: quotePolicy,
      sourceSpoilerField: spoilerField,
    );
    return account.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  // PrivacySettingsSupport (#1375)

  @override
  Future<PrivacySettings> getPrivacySettings() async =>
      mastodonPrivacySettingsFromJson(await client.verifyCredentialsJson());

  /// ⚠ `searchEngineHidden`（`noindex`）は送らない（API が無い・#1375）。
  @override
  Future<PrivacySettings> updatePrivacySettings(
    PrivacySettings changes,
  ) async => mastodonPrivacySettingsFromJson(
    await client.updatePrivacyCredentials(
      locked: changes.locked,
      discoverable: changes.discoverable,
      indexable: changes.indexable,
      hideCollections: changes.hideCollections,
    ),
  );

  // ReportSupport

  @override
  Future<void> reportPost(
    String postId,
    String authorId, {
    String? comment,
    bool forward = false,
    ReportCategory category = ReportCategory.other,
    List<String> ruleIds = const [],
  }) async {
    await client.createReport(
      authorId,
      statusIds: [postId],
      comment: comment,
      forward: forward ? true : null,
      category: _reportCategoryParam(category),
      ruleIds: _reportRuleIdsParam(category, ruleIds),
    );
  }

  @override
  Future<void> reportUser(
    String userId, {
    String? comment,
    bool forward = false,
    ReportCategory category = ReportCategory.other,
    List<String> ruleIds = const [],
  }) async {
    // status_ids を省くと「アカウントに対する通報」になる。空配列ではなく
    // 未送信にする必要がある (#998)。
    await client.createReport(
      userId,
      comment: comment,
      forward: forward ? true : null,
      category: _reportCategoryParam(category),
      ruleIds: _reportRuleIdsParam(category, ruleIds),
    );
  }

  /// 「その他」は送らない（サーバーの既定・#1257）。分類を選ばなかった通報の
  /// 本文を、分類を足す前と同じに保つ。
  static String? _reportCategoryParam(ReportCategory category) =>
      category == ReportCategory.other ? null : category.name;

  /// ルールは「違反」のときだけ送る (#1257)。⚠ ほかの分類で送ると、サーバーが
  /// 分類を「違反」に書き換える（`ReportService`）。
  static List<String>? _reportRuleIdsParam(
    ReportCategory category,
    List<String> ruleIds,
  ) => category == ReportCategory.violation && ruleIds.isNotEmpty
      ? ruleIds
      : null;

  @override
  bool get supportsReportCategory => true;

  @override
  Future<List<ReportRule>> getReportRules() async {
    try {
      final raw = await client.getInstanceRules();
      return [for (final rule in raw) ?_reportRule(rule)];
    } catch (_) {
      // 取れなければ「サーバーのルール違反」を出さないだけで、通報はできる。
      return const [];
    }
  }

  /// ルール 1 件。⚠ 日本語の翻訳があればそちらを使う（本文はサーバーの既定の
  /// 言語で書かれている）。
  static ReportRule? _reportRule(Map<String, dynamic> rule) {
    final id = rule['id']?.toString();
    final translations = rule['translations'];
    final ja = translations is Map ? translations['ja'] : null;
    String? pick(String key) {
      final translated = ja is Map ? ja[key] as String? : null;
      final value = (translated != null && translated.trim().isNotEmpty)
          ? translated
          : rule[key] as String?;
      return (value == null || value.trim().isEmpty) ? null : value.trim();
    }

    final text = pick('text');
    if (id == null || text == null) return null;
    return ReportRule(id: id, text: text, hint: pick('hint'));
  }

  @override
  String? reportForwardHost(User user) {
    // ローカルの相手は host に自分のサーバーが入る（`toCapsicum` が
    // `atHost ?? localHost` で埋める）。転送する先が無いので出さない。
    final userHost = user.host;
    if (userHost == null || userHost.isEmpty || userHost == host) return null;
    return userHost;
  }

  // MediaUpdateSupport

  /// 投稿済みメディアの ALT を書き換える (#121)。
  ///
  /// Misskey の `drive/files/update` と違い、Mastodon は**投稿の更新 API 経由**
  /// でしか投稿済み添付の説明を変えられない（`PUT /api/v1/media/:id` は投稿前の
  /// メディアにしか効かない）。そのため [postId] が要る。
  ///
  /// ⚠ **モロヘイヤ導入済みサーバー限定の導線**。素で呼ぶと投稿が壊れる理由と、
  /// モロヘイヤが何を補完するかは [MastodonClient.updateStatusMediaAttributes]
  /// の doc を参照。出し分けは UI 側（`media_viewer_screen._canEdit`）が
  /// `currentMulukhiyaProvider` で行う——アダプタからはモロヘイヤの有無が
  /// 見えないため（`MulukhiyaService` は `Account` が持つアプリ層の資産）。
  @override
  Future<void> updateAttachmentDescription(
    String mediaId,
    String description, {
    required String postId,
  }) async {
    await client.updateStatusMediaAttributes(
      postId,
      mediaAttributes: [
        {'id': mediaId, 'description': description},
      ],
    );
  }

  // TranslationSupport

  bool get isTranslationAvailable => _translationAvailable;

  @override
  Future<TranslationResult> translatePost(
    String postId, {
    String? targetLang,
  }) async {
    final data = await client.translateStatus(postId, lang: targetLang);
    return TranslationResult(
      content: data['content'] as String? ?? '',
      detectedLanguage: data['detected_source_language'] as String?,
      provider: data['provider'] as String?,
    );
  }

  // -- PushSubscriptionSupport --

  @override
  Future<String?> getVapidPublicKey() async {
    try {
      final data = await client.getInstanceV2();
      return (data['configuration'] as Map?)?['vapid']?['public_key']
          as String?;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<Map<String, dynamic>> subscribePush({
    required String endpoint,
    required String p256dh,
    required String auth,
    Set<PushAlertCategory> mutedCategories = const {},
  }) async {
    return client.subscribePush(
      endpoint: endpoint,
      p256dh: p256dh,
      auth: auth,
      mutedTypes: mastodonMutedAlertTypes(mutedCategories),
    );
  }

  /// `data[alerts]` で絞れる (#1411)。
  ///
  /// Akkoma も同じアダプターで通り、`data[alerts]` を読む（2026-11-28 に上流の
  /// `lib/pleroma/web/push/subscription.ex` で確認・`3e9ad30`）。⚠ ただし Akkoma が
  /// 受けるのは `follow` / `favourite` / `mention` / `reblog` / `poll` /
  /// `pleroma:emoji_reaction` だけで（`@supported_alert_types`）、`follow_request` は
  /// `follow` の値に従う。投稿・編集・引用の分類は Akkoma では切り替えても変わらない
  /// （もともとプッシュされない）。`'false'` の文字列は `BooleanLike` で偽になる。
  @override
  bool get supportsPushAlertFilter => true;

  @override
  Future<void> unsubscribePush({
    String? endpoint,
    String? p256dh,
    String? auth,
  }) async {
    // p256dh / auth も Misskey 用（2026.10.0 の所有確認・#1201）。Mastodon は
    // OAuth トークンで対象が決まるので鍵は要らない。⚠ **endpoint と違って
    // 警告も出さない** —— 呼び出し側は両 SNS 共通の経路で常に渡してくるので、
    // 非 null が来るのは通常動作であって「無視していたことの失念」ではない。
    // endpoint は Misskey 用。Mastodon の DELETE /api/v1/push/subscription は
    // 現 OAuth トークンのサブスクリプションを対象とするため引数では絞れない。
    // 将来 endpoint を使いたくなった際に「実は無視していた」ことを失念しない
    // よう、非 null が来たら開発ビルドで気付けるよう debugPrint で警告する。
    if (endpoint != null) {
      // ⚠ **endpoint の値そのものを出さない (#1035-B3)。**relay の push URL は
      // `…/push/<push_token>` で、**token が丸ごとログに残る**（`main.dart` の
      // `_scrubRelayPushUrl` が Sentry 経路で潰しているのと同じ値）。
      // `developer.log` はその scrub を通らず、Linux の
      // `~/.local/share/capsicum/logs/` や logcat / Console.app に落ちる。
      // ここで知りたいのは「非 null が来たのに無視した」という事実だけ。
      developer.log(
        'MastodonAdapter.unsubscribePush ignores a non-null endpoint',
        name: 'capsicum',
      );
    }
    await client.unsubscribePush();
  }
}
