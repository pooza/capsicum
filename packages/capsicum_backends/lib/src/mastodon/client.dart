import 'dart:developer' as developer;

import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:fediverse_objects/fediverse_objects.dart';
import 'package:http_parser/http_parser.dart';

import '../network_timeouts.dart';
import '../rate_limit_interceptor.dart';
import 'akkoma_filters.dart';

/// `GET /api/v2/notifications` が、束ねた通知の形（Map）を返さなかった (#1251)。
///
/// 応答は 200 なので [DioException] にはならない。アダプターはこれを「v2 が
/// 無い」と同じに扱い、v1 へ落とす。
class MastodonGroupedNotificationsUnsupported implements Exception {
  const MastodonGroupedNotificationsUnsupported();

  @override
  String toString() =>
      'MastodonGroupedNotificationsUnsupported: response is not a map';
}

/// ログインはできたが、アカウントがまだ使えない状態にある (#1320)。
///
/// 承認待ち・メール未確認などで、トークンは発行されるのに API が 403 を返す。
/// 以前は 403 をまとめて「ログインに失敗しました」にしていたため、承認制の
/// サーバーで登録したばかりの人が、理由を知る手段が無かった。
///
/// 見分け方は 2 通り（版では分岐しない）:
///
/// - 5.0〜: `verify_credentials?allow_nonfunctional=true` が 200 で返す
///   `state`（`functional` / `error_code` / `error`）
/// - 4.7 以前: `allow_nonfunctional` を知らないので 403 のまま。本文の `error` は
///   `Api::BaseController#require_user!` の固定の英文で、5.0 でも同じ
class MastodonAccountNotFunctional implements Exception {
  const MastodonAccountNotFunctional(
    this.errorCode, [
    this.serverMessage,
    this.tokenRevoke,
  ]);

  /// `pending_confirmation` / `pending_approval` / そのほか
  /// （`account_suspended` / `login_disabled` 等・4.7 では区別できず `login_disabled`）。
  final String errorCode;

  /// サーバーの言語で書かれた説明（5.0 の `state.error`）。4.7 では無い。
  final String? serverMessage;

  /// ログインを止めたときに、発行したトークンを無効にしたか (#1372 / #1379)。
  /// [tokenRevokeOk] / [tokenRevokeFailed]。試さなかった（凍結など）なら null。
  ///
  /// ⚠ revoke の失敗は握りつぶしているので、効いているかを後から確かめる
  /// 手段がこれしか無い。ログイン画面が breadcrumb に載せる。
  final String? tokenRevoke;

  static const tokenRevokeOk = 'ok';
  static const tokenRevokeFailed = 'failed';

  /// [tokenRevoke] だけを差し替えた写し。
  MastodonAccountNotFunctional withTokenRevoke(String result) =>
      MastodonAccountNotFunctional(errorCode, serverMessage, result);

  static const pendingConfirmation = 'pending_confirmation';
  static const pendingApproval = 'pending_approval';
  static const loginDisabled = 'login_disabled';

  /// 5.0 の `state` から読む。使える状態・`state` が無い（4.7 以前）なら null。
  ///
  /// ⚠ 判定は `functional` ではなく `error_code` で行う。5.0 の `functional` は
  /// 引っ越し済み（`moved_to_account_id` あり）でも false になるが、
  /// `nonfunctional_reason` は nil で、`require_user!` も通す（＝ログインできる）。
  /// `functional` だけを見ると、引っ越し済みのアカウントにログインできなくなる。
  static MastodonAccountNotFunctional? fromState(Object? state) {
    if (state is! Map) return null;
    if (state['functional'] != false) return null;
    final code = state['error_code'];
    if (code is! String || code.isEmpty) return null;
    final message = state['error'];
    return MastodonAccountNotFunctional(
      code,
      message is String && message.isNotEmpty ? message : null,
    );
  }

  /// 4.7 以前の 403 の本文から読む。該当しなければ null。
  static MastodonAccountNotFunctional? fromForbidden(Response<dynamic>? res) {
    if (res?.statusCode != 403) return null;
    final data = res!.data;
    final error = data is Map ? data['error'] : null;
    if (error is! String) return null;
    final code = switch (error) {
      'Your login is missing a confirmed e-mail address' => pendingConfirmation,
      'Your login is currently pending approval' => pendingApproval,
      'Your login is currently disabled' => loginDisabled,
      _ => null,
    };
    return code == null ? null : MastodonAccountNotFunctional(code);
  }

  @override
  String toString() => 'MastodonAccountNotFunctional: $errorCode';
}

/// Link ヘッダの rel="next" から offset を取り出す（offset ページング、#802）。
/// Collections API 用。次ページが無い / Link が無い / 解析不能なら null。
/// テスト可能なようトップレベルに切り出す。
int? parseNextOffsetFromLink(String? link) {
  if (link == null) return null;
  final match = RegExp(
    r'<[^>]*[?&]offset=(\d+)[^>]*>;\s*rel="next"',
  ).firstMatch(link);
  return match == null ? null : int.tryParse(match.group(1)!);
}

/// Web Push で購読する通知種別（`data[alerts][…]`・#1204）。
///
/// 正本は Mastodon の `Notification::PROPERTIES`（`TYPES = PROPERTIES.keys`）。
/// **4.7.3 時点の全 17 種**で、`pooza/mastodon` の `app/models/notification.rb`
/// から写した（2026-10-03 実測）。
///
/// ⚠⚠ **一部だけ立てると、その種別は画面には出るのにプッシュで届かない。**
/// capsicum の `notification_type_display.dart` は 30 種に `case` を持つのに、
/// 購読は 7 種しか立てていなかった（#1204）。⚠ 実害が出ていたのは
/// `moderation_warning`（モデレーターの警告）/ `admin.report`（通報が来たこと）/
/// `quote`（引用されたこと・`baseline: true` なので全利用者が対象）/
/// `follow_request`（鍵アカウントへのフォロー申請）。
///
/// ⚠ **版で分岐しない。**サーバーが知らない種別を送っても
/// `params.expect(data: [:policy, alerts: Notification::TYPES])` の strong
/// parameters が**黙って落とす**だけで、エラーにはならない（コントローラを読んで
/// 確認・2026-10-03）。つまり**新しい種別を先に送っておける**ので、サーバーの版を
/// 見て出し分ける必要がない。
///
/// ⚠ `admin.sign_up` / `admin.report` は**権限を持つ利用者にしか発火しない**ので、
/// 一般利用者に送っても無害。⚠⚠ **pooza はプリセット 5 台の運営者なので、ここが
/// 抜けていると通報に気付けない。**
///
/// ⚠ **`data[policy]`（`all` / `followed` / `follower` / `none`）は送っていない。**
/// 既定の `all` が効く。送る側の UI を持つかは #1204 の範囲外。
const pushAlertTypes = <String>[
  // 従来から立てていた 7 種
  'mention',
  'favourite',
  'reblog',
  'follow',
  'poll',
  'status',
  'update',
  // #1204 で足した 10 種
  'follow_request',
  'severed_relationships',
  'moderation_warning',
  'annual_report',
  'admin.sign_up',
  'admin.report',
  'quote',
  'quoted_update',
  'added_to_collection',
  'collection_update',
  // Akkoma の絵文字リアクション (#1449)。⚠ 送っていなかったので一度も届かな
  // かった（`push/subscription.ex` の `@supported_alert_types`）。本家の Mastodon
  // は知らない種別として黙って落とす（上の「版で分岐しない」）。
  'pleroma:emoji_reaction',
];

/// 利用者の分類 → Mastodon の `data[alerts]` の種別 (#1411)。
///
/// ⚠ ここに無い種別（[pushAlertTypes] の残り）は絞らず、常に受け取る。
/// ⚠⚠ **ここの値はすべて [pushAlertTypes] に含まれていること**（表に無い種別を
/// 絞っても、購読の本文に載らないので効かない）。テストで固定している。
const mastodonAlertTypesByCategory = <PushAlertCategory, List<String>>{
  PushAlertCategory.mention: ['mention'],
  PushAlertCategory.favourite: ['favourite'],
  PushAlertCategory.reblog: ['reblog'],
  PushAlertCategory.follow: ['follow', 'follow_request'],
  PushAlertCategory.poll: ['poll'],
  PushAlertCategory.status: ['status'],
  PushAlertCategory.update: ['update', 'quoted_update'],
  PushAlertCategory.quote: ['quote'],
  PushAlertCategory.reaction: ['pleroma:emoji_reaction'],
};

/// [muted] の分類を、送らなくさせる Mastodon の種別にする (#1411)。
Set<String> mastodonMutedAlertTypes(Set<PushAlertCategory> muted) => {
  for (final category in muted) ...?mastodonAlertTypesByCategory[category],
};

class MastodonClient {
  final Dio dio;
  final String host;
  String? _accessToken;

  MastodonClient(this.host)
    : dio = Dio(
        BaseOptions(
          baseUrl: 'https://$host',
          // 既定はタイムアウト無しなので、応答しないサーバーで分単位に
          // ハングする (#900)。値の根拠は network_timeouts.dart。
          connectTimeout: kAdapterConnectTimeout,
          receiveTimeout: kAdapterReceiveTimeout,
          sendTimeout: kAdapterSendTimeout,
        ),
      ) {
    dio.interceptors.add(RateLimitInterceptor(dio));
  }

  String? get accessToken => _accessToken;

  void setAccessToken(String token) {
    _accessToken = token;
    dio.options.headers['Authorization'] = 'Bearer $token';
  }

  /// POST /api/v1/apps
  Future<MastodonApplication> createApplication({
    required String clientName,
    required String redirectUris,
    required String scopes,
    String? website,
  }) async {
    final response = await dio.post(
      '/api/v1/apps',
      data: {
        'client_name': clientName,
        'redirect_uris': redirectUris,
        'scopes': scopes,
        'website': ?website,
      },
    );
    return MastodonApplication.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /oauth/token
  Future<MastodonToken> getToken({
    required String grantType,
    required String clientId,
    required String clientSecret,
    required String redirectUri,
    String? code,
    String? scope,
    String? codeVerifier,
  }) async {
    final response = await dio.post(
      '/oauth/token',
      data: {
        'grant_type': grantType,
        'client_id': clientId,
        'client_secret': clientSecret,
        'redirect_uri': redirectUri,
        'code': ?code,
        'scope': ?scope,
        // PKCE (#790)。認可リクエストで code_challenge を送った場合、Mastodon は
        // token 交換で対応する code_verifier を要求する。
        'code_verifier': ?codeVerifier,
      },
    );
    return MastodonToken.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /oauth/revoke
  ///
  /// 発行済みのアクセストークンを無効にする。⚠ Mastodon は `reuse_access_token`
  /// が有効なので、同じアプリ・同じ利用者・同じスコープなら**既存のセッションと
  /// 同じトークン**が返っている。呼ぶ側は、そのトークンで動いているセッションが
  /// 無いと言える場面に限ること（#1372）。
  Future<void> revokeToken({
    required String clientId,
    required String clientSecret,
    required String token,
  }) async {
    await dio.post(
      '/oauth/revoke',
      data: {
        'client_id': clientId,
        'client_secret': clientSecret,
        'token': token,
      },
    );
  }

  /// GET /api/v1/accounts/verify_credentials
  ///
  /// [allowNonfunctional] はログインの直後だけ立てる (#1320)。アカウントが
  /// まだ使えない状態なら [MastodonAccountNotFunctional] を投げる。
  ///
  /// ⚠ ログイン以外では立てない。セッションの復元は 403 を「認証が失効した」と
  /// 読む（`classifyRestoreFailure`）ので、ここで例外を詰め替えると分類が変わる。
  Future<MastodonAccount> verifyCredentials({
    bool allowNonfunctional = false,
  }) async {
    final Response<dynamic> response;
    try {
      response = await dio.get(
        '/api/v1/accounts/verify_credentials',
        queryParameters: allowNonfunctional
            ? {'allow_nonfunctional': 'true'}
            : null,
      );
    } on DioException catch (e) {
      if (allowNonfunctional) {
        final notFunctional = MastodonAccountNotFunctional.fromForbidden(
          e.response,
        );
        if (notFunctional != null) throw notFunctional;
      }
      rethrow;
    }
    final data = response.data as Map<String, dynamic>;
    if (allowNonfunctional) {
      final notFunctional = MastodonAccountNotFunctional.fromState(
        data['state'],
      );
      if (notFunctional != null) throw notFunctional;
    }
    return MastodonAccount.fromJson(data);
  }

  /// GET /api/v1/accounts/:id
  Future<MastodonAccount> getAccount(String id) async {
    final response = await dio.get('/api/v1/accounts/$id');
    return MastodonAccount.fromJson(response.data as Map<String, dynamic>);
  }

  /// GET /api/v1/accounts/lookup
  Future<MastodonAccount?> lookupAccount(String acct) async {
    try {
      final response = await dio.get(
        '/api/v1/accounts/lookup',
        queryParameters: {'acct': acct},
      );
      return MastodonAccount.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  /// GET /api/v1/accounts/:id/featured_tags（プロフィールの掲載タグ・#1075）
  Future<List<MastodonFeaturedTag>> getFeaturedTags(String id) async {
    final response = await dio.get('/api/v1/accounts/$id/featured_tags');
    return (response.data as List)
        .map((e) => MastodonFeaturedTag.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/v1/featured_tags（自分のプロフィールにタグを掲載・#1075）
  Future<MastodonFeaturedTag> createFeaturedTag(String name) async {
    final response = await dio.post(
      '/api/v1/featured_tags',
      data: {'name': name},
    );
    return MastodonFeaturedTag.fromJson(response.data as Map<String, dynamic>);
  }

  /// DELETE /api/v1/featured_tags/:id（掲載を外す・#1075）
  Future<void> deleteFeaturedTag(String id) async {
    await dio.delete('/api/v1/featured_tags/$id');
  }

  /// GET /api/v1/featured_tags/suggestions（最近使ったタグ・#1075）。
  ///
  /// 返るのは `REST::TagSerializer`（`name` / `featuring` 等）の配列。必要なのは
  /// 名前と掲載済みかだけなので DTO を作らずに読む。
  Future<List<({String name, bool featuring})>>
  getFeaturedTagSuggestions() async {
    final response = await dio.get('/api/v1/featured_tags/suggestions');
    return [
      for (final e in response.data as List)
        if (e is Map && e['name'] is String)
          (name: e['name'] as String, featuring: e['featuring'] == true),
    ];
  }

  /// GET /api/v1/accounts/:id/statuses
  Future<List<MastodonStatus>> getAccountStatuses(
    String id, {
    String? maxId,
    int? limit,
    bool? pinned,
    bool? onlyMedia,
    bool? excludeReplies,
  }) async {
    final response = await dio.get(
      '/api/v1/accounts/$id/statuses',
      queryParameters: {
        'max_id': ?maxId,
        'limit': ?limit,
        'pinned': ?pinned,
        'only_media': ?onlyMedia,
        'exclude_replies': ?excludeReplies,
      },
    );
    return (response.data as List)
        .map((e) => MastodonStatus.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// GET /api/v1/accounts/:id/followers
  Future<({List<MastodonAccount> accounts, String? nextMaxId})>
  getAccountFollowers(String id, {String? maxId, int? limit}) async {
    final response = await dio.get(
      '/api/v1/accounts/$id/followers',
      queryParameters: {'max_id': ?maxId, 'limit': ?limit},
    );
    final accounts = (response.data as List)
        .map((e) => MastodonAccount.fromJson(e as Map<String, dynamic>))
        .toList();
    return (accounts: accounts, nextMaxId: _parseLinkNextMaxId(response));
  }

  /// GET /api/v1/accounts/:id/following
  Future<({List<MastodonAccount> accounts, String? nextMaxId})>
  getAccountFollowing(String id, {String? maxId, int? limit}) async {
    final response = await dio.get(
      '/api/v1/accounts/$id/following',
      queryParameters: {'max_id': ?maxId, 'limit': ?limit},
    );
    final accounts = (response.data as List)
        .map((e) => MastodonAccount.fromJson(e as Map<String, dynamic>))
        .toList();
    return (accounts: accounts, nextMaxId: _parseLinkNextMaxId(response));
  }

  /// GET /api/v1/blocks (#1039)
  Future<({List<MastodonAccount> accounts, String? nextMaxId})> getBlocks({
    String? maxId,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/blocks',
      queryParameters: {'max_id': ?maxId, 'limit': ?limit},
    );
    final accounts = (response.data as List)
        .map((e) => MastodonAccount.fromJson(e as Map<String, dynamic>))
        .toList();
    return (accounts: accounts, nextMaxId: _parseLinkNextMaxId(response));
  }

  /// GET /api/v1/mutes (#1039)
  ///
  /// ⚠ **ページングのカーソルは Account の id ではない。**Mastodon はブロック /
  /// ミュートの**関係レコードの id** で切るので、`Link` ヘッダの `max_id` を
  /// そのまま使う（`_parseLinkNextMaxId`）。一覧の最後の account.id を渡すと
  /// ページが飛ぶ。
  Future<({List<MastodonAccount> accounts, String? nextMaxId})> getMutes({
    String? maxId,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/mutes',
      queryParameters: {'max_id': ?maxId, 'limit': ?limit},
    );
    final accounts = (response.data as List)
        .map((e) => MastodonAccount.fromJson(e as Map<String, dynamic>))
        .toList();
    return (accounts: accounts, nextMaxId: _parseLinkNextMaxId(response));
  }

  /// GET /api/v1/domain_blocks (#1455)。要素はドメインの文字列だけ。
  ///
  /// ⚠ カーソルは関係レコードの id で、要素からは取れない（`Link` を使う）。
  /// ⚠ Akkoma は全件を 1 回で返し、`Link` を付けない。
  Future<({List<String> domains, String? nextMaxId})> getDomainBlocks({
    String? maxId,
  }) async {
    final response = await dio.get(
      '/api/v1/domain_blocks',
      queryParameters: {'max_id': ?maxId, 'limit': 100},
    );
    return (
      domains: (response.data as List).whereType<String>().toList(),
      nextMaxId: _parseLinkNextMaxId(response),
    );
  }

  Future<void> blockDomain(String domain) =>
      dio.post('/api/v1/domain_blocks', data: {'domain': domain});

  Future<void> unblockDomain(String domain) =>
      dio.delete('/api/v1/domain_blocks', data: {'domain': domain});

  /// GET /api/v1/statuses/:id/history (#1454)。古い順。
  Future<List<Map<String, dynamic>>> getStatusHistory(String id) async {
    final response = await dio.get('/api/v1/statuses/$id/history');
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// GET /api/v1/statuses/:id/favourited_by
  Future<({List<MastodonAccount> accounts, String? nextMaxId})> getFavouritedBy(
    String id, {
    String? maxId,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/statuses/$id/favourited_by',
      queryParameters: {'max_id': ?maxId, 'limit': ?limit},
    );
    final accounts = (response.data as List)
        .map((e) => MastodonAccount.fromJson(e as Map<String, dynamic>))
        .toList();
    return (accounts: accounts, nextMaxId: _parseLinkNextMaxId(response));
  }

  /// GET /api/v1/statuses/:id/reblogged_by
  Future<({List<MastodonAccount> accounts, String? nextMaxId})> getRebloggedBy(
    String id, {
    String? maxId,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/statuses/$id/reblogged_by',
      queryParameters: {'max_id': ?maxId, 'limit': ?limit},
    );
    final accounts = (response.data as List)
        .map((e) => MastodonAccount.fromJson(e as Map<String, dynamic>))
        .toList();
    return (accounts: accounts, nextMaxId: _parseLinkNextMaxId(response));
  }

  /// Parse the Link header to extract max_id from rel="next".
  static String? _parseLinkNextMaxId(dynamic response) {
    final link = response.headers.value('link');
    if (link == null) return null;
    final nextMatch = RegExp(
      r'<[^>]*[?&]max_id=([^&>]+)[^>]*>;\s*rel="next"',
    ).firstMatch(link);
    return nextMatch?.group(1);
  }

  /// Parse the Link header to extract offset from rel="next" (offset-based
  /// paging; Collections API #802). null when there is no next page.
  static int? _parseLinkNextOffset(dynamic response) =>
      parseNextOffsetFromLink(response.headers.value('link'));

  /// GET /api/v1/accounts/relationships
  Future<List<Map<String, dynamic>>> getRelationships(List<String> ids) async {
    final response = await dio.get(
      '/api/v1/accounts/relationships',
      queryParameters: {'id[]': ids},
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/v1/accounts/:id/follow
  ///
  /// [reblogs] は、この相手のブーストをホームに出すか (#1245)。**フォロー中の
  /// 相手へ送ると、フォローの属性の更新になる。**
  /// ⚠ 省いた属性（`notify` / `languages`）は今の値のまま残る —— サーバーは
  /// 送られたキーだけを書き換える（`Account#follow!`・2026-10-12 にソースで確認）。
  /// なので `reblogs` だけを送ってよい。null なら送らない（従来のフォロー）。
  Future<void> followAccount(String id, {bool? reblogs}) async {
    await dio.post(
      '/api/v1/accounts/$id/follow',
      data: reblogs == null ? null : {'reblogs': reblogs},
    );
  }

  /// POST /api/v1/accounts/:id/unfollow
  Future<void> unfollowAccount(String id) async {
    await dio.post('/api/v1/accounts/$id/unfollow');
  }

  /// POST /api/v1/accounts/:id/mute
  Future<void> muteAccount(String id, {int? duration}) async {
    await dio.post(
      '/api/v1/accounts/$id/mute',
      data: {'duration': duration ?? 0},
    );
  }

  /// POST /api/v1/accounts/:id/unmute
  Future<void> unmuteAccount(String id) async {
    await dio.post('/api/v1/accounts/$id/unmute');
  }

  /// POST /api/v1/accounts/:id/block
  Future<void> blockAccount(String id) async {
    await dio.post('/api/v1/accounts/$id/block');
  }

  /// POST /api/v1/accounts/:id/unblock
  Future<void> unblockAccount(String id) async {
    await dio.post('/api/v1/accounts/$id/unblock');
  }

  // --- Collections (Mastodon 4.6, FEP-7aa9, #722 / #742) ---
  // 応答は adapter によりルート key が付く（index は `collections`、単体は
  // `collection`）。呼び出し側で defensive にアンラップするため、ここでは
  // dynamic のまま返す。

  /// GET /api/v1/accounts/:id/collections（所有コレクション一覧・offset ページング）
  Future<({dynamic data, int? nextOffset})> getAccountCollections(
    String accountId, {
    int? offset,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/accounts/$accountId/collections',
      queryParameters: {'offset': ?offset, 'limit': ?limit},
    );
    return (data: response.data, nextOffset: _parseLinkNextOffset(response));
  }

  /// GET /api/v1/accounts/:id/in_collections（載せられているコレクション一覧・
  /// offset ページング）
  Future<({dynamic data, int? nextOffset})> getInCollections(
    String accountId, {
    int? offset,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/accounts/$accountId/in_collections',
      queryParameters: {'offset': ?offset, 'limit': ?limit},
    );
    return (data: response.data, nextOffset: _parseLinkNextOffset(response));
  }

  /// GET /api/v1/collections/:id（詳細＋accounts）
  Future<Map<String, dynamic>> getCollection(String id) async {
    final response = await dio.get('/api/v1/collections/$id');
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/v1/collections
  Future<dynamic> createCollection(Map<String, dynamic> body) async {
    final response = await dio.post('/api/v1/collections', data: body);
    return response.data;
  }

  /// PATCH /api/v1/collections/:id
  Future<dynamic> updateCollection(String id, Map<String, dynamic> body) async {
    final response = await dio.patch('/api/v1/collections/$id', data: body);
    return response.data;
  }

  /// DELETE /api/v1/collections/:id
  Future<void> deleteCollection(String id) async {
    await dio.delete('/api/v1/collections/$id');
  }

  /// POST /api/v1/collections/:id/items（body: account_id）
  Future<dynamic> addCollectionItem(
    String collectionId,
    String accountId,
  ) async {
    final response = await dio.post(
      '/api/v1/collections/$collectionId/items',
      data: {'account_id': accountId},
    );
    return response.data;
  }

  /// DELETE /api/v1/collections/:id/items/:itemId（所有者がメンバー削除）
  Future<void> removeCollectionItem(String collectionId, String itemId) async {
    await dio.delete('/api/v1/collections/$collectionId/items/$itemId');
  }

  /// POST /api/v1/collections/:id/items/:itemId/revoke（本人が opt-out）
  Future<void> revokeCollectionItem(String collectionId, String itemId) async {
    await dio.post('/api/v1/collections/$collectionId/items/$itemId/revoke');
  }

  /// GET /api/v1/timelines/home
  Future<List<MastodonStatus>> getHomeTimeline({
    String? maxId,
    String? sinceId,
    String? minId,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/timelines/home',
      queryParameters: {
        'max_id': ?maxId,
        'since_id': ?sinceId,
        'min_id': ?minId,
        'limit': ?limit,
      },
    );
    return (response.data as List)
        .map((e) => MastodonStatus.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/v1/statuses
  Future<MastodonStatus> postStatus({
    required String status,
    required String visibility,
    String? inReplyToId,
    String? quoteId,
    String? spoilerText,
    List<String>? mediaIds,
    bool? sensitive,
    String? language,
    List<String>? pollOptions,
    int? pollExpiresIn,
    bool? pollMultiple,
    bool? pollHideTotals,
    String? quoteApprovalPolicy,
    Map<String, String>? extraHeaders,
  }) async {
    final data = <String, dynamic>{
      'status': status,
      'visibility': visibility,
      'in_reply_to_id': ?inReplyToId,
      'quoted_status_id': ?quoteId,
      'spoiler_text': ?spoilerText,
      'media_ids': ?mediaIds,
      'sensitive': ?sensitive,
      'language': ?language,
      'quote_approval_policy': ?quoteApprovalPolicy,
    };
    if (pollOptions != null && pollOptions.isNotEmpty) {
      data['poll'] = {
        'options': pollOptions,
        'expires_in': pollExpiresIn ?? 86400,
        'multiple': pollMultiple ?? false,
        'hide_totals': pollHideTotals ?? false,
      };
    }
    final response = await dio.post(
      '/api/v1/statuses',
      data: data,
      options: extraHeaders != null ? Options(headers: extraHeaders) : null,
    );
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/v1/statuses with scheduled_at.
  /// Returns the raw ScheduledStatus JSON (different from regular Status).
  Future<void> scheduleStatus({
    required String status,
    required String visibility,
    required String scheduledAt,
    String? inReplyToId,
    String? quoteId,
    String? spoilerText,
    List<String>? mediaIds,
    bool? sensitive,
    String? language,
    String? quoteApprovalPolicy,
    Map<String, String>? extraHeaders,
  }) async {
    await dio.post(
      '/api/v1/statuses',
      data: {
        'status': status,
        'visibility': visibility,
        'scheduled_at': scheduledAt,
        'in_reply_to_id': ?inReplyToId,
        'quoted_status_id': ?quoteId,
        'spoiler_text': ?spoilerText,
        'media_ids': ?mediaIds,
        'sensitive': ?sensitive,
        'language': ?language,
        'quote_approval_policy': ?quoteApprovalPolicy,
      },
      options: extraHeaders != null ? Options(headers: extraHeaders) : null,
    );
  }

  /// GET /api/v1/scheduled_statuses
  ///
  /// ⚠ **`limit` を送らないと 20 件で黙って切れる** (#1202)。上限は 40
  /// （`DEFAULT_STATUSES_LIMIT * 2`）。続きは `Link` ヘッダの `max_id`。
  Future<({List<ScheduledPost> posts, String? nextMaxId})>
  getScheduledStatuses({String? maxId, int? limit}) async {
    final response = await dio.get(
      '/api/v1/scheduled_statuses',
      queryParameters: {'max_id': ?maxId, 'limit': ?limit},
    );
    final posts = (response.data as List).map((e) {
      final json = e as Map<String, dynamic>;
      final params = json['params'] as Map<String, dynamic>? ?? {};
      return ScheduledPost(
        id: json['id'] as String,
        scheduledAt: DateTime.parse(json['scheduled_at'] as String),
        content: params['text'] as String?,
        spoilerText: params['spoiler_text'] as String?,
        visibility: params['visibility'] as String?,
        mediaIds:
            (json['media_attachments'] as List?)
                ?.map((m) => (m as Map<String, dynamic>)['id'] as String)
                .toList() ??
            [],
      );
    }).toList();
    return (posts: posts, nextMaxId: _parseLinkNextMaxId(response));
  }

  /// PUT /api/v1/scheduled_statuses/:id — 予約の時刻を変える (#1212)。
  ///
  /// ⚠ **標準 API で予約投稿に対してできる唯一の編集。**上流は
  /// `params.permit(:scheduled_at)` で、本文やタグは受けない。
  /// ⚠ 5 分後より手前の時刻は 422 になる。
  Future<void> updateScheduledStatusTime(
    String id,
    DateTime scheduledAt,
  ) async {
    await dio.put(
      '/api/v1/scheduled_statuses/$id',
      data: {'scheduled_at': scheduledAt.toUtc().toIso8601String()},
    );
  }

  /// DELETE /api/v1/scheduled_statuses/:id
  Future<void> deleteScheduledStatus(String id) async {
    await dio.delete('/api/v1/scheduled_statuses/$id');
  }

  /// GET /api/v1/statuses/:id
  Future<MastodonStatus> getStatus(String id) async {
    final response = await dio.get('/api/v1/statuses/$id');
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// GET /api/v1/statuses/:id/context
  /// Returns { ancestors: [Status], descendants: [Status] }.
  Future<({List<MastodonStatus> ancestors, List<MastodonStatus> descendants})>
  getStatusContext(String id) async {
    final response = await dio.get('/api/v1/statuses/$id/context');
    final data = response.data as Map<String, dynamic>;
    return (
      ancestors: (data['ancestors'] as List)
          .map((e) => MastodonStatus.fromJson(e as Map<String, dynamic>))
          .toList(),
      descendants: (data['descendants'] as List)
          .map((e) => MastodonStatus.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }

  /// POST /api/v1/statuses/:id/favourite
  Future<MastodonStatus> favouriteStatus(String id) async {
    final response = await dio.post('/api/v1/statuses/$id/favourite');
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/v1/statuses/:id/unfavourite
  Future<MastodonStatus> unfavouriteStatus(String id) async {
    final response = await dio.post('/api/v1/statuses/$id/unfavourite');
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/v1/statuses/:id/reblog
  Future<MastodonStatus> reblogStatus(String id, {String? visibility}) async {
    final response = await dio.post(
      '/api/v1/statuses/$id/reblog',
      data: visibility != null ? {'visibility': visibility} : null,
    );
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/v1/statuses/:id/unreblog
  Future<MastodonStatus> unreblogStatus(String id) async {
    final response = await dio.post('/api/v1/statuses/$id/unreblog');
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/v1/statuses/:id/pin
  Future<MastodonStatus> pinStatus(String id) async {
    final response = await dio.post('/api/v1/statuses/$id/pin');
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/v1/statuses/:id/unpin
  Future<MastodonStatus> unpinStatus(String id) async {
    final response = await dio.post('/api/v1/statuses/$id/unpin');
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/v1/statuses/:id/bookmark
  Future<MastodonStatus> bookmarkStatus(String id) async {
    final response = await dio.post('/api/v1/statuses/$id/bookmark');
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/v1/statuses/:id/unbookmark
  Future<MastodonStatus> unbookmarkStatus(String id) async {
    final response = await dio.post('/api/v1/statuses/$id/unbookmark');
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/v1/statuses/:id/mute — 会話（スレッド）のミュート (#1208)。
  ///
  /// ⚠ 人のミュート（`/api/v1/accounts/:id/mute`）とは別物。投稿の会話から
  /// 自分へ届く通知だけを止める。[id] は会話のどの投稿でもよい。
  Future<MastodonStatus> muteConversation(String id) async {
    final response = await dio.post('/api/v1/statuses/$id/mute');
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/v1/statuses/:id/unmute
  Future<MastodonStatus> unmuteConversation(String id) async {
    final response = await dio.post('/api/v1/statuses/$id/unmute');
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// GET /api/v1/notifications
  ///
  /// [excludeTypes] は出さない種別のサーバー側名 (#1042)。⚠ **許可リスト
  /// (`types[]`) ではなく拒否リストを使う**理由は [NotificationQuery.excludeTypes]
  /// の doc が正本。
  ///
  /// [supportedTypes] は capsicum が名前を知っている種別 (#1042)。⚠⚠ **送らないと
  /// `fallback` は永久に来ない**（`NotificationFallbackConcern#needs_fallback?` が
  /// `supported_notification_types.nil?` で即 false を返す）。
  ///
  /// ⚠ **配列のキーには自分で `[]` を付ける。**dio の既定 `ListFormat.multi` は
  /// キーを加工しないので、`'exclude_types': [...]` と書くと
  /// `exclude_types=favourite` になって Rails が配列として読まない。
  Future<List<MastodonNotification>> getNotifications({
    String? maxId,
    String? sinceId,
    int? limit,
    List<String> excludeTypes = const [],
    List<String> supportedTypes = const [],
    List<SkippedPost>? skipped,
  }) async {
    final response = await dio.get(
      '/api/v1/notifications',
      queryParameters: {
        'max_id': ?maxId,
        'since_id': ?sinceId,
        'limit': ?limit,
        if (excludeTypes.isNotEmpty) 'exclude_types[]': excludeTypes,
        if (supportedTypes.isNotEmpty) 'supported_types[]': supportedTypes,
      },
    );
    // 1 件でも fromJson が throw するとページ全体が読めなくなるため、
    // 壊れた通知だけ skip する（タイムライン側の _safeConvert と同じ方針）。
    // Mastodon 4.6 の collection (#741) など新フィールドを非準拠サーバーが
    // 非整形で返したときに通知一覧が丸ごと空になるのを防ぐ。
    // ⚠ 読み飛ばしの本体は [_parseEach]（v2 と同じヘルパー・#1251）。
    return _parseEach(
      response.data,
      MastodonNotification.fromJson,
      'notification',
      skipped: skipped,
    );
  }

  /// GET /api/v2/notifications — 束ねられた通知 (#1048)。
  ///
  /// ⚠⚠ **v1 と違い 1 個の Map が返る。**アカウントと投稿は重複排除されて
  /// トップレベルの配列に載り、グループは ID で参照する
  /// （[MastodonGroupedNotifications] の doc が正本）。
  ///
  /// ⚠ **`expand_accounts` は送らない。**既定の `full` のままにする。
  /// `partial_avatars` にすると代表アカウントの 2 人目以降が
  /// `partial_accounts`（アバターだけ）へ移り、表示名も絵文字も引けなくなる。
  ///
  /// ⚠ **v2 を持たないサーバーがある。**Mastodon 4.3 未満と、v1 だけ実装した
  /// 互換サーバー。ここでは判定せず [DioException] をそのまま投げるので、
  /// 呼び出し側が v1 へ落とすこと。
  Future<MastodonGroupedNotifications> getGroupedNotifications({
    String? maxId,
    String? sinceId,
    int? limit,
    List<String> excludeTypes = const [],
    List<String> supportedTypes = const [],
    List<SkippedPost>? skipped,
  }) async {
    final response = await dio.get(
      '/api/v2/notifications',
      queryParameters: {
        'max_id': ?maxId,
        'since_id': ?sinceId,
        'limit': ?limit,
        if (excludeTypes.isNotEmpty) 'exclude_types[]': excludeTypes,
        if (supportedTypes.isNotEmpty) 'supported_types[]': supportedTypes,
      },
    );
    // ⚠⚠ **一括で `fromJson` しない** (#1236)。`accounts[]` / `statuses[]` /
    // `notification_groups[]` のどれか 1 要素が読めないだけで、そのページを含む
    // 通知一覧が丸ごとエラーになる。⚠ 投げられるのは `TypeError` 等で
    // `DioException` ではないので、アダプタの v1 への切り替えにも入らない。
    // v1 の [getNotifications] と同じく、壊れた要素だけ読み飛ばす。
    //
    // ⚠ **200 で Map 以外が返ることがある** (#1251)。v2 のパスに v1 の形（配列）を
    // 返す互換サーバー等。`as Map` で受けると `TypeError` になり、アダプタの
    // v1 への切り替え（`DioException` を見ている）に入らないまま通知が出ない。
    final data = response.data;
    if (data is! Map<String, dynamic>) {
      throw const MastodonGroupedNotificationsUnsupported();
    }
    final rawGroups = data['notification_groups'];
    final notificationGroups = _parseEach(
      rawGroups,
      MastodonNotificationGroup.fromJson,
      'notification group',
      skipped: skipped,
      idKey: 'group_key',
    );
    // ⚠⚠ **1 つも読めないページは、空のページとして返さない。**呼び出し側は
    // 空を「通知が無い / ここで終わり」と読むので、サーバーがグループを返して
    // いるのに全滅した回は、**通知が黙って消えて手掛かりも残らない**。
    // 飛ばすのは「読めるものが残っている」ときだけにし、全滅は失敗として返す。
    if (notificationGroups.isEmpty &&
        rawGroups is List &&
        rawGroups.isNotEmpty) {
      throw const FormatException('no readable notification group in the page');
    }
    return MastodonGroupedNotifications(
      accounts: _parseEach(
        data['accounts'],
        MastodonAccount.fromJson,
        'grouped notification account',
        skipped: skipped,
      ),
      statuses: _parseEach(
        data['statuses'],
        MastodonStatus.fromJson,
        'grouped notification status',
        skipped: skipped,
      ),
      notificationGroups: notificationGroups,
    );
  }

  /// [raw] の各要素を [fromJson] で読み、読めない要素だけ飛ばす (#1236)。
  ///
  /// ⚠ 生の例外を出さない（#1035-B3）。FormatException は source（＝生 JSON の
  /// 断片＝投稿本文）を、NoSuchMethodError は receiver の toString を含む。
  /// `developer.log` は Sentry breadcrumb にはならないが、Linux の
  /// `~/.local/share/capsicum/logs/` や logcat / Console.app に残る。
  ///
  /// [skipped] を渡すと、飛ばした要素をそこへ積む (#1251)。⚠ **開発ログだけに
  /// 残すと Sentry に届かない。**アダプター層で落ちたぶん（`_safeConvert`）は
  /// `skipped_in_batch` つきで出るので、同じ「読めない通知」でも層によって
  /// 見えたり見えなかったりしていた。呼び出し側が応答の `skippedPosts` へ
  /// 合流させる。[idKey] は要素の id を引くキー（グループは `group_key`）。
  List<T> _parseEach<T>(
    Object? raw,
    T Function(Map<String, dynamic>) fromJson,
    String what, {
    List<SkippedPost>? skipped,
    String idKey = 'id',
  }) {
    if (raw is! List) return const [];
    final out = <T>[];
    for (final e in raw) {
      try {
        out.add(fromJson(e as Map<String, dynamic>));
      } catch (err) {
        final reason = describeConversionFailure(err);
        developer.log('skipping malformed $what: $reason', name: 'capsicum');
        skipped?.add(
          SkippedPost(
            // ⚠ id が読めない要素もある（要素が Map ですらない等）。
            id: e is Map ? (e[idKey]?.toString() ?? '?') : '?',
            error: '$what: $reason',
          ),
        );
      }
    }
    return out;
  }

  /// GET /api/v1/conversations
  /// Returns the last_status from each conversation (DM thread) along with
  /// the cursor for the next (older) page.
  ///
  /// ⚠⚠ **カーソルは会話の id ではない** (#1266)。サーバーは `max_id` を
  /// **会話の最後の投稿の id**（`last_status_id`）と比べるので、会話の id（小さい
  /// 連番）を送ると空が返って打ち切られる。`nextMaxId` は `Link` ヘッダの
  /// `rel="next"` から取る。ヘッダが無い応答（最後のページ・ヘッダを落とす
  /// 中継）では、`last_status` を持つ最後の会話の投稿 id に倒す。
  ///
  /// `rawCount` は応答に入っていた会話の数（`last_status` が無いものも数える）。
  /// 満ページかどうかの判定に使うので、`statuses` の長さで代用しない。
  ///
  /// `conversations` は、`last_status` を持つ会話ごとの id と未読 (#1206)。
  /// 既読・削除は会話に対する操作なので、投稿から会話を引けるように返す。
  Future<
    ({
      List<MastodonStatus> statuses,
      String? nextMaxId,
      int rawCount,
      List<({String id, bool unread, String lastStatusId})> conversations,
    })
  >
  getConversations({String? maxId, String? sinceId, int? limit}) async {
    final response = await dio.get(
      '/api/v1/conversations',
      queryParameters: {
        'max_id': ?maxId,
        'since_id': ?sinceId,
        'limit': ?limit,
      },
    );
    final conversations = response.data as List;
    String? lastStatusId;
    final statuses = <MastodonStatus>[];
    final refs = <({String id, bool unread, String lastStatusId})>[];
    for (final e in conversations) {
      final m = e as Map<String, dynamic>;
      final id = m['id']?.toString();
      final lastStatus = m['last_status'];
      if (lastStatus != null) {
        final status = MastodonStatus.fromJson(
          lastStatus as Map<String, dynamic>,
        );
        statuses.add(status);
        lastStatusId = status.id;
        if (id != null) {
          refs.add((
            id: id,
            unread: m['unread'] == true,
            lastStatusId: status.id,
          ));
        }
      }
    }
    return (
      statuses: statuses,
      nextMaxId: _parseLinkNextMaxId(response) ?? lastStatusId,
      rawCount: conversations.length,
      conversations: refs,
    );
  }

  /// POST /api/v1/conversations/:id/read (#1206)
  Future<void> markConversationRead(String id) async {
    await dio.post('/api/v1/conversations/$id/read');
  }

  /// DELETE /api/v1/conversations/:id (#1206)
  ///
  /// ⚠ 消えるのは自分の一覧の会話だけで、投稿そのものは消えない。
  Future<void> deleteConversation(String id) async {
    await dio.delete('/api/v1/conversations/$id');
  }

  /// POST /api/v2/media
  ///
  /// v2 は小さいファイルには 200 + 完全な JSON を即返すが、大きいファイルには
  /// **202 + `url` が null** を返してトランスコードを非同期化する。その場合は
  /// 処理完了まで `GET /api/v1/media/:id` でポーリングする（下の 202 分岐）。
  /// モロヘイヤ経由でも安定して動作する。（同期のみの v1 は deprecated 方向で、
  /// #960 で doc を実装に合わせた）
  Future<MastodonMediaAttachment> uploadMedia(
    String filePath, {
    String? mimeType,
  }) async {
    final fileName = filePath.split('/').last;
    final mediaType = mimeType != null ? MediaType.parse(mimeType) : null;

    Future<FormData> buildFormData() async => FormData.fromMap({
      'file': await MultipartFile.fromFile(
        filePath,
        filename: fileName,
        contentType: mediaType,
      ),
    });

    final formData = await buildFormData();
    final response = await dio.post(
      '/api/v2/media',
      data: formData,
      options: Options(
        extra: {RateLimitInterceptor.formDataFactoryKey: buildFormData},
        // ファイル転送とサーバー側の変換待ちを既定タイムアウトで切らない (#900)。
        sendTimeout: kAdapterUploadTimeout,
        receiveTimeout: kAdapterUploadTimeout,
        validateStatus: (status) =>
            status != null && status >= 200 && status < 300,
      ),
    );
    final media = MastodonMediaAttachment.fromJson(
      response.data as Map<String, dynamic>,
    );

    // v2 は大きいファイルに対して 202 を返し、url が null になる。
    // 処理完了まで GET /api/v1/media/:id でポーリングする。
    if (response.statusCode == 202) {
      return _waitForMediaProcessing(media.id);
    }
    return media;
  }

  /// メディア処理の完了をポーリングで待つ。
  /// 206（処理中）→ リトライ、200（完了）→ 返却。
  Future<MastodonMediaAttachment> _waitForMediaProcessing(
    String id, {
    int maxAttempts = 30,
    Duration interval = const Duration(seconds: 1),
  }) async {
    for (var i = 0; i < maxAttempts; i++) {
      await Future<void>.delayed(interval);
      try {
        final response = await dio.get(
          '/api/v1/media/$id',
          options: Options(
            validateStatus: (status) =>
                status != null && (status == 200 || status == 206),
          ),
        );
        if (response.statusCode == 200) {
          return MastodonMediaAttachment.fromJson(
            response.data as Map<String, dynamic>,
          );
        }
        // 206: まだ処理中 → 次のループで再試行
      } on DioException {
        // ネットワークエラー等 → 次のループで再試行
      }
    }
    throw StateError('Media processing timed out for $id');
  }

  /// PUT /api/v1/media/:id
  Future<MastodonMediaAttachment> updateMedia(
    String id, {
    String? description,
  }) async {
    final response = await dio.put(
      '/api/v1/media/$id',
      data: {'description': ?description},
    );
    return MastodonMediaAttachment.fromJson(
      response.data as Map<String, dynamic>,
    );
  }

  /// PUT /api/v1/statuses/:id — 投稿済みメディアの説明（ALT）を書き換える
  /// (#121)。
  ///
  /// ⚠ **モロヘイヤ経由でしか呼んではいけない。**Mastodon の
  /// `UpdateStatusService` は「送らなかったパラメータ」を現状維持ではなく
  /// **空で更新**として扱う（`update_options` がハッシュリテラルなので値が
  /// nil でも `key?` が true になる）。素直に `media_attributes` だけ送ると、
  /// ALT が反映されないうえ **投稿から添付が全部外れ、CW と閲覧注意も消える**
  /// （mulukhiya#4589）。
  ///
  /// モロヘイヤ 5.34.0 以降はこの PUT を受けると `/source` と `fetch_status`
  /// から `status` / `spoiler_text` / `sensitive` / `media_ids` を補完して
  /// 上流へ送り直す。**つまり現状維持の責任はモロヘイヤ側にあり、capsicum は
  /// 変更したい `media_attributes` だけを送る。**
  ///
  /// `X-Mulukhiya-Purpose: media_update` は必須。nginx 前段の
  /// `$status_put_backend` map が Purpose の無い外部 PUT を **405** で弾く
  /// （mulukhiya#4474）ため、付けないと本体の編集要求として拒否される。
  Future<void> updateStatusMediaAttributes(
    String statusId, {
    required List<Map<String, dynamic>> mediaAttributes,
  }) async {
    await dio.put(
      '/api/v1/statuses/$statusId',
      data: {'media_attributes': mediaAttributes},
      options: Options(headers: const {'X-Mulukhiya-Purpose': 'media_update'}),
    );
  }

  /// GET /api/v1/follow_requests (#1040)
  ///
  /// ⚠ **ページングは `Link` ヘッダの `max_id`。**返るのは Account だが、
  /// カーソルは**申請レコードの内部 id** なので account.id からは作れない。
  Future<({List<MastodonAccount> accounts, String? nextMaxId})>
  getFollowRequests({String? maxId, int? limit}) async {
    final response = await dio.get(
      '/api/v1/follow_requests',
      queryParameters: {'max_id': ?maxId, 'limit': ?limit},
    );
    final accounts = (response.data as List)
        .map((e) => MastodonAccount.fromJson(e as Map<String, dynamic>))
        .toList();
    return (accounts: accounts, nextMaxId: _parseLinkNextMaxId(response));
  }

  /// POST /api/v1/follow_requests/:id/authorize (#1040)
  ///
  /// ⚠ `:id` は**申請者の account id**。申請レコードの id ではない。
  Future<void> authorizeFollowRequest(String accountId) async {
    await dio.post('/api/v1/follow_requests/$accountId/authorize');
  }

  /// POST /api/v1/follow_requests/:id/reject (#1040)
  Future<void> rejectFollowRequest(String accountId) async {
    await dio.post('/api/v1/follow_requests/$accountId/reject');
  }

  /// GET /api/v1/favourites (#1071)
  ///
  /// ⚠⚠ **`max_id` に渡すのは status の id ではない。**このエンドポイントは
  /// **お気に入りレコードの内部 id** でページングするので、`Link` ヘッダから
  /// 取った値を次の `max_id` にそのまま渡す。status の id を渡すとページが飛ぶ。
  Future<({List<MastodonStatus> statuses, String? nextMaxId})> getFavourites({
    String? maxId,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/favourites',
      queryParameters: {'max_id': ?maxId, 'limit': ?limit},
    );
    final statuses = (response.data as List)
        .map((e) => MastodonStatus.fromJson(e as Map<String, dynamic>))
        .toList();
    return (statuses: statuses, nextMaxId: _parseLinkNextMaxId(response));
  }

  /// GET /api/v1/statuses/:id/quotes (#1072)
  ///
  /// その投稿を引用している投稿の一覧。⚠ **ユーザー一覧ではなく投稿一覧**なので
  /// `favourited_by` / `reblogged_by` とは戻り値の型が違う。
  Future<({List<MastodonStatus> statuses, String? nextMaxId})> getQuotes(
    String id, {
    String? maxId,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/statuses/$id/quotes',
      queryParameters: {'max_id': ?maxId, 'limit': ?limit},
    );
    final statuses = (response.data as List)
        .map((e) => MastodonStatus.fromJson(e as Map<String, dynamic>))
        .toList();
    return (statuses: statuses, nextMaxId: _parseLinkNextMaxId(response));
  }

  /// POST /api/v1/statuses/:id/quotes/:quoting_status_id/revoke (#1213)
  ///
  /// 自分の投稿（[id]）への引用（[quotingStatusId]）を撤回する。戻り値は
  /// 引用した側の投稿（`quote.state` が `revoked` になる）。
  Future<MastodonStatus> revokeQuote(String id, String quotingStatusId) async {
    final response = await dio.post(
      '/api/v1/statuses/$id/quotes/$quotingStatusId/revoke',
    );
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// PUT /api/v1/statuses/:id/interaction_policy (#1213)
  ///
  /// 投稿したあとに引用の許可を変える。⚠ 送るのは `quote_approval_policy` だけ
  /// （本文や公開範囲には触らない。投稿の編集とは別の口）。
  Future<MastodonStatus> updateInteractionPolicy(
    String id, {
    required String quoteApprovalPolicy,
  }) async {
    final response = await dio.put(
      '/api/v1/statuses/$id/interaction_policy',
      data: {'quote_approval_policy': quoteApprovalPolicy},
    );
    return MastodonStatus.fromJson(response.data as Map<String, dynamic>);
  }

  /// GET /api/v1/bookmarks
  Future<List<MastodonStatus>> getBookmarks({
    String? maxId,
    String? sinceId,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/bookmarks',
      queryParameters: {
        'max_id': ?maxId,
        'since_id': ?sinceId,
        'limit': ?limit,
      },
    );
    return (response.data as List)
        .map((e) => MastodonStatus.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// GET /api/v1/announcements
  Future<List<MastodonAnnouncement>> getAnnouncements() async {
    final response = await dio.get('/api/v1/announcements');
    return (response.data as List)
        .map((e) => MastodonAnnouncement.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/v1/announcements/:id/dismiss
  Future<void> dismissAnnouncement(String id) async {
    await dio.post('/api/v1/announcements/$id/dismiss');
  }

  /// PUT /api/v1/announcements/:id/reactions/:name (#819)
  ///
  /// [name] は Unicode 絵文字またはカスタム絵文字の shortcode（コロン無し）。
  /// パスに載るためエンコードする。
  Future<void> putAnnouncementReaction(String id, String name) async {
    await dio.put(
      '/api/v1/announcements/$id/reactions/${Uri.encodeComponent(name)}',
    );
  }

  /// DELETE /api/v1/announcements/:id/reactions/:name (#819)
  Future<void> deleteAnnouncementReaction(String id, String name) async {
    await dio.delete(
      '/api/v1/announcements/$id/reactions/${Uri.encodeComponent(name)}',
    );
  }

  /// DELETE /api/v1/statuses/:id
  Future<void> deleteStatus(String id) async {
    await dio.delete('/api/v1/statuses/$id');
  }

  /// GET /api/v1/notifications/unread_count (#1207)
  ///
  /// サーバーが marker（`last_read_id`）より新しい通知を数えて返す。capsicum は
  /// 通知一覧で marker を保存しているので、読んだぶんはここから減る。
  /// ⚠ **上限つき**（既定 100 件で頭打ち）。バッジの数字としては足りる。
  /// ⚠ 4.3 より前のサーバーには無い（404）。呼び出し側で握る。
  Future<int> getNotificationUnreadCount() async {
    final response = await dio.get('/api/v1/notifications/unread_count');
    final data = response.data as Map<String, dynamic>;
    return (data['count'] as num?)?.toInt() ?? 0;
  }

  /// GET /api/v1/annual_reports/:year/state (#1467)
  ///
  /// `available` / `eligible` / `generating` / `ineligible` のどれか。
  Future<String?> getAnnualReportState(int year) async {
    final response = await dio.get('/api/v1/annual_reports/$year/state');
    final data = response.data;
    if (data is! Map<String, dynamic>) return null;
    return data['state'] as String?;
  }

  /// POST /api/v1/annual_reports/:year/generate (#1467)
  ///
  /// 202 で返り、作成は非同期。作成済み・期間外なら空の 200。
  Future<void> generateAnnualReport(int year) async {
    await dio.post('/api/v1/annual_reports/$year/generate');
  }

  /// GET /api/v1/annual_reports/:year の `annual_reports[].share_url` (#1467)
  Future<String?> getAnnualReportShareUrl(int year) async {
    final response = await dio.get('/api/v1/annual_reports/$year');
    final data = response.data;
    if (data is! Map<String, dynamic>) return null;
    final reports = data['annual_reports'];
    if (reports is! List) return null;
    for (final report in reports) {
      if (report is! Map<String, dynamic>) continue;
      if ((report['year'] as num?)?.toInt() != year) continue;
      return report['share_url'] as String?;
    }
    return null;
  }

  /// POST /api/v1/reports
  ///
  /// ⚠⚠ **[forward] を送らないと、リモートの相手のサーバーへは届かない**
  /// (#1203)。サーバーの既定は「転送しない」。
  ///
  /// [category] は `spam` / `legal` / `violation` / `other`。null なら送らない
  /// （サーバーは `other` として受ける）。⚠ `violation` は [ruleIds] が 1 つ以上
  /// 要る（空だとサーバーが断る・#1257）。
  Future<void> createReport(
    String accountId, {
    List<String>? statusIds,
    String? comment,
    bool? forward,
    String? category,
    List<String>? ruleIds,
  }) async {
    await dio.post(
      '/api/v1/reports',
      data: {
        'account_id': accountId,
        'status_ids': ?statusIds,
        'comment': ?comment,
        'forward': ?forward,
        'category': ?category,
        'rule_ids': ?ruleIds,
      },
    );
  }

  /// GET /api/v1/accounts/search
  Future<List<MastodonAccount>> searchAccounts(
    String query, {
    int? limit,
    bool? resolve,
  }) async {
    final response = await dio.get(
      '/api/v1/accounts/search',
      queryParameters: {'q': query, 'limit': ?limit, 'resolve': ?resolve},
    );
    return (response.data as List)
        .map((e) => MastodonAccount.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// GET /api/v2/search
  ///
  /// ⚠⚠ **`offset` は `type` を指定したときしか効かない** (#1202)。サーバーの
  /// `SearchService` が `type` 無しのとき offset を 0 に落とすので、種別を
  /// 混ぜたまま送ると**同じ 1 ページ目が返り続ける**。
  Future<Map<String, dynamic>> search(
    String query, {
    String? type,
    bool? resolve,
    int? limit,
    int? offset,
  }) async {
    assert(offset == null || type != null, 'offset は type と一緒に送る');
    final response = await dio.get(
      '/api/v2/search',
      queryParameters: {
        'q': query,
        'type': ?type,
        'resolve': ?resolve,
        'limit': ?limit,
        'offset': ?offset,
      },
    );
    return response.data as Map<String, dynamic>;
  }

  /// GET /api/v1/custom_emojis
  Future<List<Map<String, dynamic>>> getCustomEmojis() async {
    final response = await dio.get('/api/v1/custom_emojis');
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// GET /api/v1/timelines/tag/:hashtag
  Future<List<MastodonStatus>> getTagTimeline(
    String hashtag, {
    String? maxId,
    String? sinceId,
    int? limit,
    List<String>? all,
    List<String>? any,
    List<String>? none,
  }) async {
    // パスのタグと `any[]` が OR、`all[]` が AND、`none[]` が除外になる
    // （サーバーの `TagFeed`・#1209）。
    final response = await dio.get(
      '/api/v1/timelines/tag/${Uri.encodeComponent(hashtag)}',
      queryParameters: {
        'max_id': ?maxId,
        'since_id': ?sinceId,
        'limit': ?limit,
        if (all != null && all.isNotEmpty) 'all[]': all,
        if (any != null && any.isNotEmpty) 'any[]': any,
        if (none != null && none.isNotEmpty) 'none[]': none,
      },
    );
    return (response.data as List)
        .map((e) => MastodonStatus.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// GET /api/v1/timelines/public
  Future<List<MastodonStatus>> getPublicTimeline({
    bool? local,
    bool? remote,
    String? maxId,
    String? sinceId,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/timelines/public',
      queryParameters: {
        'local': ?local,
        'remote': ?remote,
        'max_id': ?maxId,
        'since_id': ?sinceId,
        'limit': ?limit,
      },
    );
    return (response.data as List)
        .map((e) => MastodonStatus.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// GET /api/v1/lists
  Future<List<MastodonList>> getLists() async {
    final response = await dio.get('/api/v1/lists');
    return (response.data as List)
        .map((e) => MastodonList.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/v1/lists
  Future<MastodonList> createList(String title) async {
    final response = await dio.post('/api/v1/lists', data: {'title': title});
    return MastodonList.fromJson(response.data as Map<String, dynamic>);
  }

  /// PUT /api/v1/lists/:id
  Future<MastodonList> updateList(String id, String title) async {
    final response = await dio.put('/api/v1/lists/$id', data: {'title': title});
    return MastodonList.fromJson(response.data as Map<String, dynamic>);
  }

  /// PUT /api/v1/lists/:id — リストの設定だけを変える (#1211)。
  ///
  /// ⚠ **渡した項目だけを送る。**`title` は送らない（上流は
  /// `params.permit(:title, :replies_policy, :exclusive)` の部分更新）。
  Future<MastodonList> updateListSettings(
    String id, {
    String? repliesPolicy,
    bool? exclusive,
  }) async {
    final response = await dio.put(
      '/api/v1/lists/$id',
      data: {'replies_policy': ?repliesPolicy, 'exclusive': ?exclusive},
    );
    return MastodonList.fromJson(response.data as Map<String, dynamic>);
  }

  /// DELETE /api/v1/lists/:id
  Future<void> deleteList(String id) async {
    await dio.delete('/api/v1/lists/$id');
  }

  /// GET /api/v2/filters (#1047)。キーワード込みで返る（`rules_requested`）。
  Future<List<Map<String, dynamic>>> getFilters() async {
    final response = await dio.get('/api/v2/filters');
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/v2/filters (#1047)。
  Future<Map<String, dynamic>> createFilter(Map<String, dynamic> body) async {
    final response = await dio.post('/api/v2/filters', data: body);
    return response.data as Map<String, dynamic>;
  }

  /// PUT /api/v2/filters/:id (#1047)。キーワードの増減は
  /// `keywords_attributes[]` の `id` / `_destroy` で同じ要求に載せる。
  Future<Map<String, dynamic>> updateFilter(
    String id,
    Map<String, dynamic> body,
  ) async {
    final response = await dio.put('/api/v2/filters/$id', data: body);
    return response.data as Map<String, dynamic>;
  }

  /// DELETE /api/v2/filters/:id (#1047)。
  Future<void> deleteFilter(String id) async {
    await dio.delete('/api/v2/filters/$id');
  }

  /// GET /api/v1/lists/:id/accounts
  ///
  /// ⚠⚠ **`limit=0` を外さない** (#1202)。送らないと 40 人で黙って切れ、
  /// 41 人目以降が「居ない」ように見える。`0` は「全件」を意味する
  /// Mastodon 固有の約束（`Lists::AccountsController#unlimited?`）。
  Future<List<MastodonAccount>> getListAccounts(String listId) async {
    final response = await dio.get(
      '/api/v1/lists/$listId/accounts',
      queryParameters: {'limit': 0},
    );
    return (response.data as List)
        .map((e) => MastodonAccount.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/v1/lists/:id/accounts
  Future<void> addListAccounts(String listId, List<String> accountIds) async {
    await dio.post(
      '/api/v1/lists/$listId/accounts',
      data: {'account_ids': accountIds},
    );
  }

  /// DELETE /api/v1/lists/:id/accounts
  Future<void> removeListAccounts(
    String listId,
    List<String> accountIds,
  ) async {
    await dio.delete(
      '/api/v1/lists/$listId/accounts',
      data: {'account_ids': accountIds},
    );
  }

  /// GET /api/v1/timelines/list/:id
  Future<List<MastodonStatus>> getListTimeline(
    String listId, {
    String? maxId,
    String? sinceId,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/timelines/list/$listId',
      queryParameters: {
        'max_id': ?maxId,
        'since_id': ?sinceId,
        'limit': ?limit,
      },
    );
    return (response.data as List)
        .map((e) => MastodonStatus.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// GET /api/v1/tags/:name
  Future<Map<String, dynamic>> getTag(String name) async {
    final response = await dio.get('/api/v1/tags/$name');
    return response.data as Map<String, dynamic>;
  }

  /// GET /api/v1/followed_tags (#1070)
  ///
  /// ⚠ **ページングは `Link` ヘッダの `max_id`。**返る Tag entity には id が
  /// 無い（`name` / `url` / `history` だけ）ので、一覧の中身からカーソルは
  /// 作れない。ヘッダを見るしかない。
  Future<({List<String> names, String? nextMaxId})> getFollowedTags({
    String? maxId,
    int? limit,
  }) async {
    final response = await dio.get(
      '/api/v1/followed_tags',
      queryParameters: {'max_id': ?maxId, 'limit': ?limit},
    );
    final names = (response.data as List)
        .map((e) => (e as Map<String, dynamic>)['name'] as String)
        .toList();
    return (names: names, nextMaxId: _parseLinkNextMaxId(response));
  }

  /// POST /api/v1/tags/:name/follow
  Future<void> followTag(String name) async {
    await dio.post('/api/v1/tags/$name/follow');
  }

  /// POST /api/v1/tags/:name/unfollow
  Future<void> unfollowTag(String name) async {
    await dio.post('/api/v1/tags/$name/unfollow');
  }

  Future<void> votePoll(String pollId, List<int> choices) async {
    await dio.post('/api/v1/polls/$pollId/votes', data: {'choices': choices});
  }

  /// GET /api/v1/markers
  Future<Map<String, dynamic>> getMarkers(List<String> timelines) async {
    final response = await dio.get(
      '/api/v1/markers',
      queryParameters: {'timeline[]': timelines},
    );
    return response.data as Map<String, dynamic>;
  }

  /// GET /api/v1/instance
  Future<Map<String, dynamic>> getInstanceV1() async {
    final response = await dio.get('/api/v1/instance');
    return response.data as Map<String, dynamic>;
  }

  /// GET /api/v1/instance/rules (#1257)
  ///
  /// 通報の `rule_ids` に使う。⚠ サーバー情報の画面が使う `rules`（v2 / v1 の
  /// instance）は文字列しか持ち帰っていないので、id はこちらで取る。
  Future<List<Map<String, dynamic>>> getInstanceRules() async {
    final response = await dio.get('/api/v1/instance/rules');
    return (response.data as List<dynamic>).cast<Map<String, dynamic>>();
  }

  /// POST /api/v1/statuses/:id/translate
  Future<Map<String, dynamic>> translateStatus(
    String statusId, {
    String? lang,
  }) async {
    final response = await dio.post(
      '/api/v1/statuses/$statusId/translate',
      data: lang != null ? FormData.fromMap({'lang': lang}) : null,
    );
    return response.data as Map<String, dynamic>;
  }

  /// GET /api/v2/instance
  Future<Map<String, dynamic>> getInstanceV2() async {
    final response = await dio.get('/api/v2/instance');
    return response.data as Map<String, dynamic>;
  }

  /// GET /health
  Future<String> checkHealth() async {
    final response = await dio.get('/health');
    return response.data.toString().trim();
  }

  /// GET /api/v1/streaming/health
  Future<String> checkStreamingHealth() async {
    final response = await dio.get('/api/v1/streaming/health');
    return response.data.toString().trim();
  }

  /// Probe whether the public timeline is accessible.
  /// Returns true if accessible, false if 403/401.
  Future<bool> probePublicTimeline({bool? local}) async {
    try {
      await dio.get(
        '/api/v1/timelines/public',
        queryParameters: {'local': ?local, 'limit': 1},
      );
      return true;
    } on DioException catch (e) {
      if (e.response?.statusCode == 403 || e.response?.statusCode == 401) {
        return false;
      }
      rethrow;
    }
  }

  /// PATCH /api/v1/accounts/update_credentials
  Future<MastodonAccount> updateCredentials({
    String? displayName,
    String? note,
    String? avatarPath,
    String? headerPath,
    List<Map<String, String>>? fieldsAttributes,
    bool? locked,
    bool? discoverable,
    String? avatarDescription,
    String? headerDescription,
    String? sourcePrivacy,
    bool? sourceSensitive,
    String? sourceLanguage,
    String? sourceQuotePolicy,
    bool? sourceSpoilerField,
  }) async {
    Future<FormData> buildFormData() async {
      final map = <String, dynamic>{};
      if (displayName != null) map['display_name'] = displayName;
      if (note != null) map['note'] = note;
      // Rails は 'true' / 'false' 文字列を boolean に coerce する。null は
      // 「変更しない」でキー自体を送らない (#865)。
      if (locked != null) map['locked'] = locked.toString();
      if (discoverable != null) map['discoverable'] = discoverable.toString();
      // アイコン・ヘッダーの ALT と、投稿の既定 (#1210)。⚠ 投稿の既定は
      // `source[...]` の入れ子。上流は送らなかった項目を今の値のまま残す
      // （`source_params.fetch(:privacy, 今の値)`）。
      if (avatarDescription != null) {
        map['avatar_description'] = avatarDescription;
      }
      if (headerDescription != null) {
        map['header_description'] = headerDescription;
      }
      if (sourcePrivacy != null) map['source[privacy]'] = sourcePrivacy;
      if (sourceSensitive != null) {
        map['source[sensitive]'] = sourceSensitive.toString();
      }
      if (sourceLanguage != null) map['source[language]'] = sourceLanguage;
      if (sourceQuotePolicy != null) {
        map['source[quote_policy]'] = sourceQuotePolicy;
      }
      if (sourceSpoilerField != null) {
        map['source[spoiler_field]'] = sourceSpoilerField.toString();
      }
      if (avatarPath != null) {
        map['avatar'] = await MultipartFile.fromFile(avatarPath);
      }
      if (headerPath != null) {
        map['header'] = await MultipartFile.fromFile(headerPath);
      }
      if (fieldsAttributes != null) {
        for (var i = 0; i < fieldsAttributes.length; i++) {
          map['fields_attributes[$i][name]'] =
              fieldsAttributes[i]['name'] ?? '';
          map['fields_attributes[$i][value]'] =
              fieldsAttributes[i]['value'] ?? '';
        }
      }
      return FormData.fromMap(map);
    }

    final formData = await buildFormData();
    final response = await dio.patch(
      '/api/v1/accounts/update_credentials',
      data: formData,
      options: Options(
        extra: {RateLimitInterceptor.formDataFactoryKey: buildFormData},
        // アバター / ヘッダー画像を含むことがあるので緩める (#900)。
        sendTimeout: kAdapterUploadTimeout,
        receiveTimeout: kAdapterUploadTimeout,
      ),
    );
    return MastodonAccount.fromJson(response.data as Map<String, dynamic>);
  }

  /// GET /api/v1/accounts/verify_credentials を生の JSON で返す (#1375)。
  ///
  /// ⚠ [MastodonAccount] には `indexable` / `noindex` が無いので、プライバシーの
  /// 設定はこちらから読む（生成コードを増やさない）。
  Future<Map<String, dynamic>> verifyCredentialsJson() async {
    final response = await dio.get('/api/v1/accounts/verify_credentials');
    return response.data as Map<String, dynamic>;
  }

  /// プライバシーとつながりやすさの設定を書く (#1375)。応答は生の JSON。
  ///
  /// `PATCH /api/v1/accounts/update_credentials` の `locked` / `discoverable` /
  /// `indexable` / `hide_collections`（v4.7.5 の permit で確認）。null は送らない
  /// （上流は送らなかった項目を今の値のまま残す）。
  ///
  /// ⚠ `noindex`（検索エンジンに載せない）は permit に無く、API で変えられない。
  Future<Map<String, dynamic>> updatePrivacyCredentials({
    bool? locked,
    bool? discoverable,
    bool? indexable,
    bool? hideCollections,
  }) async {
    FormData build() => FormData.fromMap({
      'locked': ?locked?.toString(),
      'discoverable': ?discoverable?.toString(),
      'indexable': ?indexable?.toString(),
      'hide_collections': ?hideCollections?.toString(),
    });
    final response = await dio.patch(
      '/api/v1/accounts/update_credentials',
      data: build(),
      options: Options(
        extra: {RateLimitInterceptor.formDataFactoryKey: () async => build()},
      ),
    );
    return response.data as Map<String, dynamic>;
  }

  /// DELETE /api/v1/profile/avatar（Mastodon 4.6、#736）
  /// アバターを削除しデフォルトに戻す。応答は CredentialAccount（account 互換）。
  Future<MastodonAccount> deleteProfileAvatar() async {
    final response = await dio.delete('/api/v1/profile/avatar');
    return MastodonAccount.fromJson(response.data as Map<String, dynamic>);
  }

  /// DELETE /api/v1/profile/header（Mastodon 4.6、#736）
  Future<MastodonAccount> deleteProfileHeader() async {
    final response = await dio.delete('/api/v1/profile/header');
    return MastodonAccount.fromJson(response.data as Map<String, dynamic>);
  }

  /// GET /api/v1/filters — Akkoma のフィルター（v1・#1444）。
  ///
  /// ⚠ Akkoma 専用（本家の Mastodon は v2 の `getFilters`）。形の違う 1 件は
  /// 読み捨てる（[parseAkkomaV1Filter]）。
  Future<List<AkkomaV1Filter>> getAkkomaV1Filters() async {
    final response = await dio.get('/api/v1/filters');
    final data = response.data;
    if (data is! List) return const [];
    return [for (final json in data) ?parseAkkomaV1Filter(json)];
  }

  /// POST /api/v1/filters — Akkoma の v1 のフィルターを作る (#1445)。
  Future<AkkomaV1Filter?> createAkkomaV1Filter(
    Map<String, dynamic> body,
  ) async {
    final response = await dio.post('/api/v1/filters', data: body);
    return parseAkkomaV1Filter(response.data);
  }

  /// PUT /api/v1/filters/:id (#1445)。
  Future<AkkomaV1Filter?> updateAkkomaV1Filter(
    String id,
    Map<String, dynamic> body,
  ) async {
    final response = await dio.put(
      '/api/v1/filters/${Uri.encodeComponent(id)}',
      data: body,
    );
    return parseAkkomaV1Filter(response.data);
  }

  /// DELETE /api/v1/filters/:id (#1445)。
  Future<void> deleteAkkomaV1Filter(String id) async {
    await dio.delete('/api/v1/filters/${Uri.encodeComponent(id)}');
  }

  /// GET /api/v1/akkoma/frontend_settings/pleroma-fe/:profile (#1462)
  ///
  /// akkoma-fe の設定プロファイル（`{settings, version}`）。⚠ 無ければ 404。
  Future<Object?> getAkkomaFrontendSettingsProfile(String profile) async {
    final response = await dio.get(
      '/api/v1/akkoma/frontend_settings/pleroma-fe/'
      '${Uri.encodeComponent(profile)}',
    );
    return response.data;
  }

  /// GET /api/v1/akkoma/frontend_settings/pleroma-fe (#1462)
  ///
  /// akkoma-fe の設定プロファイルの名前の一覧（`[{name, version}]`）。
  Future<List<String>> listAkkomaFrontendSettingsProfiles() async {
    final response = await dio.get(
      '/api/v1/akkoma/frontend_settings/pleroma-fe',
    );
    final data = response.data;
    if (data is! List) return const [];
    return [
      for (final p in data)
        if (p is Map<String, dynamic> && p['name'] is String)
          p['name'] as String,
    ];
  }

  /// PUT /api/v1/pleroma/statuses/:id/reactions/:emoji (#1449)
  ///
  /// Akkoma の絵文字リアクションを付ける。[emoji] は Unicode の絵文字か、
  /// `:code:` / `:code@host:`（Akkoma がコロンを外して探す）。
  Future<void> putAkkomaReaction(String statusId, String emoji) async {
    await dio.put(_akkomaReactionPath(statusId, emoji));
  }

  /// DELETE /api/v1/pleroma/statuses/:id/reactions/:emoji (#1449)
  Future<void> deleteAkkomaReaction(String statusId, String emoji) async {
    await dio.delete(_akkomaReactionPath(statusId, emoji));
  }

  /// GET /api/v1/pleroma/statuses/:id/reactions(/:emoji) (#1449)
  ///
  /// 付けた人ごとの一覧（`[{name, count, me, url, accounts}]`）。⚠ [code] で
  /// 絞るときは、コロンもホストも付けない（Akkoma は絵文字を `code` で持ち、
  /// 他サーバーの同名の絵文字も同じ `code` で当たる）。
  Future<List<dynamic>> getAkkomaReactions(
    String statusId, {
    String? code,
  }) async {
    final base =
        '/api/v1/pleroma/statuses/${Uri.encodeComponent(statusId)}/reactions';
    final response = await dio.get(
      code == null ? base : '$base/${Uri.encodeComponent(code)}',
    );
    final data = response.data;
    return data is List ? data : const [];
  }

  String _akkomaReactionPath(String statusId, String emoji) =>
      '/api/v1/pleroma/statuses/${Uri.encodeComponent(statusId)}'
      '/reactions/${Uri.encodeComponent(emoji)}';

  /// Akkoma でアイコン・ヘッダーを既定へ戻す (#1447)。
  ///
  /// ⚠ Akkoma には `DELETE /api/v1/profile/*` が無い（404）。代わりに
  /// `update_credentials` の `avatar` / `header` に**空文字**を送ると消える
  /// （`AccountController.update_credentials` の `user_image_value`）。
  Future<MastodonAccount> resetAkkomaProfileImage({
    required bool avatar,
    required bool header,
  }) async {
    final response = await dio.patch(
      '/api/v1/accounts/update_credentials',
      data: FormData.fromMap({
        if (avatar) 'avatar': '',
        if (header) 'header': '',
      }),
    );
    return MastodonAccount.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/v1/markers
  Future<void> saveMarkers({
    String? homeLastReadId,
    String? notificationLastReadId,
  }) async {
    final data = <String, dynamic>{};
    if (homeLastReadId != null) {
      data['home'] = {'last_read_id': homeLastReadId};
    }
    if (notificationLastReadId != null) {
      data['notifications'] = {'last_read_id': notificationLastReadId};
    }
    try {
      await dio.post('/api/v1/markers', data: data);
    } on DioException catch (e) {
      if (e.response?.statusCode == 409) {
        // 409 Conflict is expected when concurrent marker updates race;
        // the server already has a newer marker, so we can safely ignore.
        return;
      }
      rethrow;
    }
  }

  /// Web Push サブスクリプション登録。POST /api/v1/push/subscription
  ///
  /// Misskey 側の [MisskeyClient.subscribePush] と対で、3 層（interface /
  /// adapter / client）で同一名に統一している。
  ///
  /// `subscription[standard]=true` を付与して aes128gcm (RFC 8291) を選択。
  /// 未指定だと Mastodon は legacy aesgcm にフォールバックし、復号に
  /// `Encryption` / `Crypto-Key` HTTP ヘッダが必要になる。capsicum-relay は
  /// これらヘッダを転送していないため、legacy 経路ではクライアント側復号
  /// （#336）が不可能。modern 経路ならペイロード本体に salt / keyid が
  /// 含まれるので Base64 の body 単体で復号できる。
  ///
  /// [mutedTypes] は送らなくさせる種別 (#1411・[mastodonMutedAlertTypes])。
  /// ⚠ **`false` を明示して送る。**省くとサーバーの既定（`false`）と同じだが、
  /// 送る種別の表が 1 本のままになるので、どれを絞ったかが本文で読める。
  Future<Map<String, dynamic>> subscribePush({
    required String endpoint,
    required String p256dh,
    required String auth,
    Set<String> mutedTypes = const {},
  }) async {
    final response = await dio.post(
      '/api/v1/push/subscription',
      data: FormData.fromMap({
        'subscription[endpoint]': endpoint,
        'subscription[standard]': 'true',
        'subscription[keys][p256dh]': p256dh,
        'subscription[keys][auth]': auth,
        for (final type in pushAlertTypes)
          'data[alerts][$type]': mutedTypes.contains(type) ? 'false' : 'true',
      }),
    );
    return response.data as Map<String, dynamic>;
  }

  /// Web Push サブスクリプション解除。DELETE /api/v1/push/subscription
  ///
  /// サーバー側に subscription が既に存在しない場合は 404 が返るが、
  /// 掃除としては成功扱いで構わないため no-op とする。
  Future<void> unsubscribePush() async {
    try {
      await dio.delete('/api/v1/push/subscription');
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return;
      rethrow;
    }
  }
}
