import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:fediverse_objects/fediverse_objects.dart';
import 'package:http_parser/http_parser.dart';

import '../network_timeouts.dart';
import '../rate_limit_interceptor.dart';
import 'extensions.dart';

/// MiAuth の `/check` がセッションを承認済みとして返さなかった (`ok:false` /
/// token 欠落) ことを示す。MiAuth はユーザー承認とサーバー反映の間に僅かな
/// レースがあり、ループバックログイン (#276) で承認直後に `/check` を叩くと
/// この未承認応答が返ることがある。呼び出し側 (completeLogin) はこの例外を
/// 受けて短時間ポーリングし、恒久的失敗と区別する。
class MisskeyMiAuthPending implements Exception {
  const MisskeyMiAuthPending();
  @override
  String toString() => 'MisskeyMiAuthPending: MiAuth session not yet approved';
}

class MisskeyClient {
  final Dio dio;
  final String host;
  String? _token;

  MisskeyClient(this.host)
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

  String? get accessToken => _token;

  void setAccessToken(String token) {
    _token = token;
  }

  /// Misskey API requests are POST with `i` token in the JSON body.
  Map<String, dynamic> createBody([Map<String, dynamic>? params]) {
    return {if (_token != null) 'i': _token, ...?params};
  }

  /// POST /api/miauth/{session}/check
  ///
  /// MiAuth は未承認のセッションに対し HTTP 200 + `{ok: false}` (token/user
  /// 無し) を返す。承認済みなら `{ok: true, token, user}`。承認直後のレース
  /// (#276) で未承認応答が返った場合は [MisskeyMiAuthPending] を投げ、
  /// 呼び出し側のポーリングに委ねる (欠損フィールドの parse 失敗として
  /// 潰さない)。
  Future<MisskeyCheckSessionResponse> checkSession(String session) async {
    final response = await dio.post(
      '/api/miauth/$session/check',
      data: createBody(),
    );
    final data = response.data as Map<String, dynamic>;
    // 未承認（ユーザーがまだ承認していない）と、ユーザーが「拒否」した場合の
    // 両方で Misskey は HTTP 200 `{ok:false}` を返す（deny でも token 行が
    // 生成されず恒久的に ok:false）。サーバーに deny を区別する signal が無い
    // ため、どちらも pending 扱いにし、拒否はポーリング枯渇→失敗として扱う。
    // `ok` 欠落等の不正応答は pending で潰さず、下の fromJson で必須フィールド
    // 欠落として surface させる（ok:true は常に token/user を伴う）。
    if (data['ok'] == false) {
      throw const MisskeyMiAuthPending();
    }
    return MisskeyCheckSessionResponse.fromJson(data);
  }

  /// POST /api/i
  Future<MisskeyUser> getI() async {
    final response = await dio.post('/api/i', data: createBody());
    return MisskeyUser.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/i を生の JSON で返す (#1375)。
  ///
  /// ⚠ [MisskeyUser] にはプライバシーの項目（`noCrawle` ほか）が無いので、
  /// 設定の画面はこちらから読む。
  Future<Map<String, dynamic>> getIJson() async {
    final response = await dio.post('/api/i', data: createBody());
    return response.data as Map<String, dynamic>;
  }

  /// プライバシーとつながりやすさの設定を書く (#1375)。応答は生の JSON。
  ///
  /// `POST /api/i/update`（`endpoints/i/update.ts`）。null は送らない（変えない）。
  Future<Map<String, dynamic>> updateIPrivacy({
    bool? isLocked,
    bool? isExplorable,
    bool? autoAcceptFollowed,
    bool? publicReactions,
    String? followingVisibility,
    String? followersVisibility,
    bool? hideOnlineStatus,
    bool? noCrawle,
    bool? preventAiLearning,
    bool? requireSigninToViewContents,
  }) async {
    final response = await dio.post(
      '/api/i/update',
      data: createBody({
        'isLocked': ?isLocked,
        'isExplorable': ?isExplorable,
        'autoAcceptFollowed': ?autoAcceptFollowed,
        'publicReactions': ?publicReactions,
        'followingVisibility': ?followingVisibility,
        'followersVisibility': ?followersVisibility,
        'hideOnlineStatus': ?hideOnlineStatus,
        'noCrawle': ?noCrawle,
        'preventAiLearning': ?preventAiLearning,
        'requireSigninToViewContents': ?requireSigninToViewContents,
      }),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/get-avatar-decorations (#1349)。認証不要。
  Future<List<Map<String, dynamic>>> getAvatarDecorations() async {
    final response = await dio.post(
      '/api/get-avatar-decorations',
      data: createBody(),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/i を 1 回引き、自分と `policies.avatarDecorationLimit` を返す
  /// (#1349)。上限が読めなければ null。
  ///
  /// ⚠ 上限のためだけに `/api/i` をもう 1 回引かない (#1361)。付けるたびに 2 回
  /// 引いていたが、`policies` は 1 回目の応答にある。
  Future<(MisskeyUser, int?)> getIWithAvatarDecorationLimit() async {
    final response = await dio.post('/api/i', data: createBody());
    final data = response.data as Map<String, dynamic>;
    final policies = data['policies'];
    final limit = policies is Map
        ? (policies['avatarDecorationLimit'] as num?)?.toInt()
        : null;
    return (MisskeyUser.fromJson(data), limit);
  }

  /// POST /api/i の `unreadNotificationsCount` (#1207)。
  ///
  /// ⚠ [MisskeyUser] には載せていない（自分についてしか返らない値で、他人の
  /// `User` と形を分けたくない）ので、生の応答から読む。古いサーバーで欠けて
  /// いれば 0。
  Future<int> getUnreadNotificationsCount() async {
    final response = await dio.post('/api/i', data: createBody());
    final data = response.data as Map<String, dynamic>;
    return (data['unreadNotificationsCount'] as num?)?.toInt() ?? 0;
  }

  /// POST /api/users — 最古のローカルユーザーの `createdAt` を返す（設立日の
  /// 近似、#804 サーバー情報）。公開 API。Misskey は `sort=-createdAt` が
  /// `user.id ASC`（＝古い順）なので、先頭 1 件で最古ユーザーを引く
  /// （`+createdAt` は `user.id DESC`＝新しい順で誤り）。取得できなければ null。
  Future<DateTime?> getOldestLocalUserCreatedAt() async {
    final response = await dio.post(
      '/api/users',
      data: createBody({
        'sort': '-createdAt',
        'state': 'all',
        'origin': 'local',
        'limit': 1,
      }),
    );
    final list = response.data;
    if (list is List && list.isNotEmpty) {
      final first = list.first;
      if (first is Map<String, dynamic> && first['createdAt'] is String) {
        return DateTime.tryParse(first['createdAt'] as String);
      }
    }
    return null;
  }

  /// POST /api/users/show
  Future<MisskeyUser> showUser(String userId) async {
    final response = await dio.post(
      '/api/users/show',
      data: createBody({'userId': userId}),
    );
    return MisskeyUser.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/users/show (by username)
  Future<MisskeyUser?> showUserByName(
    String username, [
    String? remoteHost,
  ]) async {
    try {
      final response = await dio.post(
        '/api/users/show',
        data: createBody({'username': username, 'host': ?remoteHost}),
      );
      return MisskeyUser.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  /// POST /api/users/notes
  Future<List<MisskeyNote>> getUserNotes(
    String userId, {
    String? untilId,
    int? limit,
    bool? pinned,
    bool? withFiles,
  }) async {
    final response = await dio.post(
      '/api/users/notes',
      data: createBody({
        'userId': userId,
        'untilId': ?untilId,
        'limit': ?limit,
        'pinned': ?pinned,
        'withFiles': ?withFiles,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/users/achievements
  Future<List<Map<String, dynamic>>> getUserAchievements(String userId) async {
    final response = await dio.post(
      '/api/users/achievements',
      data: createBody({'userId': userId}),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/users/followers
  Future<List<Map<String, dynamic>>> getUserFollowers(
    String userId, {
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/users/followers',
      data: createBody({
        'userId': userId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/following/requests/list (#1040)
  ///
  /// 返るのは FollowRequest オブジェクト（`{id, follower: User, followee}`）。
  /// ⚠ **`untilId` に渡すのは FollowRequest の `id`**（申請レコードの id）で
  /// あって `follower.id` ではない。
  Future<List<Map<String, dynamic>>> getFollowRequests({
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/following/requests/list',
      data: createBody({'untilId': ?untilId, 'limit': ?limit}),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/following/requests/accept (#1040)
  ///
  /// ⚠ `userId` は**申請者の User id**。申請レコードの id ではない。
  Future<void> acceptFollowRequest(String userId) async {
    await dio.post(
      '/api/following/requests/accept',
      data: createBody({'userId': userId}),
    );
  }

  /// POST /api/following/requests/cancel (#1400)
  ///
  /// 自分が送った、承認待ちのフォローのリクエストを取り下げる。⚠ `userId` は
  /// **フォローしようとした相手**の User id。
  Future<void> cancelFollowRequest(String userId) async {
    await dio.post(
      '/api/following/requests/cancel',
      data: createBody({'userId': userId}),
    );
  }

  /// POST /api/following/requests/reject (#1040)
  Future<void> rejectFollowRequest(String userId) async {
    await dio.post(
      '/api/following/requests/reject',
      data: createBody({'userId': userId}),
    );
  }

  /// POST /api/blocking/list (#1039)
  ///
  /// 返るのは Blocking オブジェクト（`{id, blockee: User, ...}`）で、
  /// **User そのものではない**。⚠ **`untilId` に渡すのは Blocking の `id`**
  /// （関係レコードの id）であって、`blockee.id` ではない。取り違えると
  /// ページが飛ぶ。
  Future<List<Map<String, dynamic>>> getBlockingList({
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/blocking/list',
      data: createBody({'untilId': ?untilId, 'limit': ?limit}),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/mute/list (#1039)
  ///
  /// 返るのは Muting オブジェクト（`{id, mutee: User, expiresAt, ...}`）。
  /// `untilId` の扱いは [getBlockingList] と同じ。
  Future<List<Map<String, dynamic>>> getMutingList({
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/mute/list',
      data: createBody({'untilId': ?untilId, 'limit': ?limit}),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/users/following
  Future<List<Map<String, dynamic>>> getUserFollowing(
    String userId, {
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/users/following',
      data: createBody({
        'userId': userId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/users/relation
  Future<Map<String, dynamic>> getUserRelation(String userId) async {
    final response = await dio.post(
      '/api/users/relation',
      data: createBody({'userId': userId}),
    );
    final data = response.data;
    // API returns a single object for single userId, or an array for multiple.
    if (data is List) {
      return data.first as Map<String, dynamic>;
    }
    return data as Map<String, dynamic>;
  }

  /// POST /api/following/create
  Future<void> followUser(String userId) async {
    await dio.post(
      '/api/following/create',
      data: createBody({'userId': userId}),
    );
  }

  /// POST /api/following/update — フォロー中の相手の返信を TL に流すか (#1211)。
  ///
  /// ⚠ `notify`（投稿の通知）も同じ口が受けるが、送らない（送らなかった項目は
  /// 変わらない）。
  Future<void> updateFollowing(
    String userId, {
    required bool withReplies,
  }) async {
    await dio.post(
      '/api/following/update',
      data: createBody({'userId': userId, 'withReplies': withReplies}),
    );
  }

  /// POST /api/renote-mute/create — この相手のリノートを TL に出さない (#1245)。
  /// フォローしていない相手にも掛けられる。
  Future<void> muteRenotes(String userId) async {
    await dio.post(
      '/api/renote-mute/create',
      data: createBody({'userId': userId}),
    );
  }

  /// POST /api/renote-mute/delete (#1245)
  Future<void> unmuteRenotes(String userId) async {
    await dio.post(
      '/api/renote-mute/delete',
      data: createBody({'userId': userId}),
    );
  }

  /// POST /api/following/delete
  Future<void> unfollowUser(String userId) async {
    await dio.post(
      '/api/following/delete',
      data: createBody({'userId': userId}),
    );
  }

  /// POST /api/mute/create
  Future<void> muteUser(String userId, {int? expiresAt}) async {
    await dio.post(
      '/api/mute/create',
      data: createBody({'userId': userId, 'expiresAt': ?expiresAt}),
    );
  }

  /// POST /api/mute/delete
  Future<void> unmuteUser(String userId) async {
    await dio.post('/api/mute/delete', data: createBody({'userId': userId}));
  }

  /// POST /api/blocking/create
  Future<void> blockUser(String userId) async {
    await dio.post(
      '/api/blocking/create',
      data: createBody({'userId': userId}),
    );
  }

  /// POST /api/blocking/delete
  Future<void> unblockUser(String userId) async {
    await dio.post(
      '/api/blocking/delete',
      data: createBody({'userId': userId}),
    );
  }

  /// POST /api/notes/timeline (home)
  Future<List<MisskeyNote>> getTimeline({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/notes/timeline',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/drive/files/create
  Future<Map<String, dynamic>> createDriveFile(
    String filePath, {
    String? comment,
    String? mimeType,
    bool? isSensitive,
    String? folderId,
  }) async {
    final fileName = filePath.split('/').last;
    final mediaType = mimeType != null ? MediaType.parse(mimeType) : null;

    Future<FormData> buildFormData() async => FormData.fromMap({
      'file': await MultipartFile.fromFile(
        filePath,
        filename: fileName,
        contentType: mediaType,
      ),
      'comment': ?comment,
      'isSensitive': ?isSensitive,
      'folderId': ?folderId,
      if (_token != null) 'i': _token,
    });

    final formData = await buildFormData();
    final response = await dio.post(
      '/api/drive/files/create',
      data: formData,
      options: Options(
        extra: {RateLimitInterceptor.formDataFactoryKey: buildFormData},
        // ファイル転送とサーバー側の変換待ちを既定タイムアウトで切らない (#900)。
        sendTimeout: kAdapterUploadTimeout,
        receiveTimeout: kAdapterUploadTimeout,
      ),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/drive/files
  Future<List<MisskeyDriveFile>> getDriveFiles({
    String? folderId,
    String? sinceId,
    String? untilId,
    int? limit,
    String? type,
  }) async {
    final response = await dio.post(
      '/api/drive/files',
      data: createBody({
        'folderId': ?folderId,
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
        'type': ?type,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyDriveFile.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/drive/folders
  Future<List<Map<String, dynamic>>> getDriveFolders({
    String? folderId,
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/drive/folders',
      data: createBody({
        'folderId': ?folderId,
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/drive/files/update
  /// ⚠ **null は「変更しない」。**Misskey は**キーの省略**を「変更なし」、
  /// **明示的な null** を「消す」として扱う。ここは null-aware element で省略
  /// するので、値を**消したい**ときは [clearDriveFileComment] のように明示的な
  /// null を載せる経路を使う（`moveDriveFile` が folderId で同じ理由の迂回を
  /// している）。
  ///
  /// ⚠ **更新対象が 1 つも無い body を送らない (#1005)。**Misskey の
  /// `DriveService.updateFile` は受け取った値をそのまま
  /// `driveFilesRepository.update` へ渡すため、**全部 undefined だと TypeORM が
  /// 落ちて 500 になる**。呼び出し側で「何も変えない呼び出し」を作らないこと。
  Future<MisskeyDriveFile> updateDriveFile(
    String fileId, {
    String? comment,
    String? name,
    String? folderId,
  }) async {
    final response = await dio.post(
      '/api/drive/files/update',
      data: createBody({
        'fileId': fileId,
        'comment': ?comment,
        'name': ?name,
        'folderId': ?folderId,
      }),
    );
    return MisskeyDriveFile.fromJson(response.data as Map<String, dynamic>);
  }

  /// ALT（`comment`）を消す (#1005)。
  ///
  /// ⚠ **[updateDriveFile] では消せない。**あちらは null を「変更しない」として
  /// キーごと省略するので、空文字を null に変換して渡すと body が `{fileId}` だけ
  /// になり、**Misskey 側で更新対象が空になって 500** になる（それが #1005 の
  /// 症状）。消すには**明示的な null** を送る必要がある。
  Future<MisskeyDriveFile> clearDriveFileComment(String fileId) async {
    final response = await dio.post(
      '/api/drive/files/update',
      data: createBody({'fileId': fileId, 'comment': null}),
    );
    return MisskeyDriveFile.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/drive/files/show — ID からドライブファイルを 1 件引く (#1187)。
  ///
  /// ⚠ **見つからない / 権限が無いときは 400 を返す**（`NO_SUCH_FILE` /
  /// `ACCESS_DENIED`）。書き出したファイルは**期限で消える**ことがあるので、
  /// 呼び出し側は「無い」を普通の結末として扱うこと。
  Future<MisskeyDriveFile?> showDriveFile(String fileId) async {
    try {
      final response = await dio.post(
        '/api/drive/files/show',
        data: createBody({'fileId': fileId}),
      );
      return MisskeyDriveFile.fromJson(response.data as Map<String, dynamic>);
    } on DioException catch (e) {
      if (e.response?.statusCode == 400 || e.response?.statusCode == 404) {
        return null;
      }
      rethrow;
    }
  }

  /// POST /api/drive/files/delete
  Future<void> deleteDriveFile(String fileId) async {
    await dio.post(
      '/api/drive/files/delete',
      data: createBody({'fileId': fileId}),
    );
  }

  /// POST /api/drive/folders/create
  Future<Map<String, dynamic>> createDriveFolder(
    String name, {
    String? parentId,
  }) async {
    final response = await dio.post(
      '/api/drive/folders/create',
      data: createBody({'name': name, 'parentId': ?parentId}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/drive/folders/delete
  Future<void> deleteDriveFolder(String folderId) async {
    await dio.post(
      '/api/drive/folders/delete',
      data: createBody({'folderId': folderId}),
    );
  }

  /// POST /api/drive/folders/update
  Future<Map<String, dynamic>> updateDriveFolder(
    String folderId, {
    String? name,
    String? parentId,
  }) async {
    final response = await dio.post(
      '/api/drive/folders/update',
      data: createBody({
        'folderId': folderId,
        'name': ?name,
        'parentId': ?parentId,
      }),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/notes/create
  Future<MisskeyNote> createNote({
    required String text,
    required String visibility,
    String? replyId,
    String? renoteId,
    List<String>? fileIds,
    String? cw,
    bool? localOnly,
    String? channelId,
    Map<String, dynamic>? poll,
    List<String>? visibleUserIds,
    Map<String, String>? extraHeaders,
  }) async {
    final body = createBody({
      'text': text,
      'visibility': visibility,
      'replyId': ?replyId,
      'renoteId': ?renoteId,
      'fileIds': ?fileIds,
      'cw': ?cw,
      'localOnly': ?localOnly,
      'channelId': ?channelId,
      'poll': ?poll,
      'visibleUserIds': ?visibleUserIds,
    });
    final response = await dio.post(
      '/api/notes/create',
      data: body,
      options: extraHeaders != null ? Options(headers: extraHeaders) : null,
    );
    return MisskeyNote.fromJson(
      (response.data as Map<String, dynamic>)['createdNote']
          as Map<String, dynamic>,
    );
  }

  /// POST /api/notes/drafts/create — 下書き / 予約投稿を作成する (#174)。
  ///
  /// Misskey は下書きと予約投稿を同じ `NoteDraft` で扱う。[scheduledAt] を渡すと
  /// `isActuallyScheduled: true` の予約投稿、渡さなければ素の下書きになる。
  Future<void> createNoteDraft({
    required String text,
    required String visibility,
    DateTime? scheduledAt,
    String? replyId,
    String? renoteId,
    List<String>? fileIds,
    String? cw,
    bool? localOnly,
    String? channelId,
    List<String>? visibleUserIds,
  }) async {
    await dio.post(
      '/api/notes/drafts/create',
      data: createBody({
        'text': text,
        'visibility': visibility,
        if (scheduledAt != null)
          'scheduledAt': scheduledAt.toUtc().millisecondsSinceEpoch,
        if (scheduledAt != null) 'isActuallyScheduled': true,
        'replyId': ?replyId,
        'renoteId': ?renoteId,
        'fileIds': ?fileIds,
        'cw': ?cw,
        'localOnly': ?localOnly,
        'channelId': ?channelId,
        'visibleUserIds': ?visibleUserIds,
      }),
    );
  }

  /// POST /api/notes/drafts/create — create a scheduled note (#174 で
  /// [createNoteDraft] に一般化。予約投稿はその scheduledAt 付き特殊化)。
  Future<void> createScheduledNote({
    required String text,
    required String visibility,
    required DateTime scheduledAt,
    String? replyId,
    String? renoteId,
    List<String>? fileIds,
    String? cw,
    bool? localOnly,
    String? channelId,
    List<String>? visibleUserIds,
  }) => createNoteDraft(
    text: text,
    visibility: visibility,
    scheduledAt: scheduledAt,
    replyId: replyId,
    renoteId: renoteId,
    fileIds: fileIds,
    cw: cw,
    localOnly: localOnly,
    channelId: channelId,
    visibleUserIds: visibleUserIds,
  );

  /// POST /api/notes/drafts/list — 素の下書き（予約投稿を除く）の生データ (#174)。
  /// 復元でメディアやリプライ情報を使うため、パースは呼び出し側 (adapter) に委ねる。
  Future<List<Map<String, dynamic>>> getNoteDrafts() async {
    final response = await dio.post(
      '/api/notes/drafts/list',
      data: createBody({'scheduled': false}),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/notes/drafts/list — list scheduled notes.
  Future<List<ScheduledPost>> getScheduledNotes() async {
    // ⚠ **全件を辿る** (#1332)。以前は `limit` を付けずに 1 回だけ叩いており、
    // 上流の既定（30 件）で切れていた。辿り方は [getScheduledNotesRaw] に
    // 寄せる（上限・進まないときの打ち切りも引き継ぐ）。
    final raw = await getScheduledNotesRaw();
    // ⚠ 変換は [misskeyScheduledPostFromMap] に寄せてある (#1187)。
    // `scheduledNotePostFailed` 通知の `noteDraft` が同じ `NoteDraft` の形で
    // 来るので、2 箇所で同じパースを書かないため。⚠ **`scheduledAt` を持たない
    // 行を落とす**挙動は helper 側が引き継いでいる（null を返す）。
    return raw.map(misskeyScheduledPostFromMap).nonNulls.toList();
  }

  /// POST /api/notes/drafts/list — 予約投稿を、変換せずそのまま返す (#1212)。
  ///
  /// [ScheduledPost] に載らない項目（投票）を、更新のときに送り直すために引く。
  ///
  /// ⚠ **全件を辿る** (#1293)。`limit` を付けないと上流の既定（30 件）で切れ、
  /// 31 件目以降の予約を時刻変更すると、投票を添えられずに期限が消えていた。
  ///
  /// ⚠⚠ **辿る回数に上限を置く** (#1304)。以前は `while (true)` で、サーバーが
  /// 同じページ（`untilId` を無視した応答）を返し続けると終わらなかった。
  /// [maxPages] ページ（5,000 件）で打ち切り、末尾の id が前のページと同じなら
  /// その場で止める。
  ///
  /// ⚠⚠ **打ち切った回は [StateError] を投げる**（途中までを返さない・v2.5
  /// リリース前レビュー）。呼び出し元（`MisskeyAdapter.updateScheduledNote`）は
  /// 「見つからない＝投票なし」として更新を送るので、途中までを返すと、読めなかった
  /// 側の投票つき予約の期限を消す（#1293 の再発）。
  Future<List<Map<String, dynamic>>> getScheduledNotesRaw({
    int maxPages = 50,
  }) async {
    const pageSize = 100; // 上流の上限
    final all = <Map<String, dynamic>>[];
    String? untilId;
    for (var i = 0; i < maxPages; i++) {
      final response = await dio.post(
        '/api/notes/drafts/list',
        data: createBody({
          'scheduled': true,
          'limit': pageSize,
          'untilId': ?untilId,
        }),
      );
      final page = (response.data as List).cast<Map<String, dynamic>>();
      all.addAll(page);
      if (page.length < pageSize) return all;
      final last = page.last['id'] as String;
      // 進んでいない（同じページが返ってきた）。辿り直しても同じものしか来ない。
      if (last == untilId) {
        throw StateError('notes/drafts/list が先へ進まない（untilId=$untilId）');
      }
      untilId = last;
    }
    throw StateError('notes/drafts/list を $maxPages ページで打ち切った');
  }

  /// POST /api/notes/drafts/update — 予約投稿の本文か時刻を変える。
  ///
  /// 送らなかった項目（添付・CW・公開範囲など）は、サーバーに残っている値の
  /// まま。[text] が null なら本文も変えない（時刻だけの変更・#1212）。
  ///
  /// ⚠⚠ **投票だけは例外で、送らないと期限が消える。**上流のエンドポイントは
  /// `poll` が無い要求でも `pollExpiresAt` を null で上書きする。投票つきの
  /// 予約投稿を更新するときは、いまの投票を [poll] で送り直すこと
  /// （[misskeyDraftPollParams] が下書きから組む）。
  Future<void> updateScheduledNote({
    required String draftId,
    String? text,
    required DateTime scheduledAt,
    Map<String, dynamic>? poll,
  }) async {
    await dio.post(
      '/api/notes/drafts/update',
      data: createBody({
        'draftId': draftId,
        'text': ?text,
        'scheduledAt': scheduledAt.toUtc().millisecondsSinceEpoch,
        'isActuallyScheduled': true,
        'poll': ?poll,
      }),
    );
  }

  /// POST /api/notes/drafts/delete — 下書き / 予約投稿の削除（共通・#174）。
  Future<void> deleteNoteDraft(String id) async {
    await dio.post(
      '/api/notes/drafts/delete',
      data: createBody({'draftId': id}),
    );
  }

  /// POST /api/users/report-abuse
  Future<void> reportAbuse(String userId, {required String comment}) async {
    await dio.post(
      '/api/users/report-abuse',
      data: createBody({'userId': userId, 'comment': comment}),
    );
  }

  /// POST /api/notes/delete
  Future<void> deleteNote(String noteId) async {
    await dio.post('/api/notes/delete', data: createBody({'noteId': noteId}));
  }

  /// POST /api/notes/show
  Future<MisskeyNote> getNote(String noteId) async {
    final response = await dio.post(
      '/api/notes/show',
      data: createBody({'noteId': noteId}),
    );
    return MisskeyNote.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/notes/children
  Future<List<MisskeyNote>> getNoteChildren({
    required String noteId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/notes/children',
      data: createBody({'noteId': noteId, 'limit': ?limit}),
    );
    return (response.data as List)
        .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/i/revoke-token (#1401)
  ///
  /// 自分のトークンを取り消す。MiAuth（サードパーティ）のトークンが取り消せるのは
  /// 自分自身だけ（他を指すと `PERMISSION_DENIED`）。⚠ Misskey 2026.9.0 から
  /// （misskey-dev/misskey#17903）。古いサーバーではエラーになる。
  Future<void> revokeOwnToken(String token) async {
    await dio.post('/api/i/revoke-token', data: {'i': token, 'token': token});
  }

  /// POST /api/i/pin
  Future<void> pinNote(String noteId) async {
    await dio.post('/api/i/pin', data: createBody({'noteId': noteId}));
  }

  /// POST /api/i/unpin
  Future<void> unpinNote(String noteId) async {
    await dio.post('/api/i/unpin', data: createBody({'noteId': noteId}));
  }

  /// POST /api/notes/reactions
  ///
  /// [type] を渡すと特定の絵文字でリアクションしたユーザーのみに絞り込む
  /// （リアクションキーをそのまま渡す。例: `:name@.:` / unicode）。
  Future<List<Map<String, dynamic>>> getNoteReactions(
    String noteId, {
    String? untilId,
    int? limit,
    String? type,
  }) async {
    final response = await dio.post(
      '/api/notes/reactions',
      data: createBody({
        'noteId': noteId,
        'untilId': ?untilId,
        'limit': ?limit,
        'type': ?type,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/notes/renotes
  Future<List<Map<String, dynamic>>> getNoteRenotes(
    String noteId, {
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/notes/renotes',
      data: createBody({
        'noteId': noteId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/notes/state
  ///
  /// note のお気に入り/ウォッチ/ミュートスレッド状態を返す。Misskey の note
  /// オブジェクト自体はお気に入り状態を持たないため、`bookmarked` 相当を補完
  /// するにはこのエンドポイントを照会する (#902)。
  Future<bool> isNoteFavorited(String noteId) async {
    final response = await dio.post(
      '/api/notes/state',
      data: createBody({'noteId': noteId}),
    );
    final data = response.data;
    if (data is Map) return data['isFavorited'] == true;
    return false;
  }

  /// POST /api/notes/state — スレッドをミュートしているか (#1208)。
  ///
  /// Note 自体はこの状態を持たないので、ここで引く（[isNoteFavorited] と同じ
  /// エンドポイントの別のフィールド）。
  Future<bool> isThreadMuted(String noteId) async {
    final response = await dio.post(
      '/api/notes/state',
      data: createBody({'noteId': noteId}),
    );
    final data = response.data;
    if (data is Map) return data['isMutedThread'] == true;
    return false;
  }

  /// POST /api/notes/thread-muting/create (#1208)
  ///
  /// [noteId] はスレッドのどのノートでもよい（サーバーが `threadId ?? id` で
  /// 引く）。⚠ 流量制限は 1 時間に 10 回。
  Future<void> muteThread(String noteId) async {
    await dio.post(
      '/api/notes/thread-muting/create',
      data: createBody({'noteId': noteId}),
    );
  }

  /// POST /api/notes/thread-muting/delete (#1208)
  Future<void> unmuteThread(String noteId) async {
    await dio.post(
      '/api/notes/thread-muting/delete',
      data: createBody({'noteId': noteId}),
    );
  }

  /// POST /api/notes/favorites/create
  Future<void> favoriteNote(String noteId) async {
    await dio.post(
      '/api/notes/favorites/create',
      data: createBody({'noteId': noteId}),
    );
  }

  /// POST /api/notes/favorites/delete
  Future<void> unfavoriteNote(String noteId) async {
    await dio.post(
      '/api/notes/favorites/delete',
      data: createBody({'noteId': noteId}),
    );
  }

  /// POST /api/i/favorites
  Future<List<MisskeyNote>> getFavorites({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/i/favorites',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List)
        .map(
          (e) => MisskeyNote.fromJson(
            (e as Map<String, dynamic>)['note'] as Map<String, dynamic>,
          ),
        )
        .toList();
  }

  /// POST /api/announcements
  Future<List<MisskeyAnnouncement>> getAnnouncements({int? limit}) async {
    final response = await dio.post(
      '/api/announcements',
      data: createBody({'limit': ?limit}),
    );
    return (response.data as List)
        .map((e) => MisskeyAnnouncement.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/i/read-announcement
  Future<void> readAnnouncement(String announcementId) async {
    await dio.post(
      '/api/i/read-announcement',
      data: createBody({'announcementId': announcementId}),
    );
  }

  /// POST /api/notes/create (renote)
  ///
  /// [channelId] を渡すとそのチャンネル内へのリノートになる (#895)。チャンネル
  /// 投稿の公開範囲はチャンネルが決めるため、[visibility] とは併用しない。
  Future<MisskeyNote> renote(
    String noteId, {
    String? visibility,
    String? channelId,
  }) async {
    final response = await dio.post(
      '/api/notes/create',
      data: createBody({
        'renoteId': noteId,
        'visibility': ?visibility,
        'channelId': ?channelId,
      }),
    );
    return MisskeyNote.fromJson(
      (response.data as Map<String, dynamic>)['createdNote']
          as Map<String, dynamic>,
    );
  }

  /// POST /api/i/notifications
  ///
  /// ⚠ **`markAsRead` を必ず明示する (#1045)。**サーバー側の既定は `true` なので、
  /// 省略すると**取得しただけでサーバーの未読が消える**。capsicum は未読を
  /// クライアント側で持つ運用（2026-09-04 pooza 判断・クライアント側が正本）
  /// なので、**取得では**サーバーの既読状態に触らない。WebUI や他クライアントを
  /// 併用しているユーザーの未読バッジが、capsicum の取得だけで消えるのを防ぐ。
  ///
  /// ⚠ 既読を返すのは [markAllNotificationsAsRead] の側で、利用者が一覧の先頭を
  /// 実際に見たときだけ（2026-10-09 pooza 判断・#1205）。
  /// [grouped] が true なら `POST /api/i/notifications-grouped` を叩く (#1048)。
  ///
  /// ⚠ **束ねられるのは `reaction` と `renote` だけ、しかも連続したものだけ**
  /// （`notifications-grouped.ts` のループは直前の通知と同じ種別・同じノートか
  /// しか見ない）。Mastodon が `group_key` で履歴全体を束ねるのとは粒度が違う。
  ///
  /// ⚠ **`markAsRead` は grouped 側も既定 `true`。**同じ理由で false を明示する。
  ///
  /// [excludeTypes] は出さない種別 (#1042)。⚠ **サーバーは enum で検証する**ので、
  /// `notificationTypes` に無い名前を混ぜると 400 で一覧ごと落ちる。値の出所は
  /// [misskeyNotificationWireNames]（`misskeyNotificationTypeMap` から導出）に
  /// 限ること。
  Future<List<MisskeyNotification>> getNotifications({
    String? sinceId,
    String? untilId,
    int? limit,
    List<String> excludeTypes = const [],
    bool grouped = false,
  }) async {
    final response = await dio.post(
      grouped ? '/api/i/notifications-grouped' : '/api/i/notifications',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
        'markAsRead': false,
        if (excludeTypes.isNotEmpty) 'excludeTypes': excludeTypes,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyNotification.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/notifications/mark-all-as-read (#1205)
  ///
  /// ⚠ **引数は無い。**Misskey は「ここまで読んだ」を持たないので、部分的な
  /// 既読にはできない。⚠ `notifications/flush` は既読ではなく**全消し**なので
  /// 取り違えない。
  Future<void> markAllNotificationsAsRead() async {
    await dio.post('/api/notifications/mark-all-as-read', data: createBody({}));
  }

  /// POST /api/notes/reactions/create
  Future<void> createReaction(String noteId, String reaction) async {
    await dio.post(
      '/api/notes/reactions/create',
      data: createBody({'noteId': noteId, 'reaction': reaction}),
    );
  }

  /// POST /api/notes/reactions/delete
  Future<void> deleteReaction(String noteId) async {
    await dio.post(
      '/api/notes/reactions/delete',
      data: createBody({'noteId': noteId}),
    );
  }

  /// POST /api/i/registry/get
  ///
  /// Returns the value stored at [key] under [scope] in the user registry.
  /// Returns `null` if the key does not exist (404).
  Future<dynamic> registryGet(String key, List<String> scope) async {
    try {
      final response = await dio.post(
        '/api/i/registry/get',
        data: createBody({'key': key, 'scope': scope}),
      );
      return response.data;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  /// POST /api/notes/search (#1041)
  ///
  /// 本文検索。⚠ **サーバーで無効化されうる。**`UNAVAILABLE`
  /// （"Search of notes unavailable."）が返る。実際プリセットのダイスキー・
  /// きゅあすきーとも返る（2026-09-04 実測）。
  ///
  /// ⚠ **原因は「全文検索バックエンド未設定」ではない (#1083-F)。**
  /// `notes/search` は本文を引きに行く前に
  /// **`RoleService.getUserPolicies(...).canSearchNotes`** を見て、false なら
  /// その場で `unavailable` を投げる（フォークのソースで確認。既定のロール
  /// ポリシーが `canSearchNotes: false`）。**ロールポリシーの話であって、
  /// Meilisearch / pgroonga の有無とは別の層。**観測される挙動も client の
  /// 実装も変わらないが、**因果を書き違えると「サーバーに検索基盤を入れれば
  /// 直る」と誤読する**。
  ///
  /// ⚠⚠ **どんな失敗でも `null` を返し、例外を投げない。**同時に投げている
  /// ユーザー検索・タグ検索は `Future.wait` で束ねられているので、**1 本でも
  /// 例外を投げると成功していた 2 本の結果まで捨てられる**（リリース前レビュー
  /// で検出）。当初は `UNAVAILABLE` だけを null に倒していたが、全文検索
  /// バックエンドは「未設定」以外に「設定されているが落ちている（500）」
  /// 「レート制限（429）」という状態を取るので、切り分けが狭すぎた。
  ///
  /// ⚠ **本文検索は検索画面の一部でしかない。**それが落ちたときにアカウント
  /// 検索・ハッシュタグ検索・notestock まで道連れにするのは、#1080 で直した
  /// 「装飾のために本体を止める」構造とまったく同じ。
  ///
  /// ⚠ **タイムアウトも短くする。**既定は 60 秒（`kAdapterReceiveTimeout`）で、
  /// 応答しないバックエンドがあると**60 秒待たされた末に結果ゼロ**になる。
  /// 本文検索が返らなくても他の結果は先に出したい。
  Future<List<MisskeyNote>?> searchNotes(String query, {int? limit}) async {
    try {
      final response = await dio.post(
        '/api/notes/search',
        data: createBody({'query': query, 'limit': ?limit}),
        options: Options(receiveTimeout: const Duration(seconds: 10)),
      );
      return (response.data as List)
          .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {
      // 失敗の種別は呼び出し側で使い分けていない（「引けなかった」で足りる）。
      return null;
    }
  }

  /// POST /api/emojis
  Future<List<Map<String, dynamic>>> getEmojis() async {
    final response = await dio.post('/api/emojis', data: {});
    final emojis = response.data['emojis'] as List;
    return emojis.cast<Map<String, dynamic>>();
  }

  /// POST /api/users/search
  Future<List<MisskeyUser>> searchUsers(String query, {int? limit}) async {
    final response = await dio.post(
      '/api/users/search',
      data: createBody({'query': query, 'limit': ?limit}),
    );
    return (response.data as List)
        .map((e) => MisskeyUser.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/users/search-by-username-and-host
  ///
  /// [host] は前方一致。`.` は自分のサーバーを指す。
  Future<List<MisskeyUser>> searchUsersByUsernameAndHost(
    String username,
    String host, {
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/users/search-by-username-and-host',
      data: createBody({'username': username, 'host': host, 'limit': ?limit}),
    );
    return (response.data as List)
        .map((e) => MisskeyUser.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/hashtags/search
  Future<List<String>> searchHashtags(String query, {int? limit}) async {
    final response = await dio.post(
      '/api/hashtags/search',
      data: createBody({'query': query, 'limit': ?limit}),
    );
    return (response.data as List).cast<String>();
  }

  /// POST /api/notes/search-by-tag
  ///
  /// [query] は**外側が OR・内側が AND** の 2 次元配列（`[["a","b"],["c"]]` ＝
  /// 「a かつ b」または「c」）。ストリーミングの `hashtag` チャンネルの `q` と
  /// 同じ形 (#1209)。
  ///
  /// ⚠⚠ **以前は `tag`（タグ 1 つ）だけを送っていた。**AND 指定のタブでも先頭の
  /// タグしか渡らず、過去分は AND になっていなかった（ストリーミングで届くぶん
  /// だけが AND だった）。
  Future<List<MisskeyNote>> searchByTag(
    List<List<String>> query, {
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/notes/search-by-tag',
      data: createBody({
        'query': query,
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/channels/timeline
  Future<List<MisskeyNote>> getChannelTimeline(
    String channelId, {
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/channels/timeline',
      data: createBody({
        'channelId': channelId,
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/channels/show
  Future<Map<String, dynamic>> showChannel(String channelId) async {
    final response = await dio.post(
      '/api/channels/show',
      data: createBody({'channelId': channelId}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/channels/followed
  Future<List<Map<String, dynamic>>> getFollowedChannels({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/channels/followed',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// チャンネルの一覧を返す API（`channels/search` / `featured` / `my-favorites`
  /// / `owned`）を呼ぶ (#1051)。
  Future<List<Map<String, dynamic>>> listChannels(
    String endpoint, {
    Map<String, dynamic> params = const {},
  }) async {
    final response = await dio.post(
      '/api/channels/$endpoint',
      data: createBody(params),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// チャンネルへの操作（`channels/follow` / `unfollow` / `favorite` /
  /// `unfavorite` / `mute/create` / `mute/delete`）を送る (#1051)。
  Future<void> channelAction(String endpoint, String channelId) async {
    await dio.post(
      '/api/channels/$endpoint',
      data: createBody({'channelId': channelId}),
    );
  }

  /// POST /api/channels/create
  ///
  /// ⚠ 応答を読まない (#1353)。読むと、保存できたのに形の違いで失敗と出る。
  Future<void> createChannel(Map<String, dynamic> params) async {
    await dio.post('/api/channels/create', data: createBody(params));
  }

  /// POST /api/channels/update
  Future<void> updateChannel(
    String channelId,
    Map<String, dynamic> params,
  ) async {
    await dio.post(
      '/api/channels/update',
      data: createBody({'channelId': channelId, ...params}),
    );
  }

  /// POST /api/flash/featured
  ///
  /// ページングは `offset` + `limit`。Pages 等の sinceId / untilId 方式では
  /// ないので注意 (#830)。
  Future<List<Map<String, dynamic>>> getFeaturedFlashes({
    int? limit,
    int? offset,
  }) async {
    final response = await dio.post(
      '/api/flash/featured',
      data: createBody({'limit': ?limit, 'offset': ?offset}),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/flash/show
  Future<Map<String, dynamic>> getFlashById(String flashId) async {
    final response = await dio.post(
      '/api/flash/show',
      data: createBody({'flashId': flashId}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/flash/my
  ///
  /// 認証ユーザー自身の Flash 一覧（非公開も含む）。`read:flash` スコープが
  /// 必要で、これを持たない旧トークンでは permission denied になる。
  Future<List<Map<String, dynamic>>> getMyFlashes({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/flash/my',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/flash/search
  ///
  /// ⚠ `limit` の既定は 5 件なので、呼ぶ側が明示する (#1351)。
  Future<List<Map<String, dynamic>>> searchFlashes(
    String query, {
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/flash/search',
      data: createBody({
        'query': query,
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/flash/delete
  ///
  /// `write:flash` スコープが要る (#1351)。旧トークンは 403 になる。
  Future<void> deleteFlash(String flashId) async {
    await dio.post('/api/flash/delete', data: createBody({'flashId': flashId}));
  }

  /// POST /api/flash/my-likes
  ///
  /// `{ id, flash }` の配列を返す。`id` は **ライクエントリ ID** であり
  /// Flash ID ではない。呼び出し側で `flash` を取り出すこと。
  Future<List<Map<String, dynamic>>> getMyFlashLikes({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/flash/my-likes',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/flash/like
  Future<void> likeFlash(String flashId) async {
    await dio.post('/api/flash/like', data: createBody({'flashId': flashId}));
  }

  /// POST /api/flash/unlike
  Future<void> unlikeFlash(String flashId) async {
    await dio.post('/api/flash/unlike', data: createBody({'flashId': flashId}));
  }

  /// POST /api/gallery/featured
  Future<List<Map<String, dynamic>>> getGalleryFeatured({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/gallery/featured',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/gallery/posts (#1053)。新着の一覧（新しい順）。
  Future<List<Map<String, dynamic>>> getRecentGalleryPosts({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/gallery/posts',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/gallery/posts/like (#1053)
  Future<void> likeGalleryPost(String postId) async {
    await dio.post(
      '/api/gallery/posts/like',
      data: createBody({'postId': postId}),
    );
  }

  /// POST /api/gallery/posts/unlike (#1053)
  Future<void> unlikeGalleryPost(String postId) async {
    await dio.post(
      '/api/gallery/posts/unlike',
      data: createBody({'postId': postId}),
    );
  }

  /// POST /api/gallery/posts/show
  Future<Map<String, dynamic>> showGalleryPost(String postId) async {
    final response = await dio.post(
      '/api/gallery/posts/show',
      data: createBody({'postId': postId}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/users/gallery/posts
  Future<List<Map<String, dynamic>>> getUserGalleryPosts(
    String userId, {
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/users/gallery/posts',
      data: createBody({
        'userId': userId,
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/notes/translate
  Future<Map<String, dynamic>> translateNote(
    String noteId, {
    String targetLang = 'ja',
  }) async {
    final response = await dio.post(
      '/api/notes/translate',
      data: createBody({'noteId': noteId, 'targetLang': targetLang}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/users/pages
  ///
  /// **公開ページしか返らない**: サーバー側が `page.visibility = 'public'` を
  /// 無条件に AND しており、非公開（followers / specified）を含めるパラメータが
  /// ない。認証ユーザー自身のページを漏れなく取るには [getMyPages] を使う
  /// (#847)。
  Future<List<Map<String, dynamic>>> getUserPages(
    String userId, {
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/users/pages',
      data: createBody({
        'userId': userId,
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/i/pages
  ///
  /// 認証ユーザー自身のページ一覧。[getUserPages] と違い visibility で絞られず
  /// **非公開ページも返る** (#847)。`read:pages` スコープが必要で、これを持たない
  /// 旧トークンでは permission denied になるため、呼び出し側は [getUserPages] へ
  /// フォールバックできるようにしておくこと。
  Future<List<Map<String, dynamic>>> getMyPages({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/i/pages',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/pages/show (by id)
  Future<Map<String, dynamic>> getPageById(String pageId) async {
    final response = await dio.post(
      '/api/pages/show',
      data: createBody({'pageId': pageId}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/pages/show (by username + name)
  Future<Map<String, dynamic>> getPageByName({
    required String username,
    required String name,
  }) async {
    final response = await dio.post(
      '/api/pages/show',
      data: createBody({'username': username, 'name': name}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/pages/featured
  Future<List<Map<String, dynamic>>> getFeaturedPages({int? limit}) async {
    final response = await dio.post(
      '/api/pages/featured',
      data: createBody({'limit': ?limit}),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/i/page-likes
  ///
  /// Returns an array of `{ id, page }` entries. Caller is responsible for
  /// extracting `page` from each entry.
  Future<List<Map<String, dynamic>>> getMyPageLikes({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/i/page-likes',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/pages/like
  Future<void> likePage(String pageId) async {
    await dio.post('/api/pages/like', data: createBody({'pageId': pageId}));
  }

  /// POST /api/pages/unlike
  Future<void> unlikePage(String pageId) async {
    await dio.post('/api/pages/unlike', data: createBody({'pageId': pageId}));
  }

  /// POST /api/clips/list
  Future<List<Map<String, dynamic>>> getClips() async {
    final response = await dio.post('/api/clips/list', data: createBody({}));
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/clips/notes
  Future<List<MisskeyNote>> getClipNotes(
    String clipId, {
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/clips/notes',
      data: createBody({
        'clipId': clipId,
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/clips/create (#1050)
  Future<Map<String, dynamic>> createClip(Map<String, dynamic> params) async {
    final response = await dio.post(
      '/api/clips/create',
      data: createBody(params),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/clips/update (#1050)
  Future<void> updateClip(String clipId, Map<String, dynamic> params) async {
    await dio.post(
      '/api/clips/update',
      data: createBody({'clipId': clipId, ...params}),
    );
  }

  /// POST /api/clips/delete (#1050)
  Future<void> deleteClip(String clipId) async {
    await dio.post('/api/clips/delete', data: createBody({'clipId': clipId}));
  }

  /// POST /api/clips/add-note (#1050)
  Future<void> addNoteToClip(String clipId, String noteId) async {
    await dio.post(
      '/api/clips/add-note',
      data: createBody({'clipId': clipId, 'noteId': noteId}),
    );
  }

  /// POST /api/clips/remove-note (#1050)
  Future<void> removeNoteFromClip(String clipId, String noteId) async {
    await dio.post(
      '/api/clips/remove-note',
      data: createBody({'clipId': clipId, 'noteId': noteId}),
    );
  }

  /// POST /api/users/clips (#1377)。その人の公開のクリップ。
  Future<List<Map<String, dynamic>>> getUserClips(
    String userId, {
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/users/clips',
      data: createBody({
        'userId': userId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/clips/show (#1377)
  Future<Map<String, dynamic>> showClip(String clipId) async {
    final response = await dio.post(
      '/api/clips/show',
      data: createBody({'clipId': clipId}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/clips/my-favorites (#1377)
  Future<List<Map<String, dynamic>>> getFavoriteClips() async {
    final response = await dio.post(
      '/api/clips/my-favorites',
      data: createBody({}),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/clips/favorite (#1377)
  Future<void> favoriteClip(String clipId) async {
    await dio.post('/api/clips/favorite', data: createBody({'clipId': clipId}));
  }

  /// POST /api/clips/unfavorite (#1377)
  Future<void> unfavoriteClip(String clipId) async {
    await dio.post(
      '/api/clips/unfavorite',
      data: createBody({'clipId': clipId}),
    );
  }

  /// POST /api/notes/clips (#1050)。⚠ 公開のクリップしか返らない（ほかの人の
  /// ものも含む）。
  Future<List<Map<String, dynamic>>> getClipsContainingNote(
    String noteId,
  ) async {
    final response = await dio.post(
      '/api/notes/clips',
      data: createBody({'noteId': noteId}),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/antennas/list
  Future<List<Map<String, dynamic>>> getAntennas() async {
    final response = await dio.post('/api/antennas/list', data: createBody({}));
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/antennas/create (#1052)
  Future<void> createAntenna(Map<String, dynamic> params) async {
    await dio.post('/api/antennas/create', data: createBody(params));
  }

  /// POST /api/antennas/update (#1052)
  Future<void> updateAntenna(
    String antennaId,
    Map<String, dynamic> params,
  ) async {
    await dio.post(
      '/api/antennas/update',
      data: createBody({'antennaId': antennaId, ...params}),
    );
  }

  /// POST /api/antennas/delete (#1052)
  Future<void> deleteAntenna(String antennaId) async {
    await dio.post(
      '/api/antennas/delete',
      data: createBody({'antennaId': antennaId}),
    );
  }

  /// POST /api/antennas/notes
  Future<List<MisskeyNote>> getAntennaNotes(
    String antennaId, {
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/antennas/notes',
      data: createBody({
        'antennaId': antennaId,
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/ap/show — resolve a remote URI to a local object.
  Future<Map<String, dynamic>> apShow(String uri) async {
    final response = await dio.post(
      '/api/ap/show',
      data: createBody({'uri': uri}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/notes/hybrid-timeline (social = home + local)
  Future<List<MisskeyNote>> getHybridTimeline({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/notes/hybrid-timeline',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/notes/local-timeline
  Future<List<MisskeyNote>> getLocalTimeline({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/notes/local-timeline',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/notes/global-timeline
  Future<List<MisskeyNote>> getGlobalTimeline({
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/notes/global-timeline',
      data: createBody({
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/users/lists/list
  Future<List<MisskeyList>> getLists() async {
    final response = await dio.post(
      '/api/users/lists/list',
      data: createBody(),
    );
    return (response.data as List)
        .map((e) => MisskeyList.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// POST /api/users/lists/create
  Future<MisskeyList> createList(String name) async {
    final response = await dio.post(
      '/api/users/lists/create',
      data: createBody({'name': name}),
    );
    return MisskeyList.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/users/lists/update
  Future<MisskeyList> updateList(String listId, String name) async {
    final response = await dio.post(
      '/api/users/lists/update',
      data: createBody({'listId': listId, 'name': name}),
    );
    return MisskeyList.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/users/lists/update — リストの公開 / 非公開だけを変える (#1211)。
  ///
  /// ⚠ `name` は送らない（必須は `listId` だけで、送らなかった項目は変わらない）。
  Future<MisskeyList> updateListVisibility(
    String listId, {
    required bool isPublic,
  }) async {
    final response = await dio.post(
      '/api/users/lists/update',
      data: createBody({'listId': listId, 'isPublic': isPublic}),
    );
    return MisskeyList.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/users/lists/delete
  Future<void> deleteList(String listId) async {
    await dio.post(
      '/api/users/lists/delete',
      data: createBody({'listId': listId}),
    );
  }

  /// POST /api/users/lists/show
  Future<Map<String, dynamic>> showList(String listId) async {
    final response = await dio.post(
      '/api/users/lists/show',
      data: createBody({'listId': listId}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/users/lists/push
  Future<void> pushListUser(String listId, String userId) async {
    await dio.post(
      '/api/users/lists/push',
      data: createBody({'listId': listId, 'userId': userId}),
    );
  }

  /// POST /api/users/lists/pull
  Future<void> pullListUser(String listId, String userId) async {
    await dio.post(
      '/api/users/lists/pull',
      data: createBody({'listId': listId, 'userId': userId}),
    );
  }

  /// POST /api/notes/user-list-timeline
  Future<List<MisskeyNote>> getUserListTimeline(
    String listId, {
    String? sinceId,
    String? untilId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/notes/user-list-timeline',
      data: createBody({
        'listId': listId,
        'sinceId': ?sinceId,
        'untilId': ?untilId,
        'limit': ?limit,
      }),
    );
    return (response.data as List)
        .map((e) => MisskeyNote.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<void> votePoll(String noteId, int choice) async {
    await dio.post(
      '/api/notes/polls/vote',
      data: createBody({'noteId': noteId, 'choice': choice}),
    );
  }

  /// POST /api/i/update
  Future<MisskeyUser> updateI({
    String? name,
    String? description,
    String? avatarId,
    String? bannerId,
    List<Map<String, String>>? fields,
    bool? isLocked,
    bool? isExplorable,
    List<Object>? mutedWords,
    List<Object>? hardMutedWords,
    List<String>? mutedInstances,
    List<Map<String, Object>>? avatarDecorations,
  }) async {
    final params = <String, dynamic>{
      // ⚠ 配列ごと置き換わる (#1349)。空なら全部外す。
      'avatarDecorations': ?avatarDecorations,
      'avatarId': ?avatarId,
      'bannerId': ?bannerId,
      'fields': ?fields,
      // null は「変更しない」でキーを送らない (#865)。
      'isLocked': ?isLocked,
      'isExplorable': ?isExplorable,
      // ワードミュート (#1290)。⚠ **全置換**（差分ではない）。要素は
      // `List<String>`（キーワードの AND）か `String`（正規表現）。
      'mutedWords': ?mutedWords,
      'hardMutedWords': ?hardMutedWords,
      // サーバーミュート (#1455)。⚠ これも全置換。
      'mutedInstances': ?mutedInstances,
    };
    // Misskey rejects "" but accepts explicit null to clear a field.
    // null parameter = "not changing" (omit key), empty string = "clear" (send null value).
    if (name != null) {
      params['name'] = name.isEmpty ? null : name;
    }
    if (description != null) {
      params['description'] = description.isEmpty ? null : description;
    }
    final response = await dio.post('/api/i/update', data: createBody(params));
    return MisskeyUser.fromJson(response.data as Map<String, dynamic>);
  }

  /// POST /api/ping
  Future<Map<String, dynamic>> ping() async {
    final response = await dio.post('/api/ping', data: {});
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/meta (no authentication required)
  Future<Map<String, dynamic>> getMeta() async {
    final response = await dio.post('/api/meta', data: {});
    return response.data as Map<String, dynamic>;
  }

  /// GET /url
  Future<Map<String, dynamic>> getUrlPreview(String url) async {
    final response = await dio.get('/url', queryParameters: {'url': url});
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/chat/history
  ///
  /// Misskey 本家 endpoints/chat/history.ts の paramDef は `{limit, room}` のみで、
  /// `untilId` はサーバー側で paramDef に無く Ajv が黙殺するため受け付けない
  /// (#445)。ページングは非対応。`limit=100` 程度の一回取り運用が想定。
  ///
  /// [room] を true にするとルームスレッドの履歴 (ChatMessageDetailed の
  /// `toRoomId` / `toRoom` 形) を返す (#438)。
  Future<List<Map<String, dynamic>>> getChatHistory({
    int? limit,
    bool room = false,
  }) async {
    final response = await dio.post(
      '/api/chat/history',
      data: createBody({'limit': ?limit, 'room': room}),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/chat/messages/user-timeline
  Future<List<Map<String, dynamic>>> getChatUserMessages({
    required String userId,
    String? untilId,
    String? sinceId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/chat/messages/user-timeline',
      data: createBody({
        'userId': userId,
        'untilId': ?untilId,
        'sinceId': ?sinceId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/chat/messages/search (#1188)。ページングは無く、上限は 100 件。
  Future<List<Map<String, dynamic>>> searchChatMessages({
    required String query,
    String? userId,
    String? roomId,
    int limit = 100,
  }) async {
    final response = await dio.post(
      '/api/chat/messages/search',
      data: createBody({
        'query': query,
        'limit': limit,
        'userId': ?userId,
        'roomId': ?roomId,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/chat/messages/create-to-user
  Future<Map<String, dynamic>> createChatMessageToUser({
    required String toUserId,
    String? text,
    String? fileId,
  }) async {
    final response = await dio.post(
      '/api/chat/messages/create-to-user',
      data: createBody({
        'toUserId': toUserId,
        'text': ?text,
        'fileId': ?fileId,
      }),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/chat/messages/delete
  Future<void> deleteChatMessage(String messageId) async {
    await dio.post(
      '/api/chat/messages/delete',
      data: createBody({'messageId': messageId}),
    );
  }

  /// POST /api/chat/read-all
  Future<void> markAllChatRead() async {
    await dio.post('/api/chat/read-all', data: createBody());
  }

  /// POST /api/chat/messages/react (#612)
  Future<void> reactToChatMessage({
    required String messageId,
    required String reaction,
  }) async {
    await dio.post(
      '/api/chat/messages/react',
      data: createBody({'messageId': messageId, 'reaction': reaction}),
    );
  }

  /// POST /api/chat/messages/unreact (#612)
  Future<void> unreactToChatMessage({
    required String messageId,
    required String reaction,
  }) async {
    await dio.post(
      '/api/chat/messages/unreact',
      data: createBody({'messageId': messageId, 'reaction': reaction}),
    );
  }

  // === chat rooms (#438) =====================================================

  /// POST /api/chat/messages/room-timeline
  Future<List<Map<String, dynamic>>> getChatRoomMessages({
    required String roomId,
    String? untilId,
    String? sinceId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/chat/messages/room-timeline',
      data: createBody({
        'roomId': roomId,
        'untilId': ?untilId,
        'sinceId': ?sinceId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/chat/messages/create-to-room
  Future<Map<String, dynamic>> createChatMessageToRoom({
    required String toRoomId,
    String? text,
    String? fileId,
  }) async {
    final response = await dio.post(
      '/api/chat/messages/create-to-room',
      data: createBody({
        'toRoomId': toRoomId,
        'text': ?text,
        'fileId': ?fileId,
      }),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/chat/rooms/create
  Future<Map<String, dynamic>> createChatRoom({
    required String name,
    String? description,
  }) async {
    final response = await dio.post(
      '/api/chat/rooms/create',
      data: createBody({'name': name, 'description': ?description}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/chat/rooms/show
  Future<Map<String, dynamic>> getChatRoom(String roomId) async {
    final response = await dio.post(
      '/api/chat/rooms/show',
      data: createBody({'roomId': roomId}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/chat/rooms/update
  Future<Map<String, dynamic>> updateChatRoom({
    required String roomId,
    String? name,
    String? description,
  }) async {
    final response = await dio.post(
      '/api/chat/rooms/update',
      data: createBody({
        'roomId': roomId,
        'name': ?name,
        'description': ?description,
      }),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/chat/rooms/delete
  Future<void> deleteChatRoom(String roomId) async {
    await dio.post(
      '/api/chat/rooms/delete',
      data: createBody({'roomId': roomId}),
    );
  }

  /// POST /api/chat/rooms/join
  Future<Map<String, dynamic>> joinChatRoom(String roomId) async {
    final response = await dio.post(
      '/api/chat/rooms/join',
      data: createBody({'roomId': roomId}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/chat/rooms/leave
  Future<void> leaveChatRoom(String roomId) async {
    await dio.post(
      '/api/chat/rooms/leave',
      data: createBody({'roomId': roomId}),
    );
  }

  /// POST /api/chat/rooms/joining
  Future<List<Map<String, dynamic>>> getJoiningChatRooms({
    String? untilId,
    String? sinceId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/chat/rooms/joining',
      data: createBody({
        'untilId': ?untilId,
        'sinceId': ?sinceId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/chat/rooms/owned
  Future<List<Map<String, dynamic>>> getOwnedChatRooms({
    String? untilId,
    String? sinceId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/chat/rooms/owned',
      data: createBody({
        'untilId': ?untilId,
        'sinceId': ?sinceId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/chat/rooms/members
  Future<List<Map<String, dynamic>>> getChatRoomMembers({
    required String roomId,
    String? untilId,
    String? sinceId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/chat/rooms/members',
      data: createBody({
        'roomId': roomId,
        'untilId': ?untilId,
        'sinceId': ?sinceId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/chat/rooms/mute
  ///
  /// 自分の view から指定ルームをミュート / アンミュート。Misskey 本家 mute.ts の
  /// paramDef は `{ roomId, mute: boolean }`。
  Future<void> setChatRoomMute({
    required String roomId,
    required bool mute,
  }) async {
    await dio.post(
      '/api/chat/rooms/mute',
      data: createBody({'roomId': roomId, 'mute': mute}),
    );
  }

  /// POST /api/chat/rooms/invitations/create
  Future<Map<String, dynamic>> createChatRoomInvitation({
    required String roomId,
    required String userId,
  }) async {
    final response = await dio.post(
      '/api/chat/rooms/invitations/create',
      data: createBody({'roomId': roomId, 'userId': userId}),
    );
    return response.data as Map<String, dynamic>;
  }

  /// POST /api/chat/rooms/invitations/ignore
  Future<void> ignoreChatRoomInvitation(String roomId) async {
    await dio.post(
      '/api/chat/rooms/invitations/ignore',
      data: createBody({'roomId': roomId}),
    );
  }

  /// POST /api/chat/rooms/invitations/inbox
  Future<List<Map<String, dynamic>>> getChatRoomInvitationInbox({
    String? untilId,
    String? sinceId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/chat/rooms/invitations/inbox',
      data: createBody({
        'untilId': ?untilId,
        'sinceId': ?sinceId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// POST /api/chat/rooms/invitations/outbox
  Future<List<Map<String, dynamic>>> getChatRoomInvitationOutbox({
    String? untilId,
    String? sinceId,
    int? limit,
  }) async {
    final response = await dio.post(
      '/api/chat/rooms/invitations/outbox',
      data: createBody({
        'untilId': ?untilId,
        'sinceId': ?sinceId,
        'limit': ?limit,
      }),
    );
    return (response.data as List).cast<Map<String, dynamic>>();
  }

  /// Web Push サブスクリプション登録。POST /api/sw/register
  ///
  /// Mastodon 側の [MastodonClient.subscribePush] と対で、3 層（interface /
  /// adapter / client）で同一名に統一している。
  Future<Map<String, dynamic>> subscribePush({
    required String endpoint,
    required String publickey,
    required String auth,
  }) async {
    final response = await dio.post(
      '/api/sw/register',
      data: createBody({
        'endpoint': endpoint,
        'publickey': publickey,
        'auth': auth,
      }),
    );
    return response.data as Map<String, dynamic>;
  }

  /// Web Push サブスクリプション解除。POST /api/sw/unregister
  ///
  /// ⚠⚠ **2026.10.0 以降は `auth` / `publickey` が必須**（#1201）。資格情報では
  /// なく購読の auth secret (RFC 8291) で所有を確認する作りに変わったため、
  /// `endpoint` 単体では `INVALID_PARAM`（`must have required property 'auth'`）
  /// の 400 になる。
  ///
  /// ⚠ **版で分岐しない。**2026.10.0 より前の `paramDef` は `endpoint` のみを
  /// 宣言しているが `additionalProperties: false` を持たず、Misskey の Ajv も
  /// `removeAdditional` 無しなので**余分なキーは無視される**。
  ///
  /// ⚠ [publickey] / [auth] が null のときは送らない —— 鍵が読めないインストール
  /// （v1.20 以前からのアップグレード）でも、従来どおり endpoint だけで試す。
  Future<void> unsubscribePush({
    required String endpoint,
    String? publickey,
    String? auth,
  }) async {
    await dio.post(
      '/api/sw/unregister',
      data: createBody({
        'endpoint': endpoint,
        'publickey': ?publickey,
        'auth': ?auth,
      }),
    );
  }
}
