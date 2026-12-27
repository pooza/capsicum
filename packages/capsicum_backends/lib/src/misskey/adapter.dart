import 'dart:async';
import 'dart:developer' as developer;

import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:fediverse_objects/fediverse_objects.dart';
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../privacy_settings_mapping.dart';
import 'antenna_mapping.dart';
import 'chat_room_streaming.dart';
import 'chat_streaming.dart';
import 'client.dart';
import 'clip_mapping.dart';
import 'extensions.dart';
import 'notification_streaming.dart';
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

class MisskeyCapabilities extends AdapterCapabilities {
  @override
  Set<PostScope> get supportedScopes => {
    PostScope.public,
    PostScope.unlisted,
    PostScope.followersOnly,
    // 「指名」（`specified`）。宛先は投稿画面の「宛先」の行で決める (#1165)。
    // ⚠ #1043 では、宛先を組み立てる導線が無かったので選択肢から外していた
    // （選べるのに誰にも届かない投稿ができるため）。宛先の画面ができたので戻す。
    // ⚠ 宛先が空のまま送れないことは、投稿画面の側が止める。
    PostScope.direct,
    // ⚠ **受信側の表示は別経路なので影響しない**（`extensions.dart` の
    // `'specified': PostScope.direct` は残す）。Misskey の 1 対 1 のやり取りは
    // #248 のチャット機能が担う。
  };

  @override
  Set<Formatting> get supportedFormattings => {Formatting.mfm};

  @override
  Set<TimelineType> get supportedTimelines => {
    TimelineType.home,
    TimelineType.local,
    TimelineType.social,
    TimelineType.federated,
  };

  @override
  int? get maxPostContentLength => 3000;

  /// `notes/create` の JSON Schema `maxLength`（ajv）と DB の型はどちらも
  /// コードポイント。CW は `text` とは別枠の 500 (#1034)。
  @override
  PostLengthRule get postLengthRule => PostLengthRule.codePoints;

  // 指名の宛先は `visibleUserIds` で渡す (#1165)。
  @override
  bool get directRecipientsAsIdList => true;
}

/// 400 の本文が「`excludeTypes` に知らない種別が入っていた」を指しているか
/// (#1251)。
///
/// Misskey は引数の検証に落ちると
/// `{error: {code: 'INVALID_PARAM', info: {param: '#/properties/excludeTypes/items/enum', …}}}`
/// を返す（`endpoint-base.ts`）。古い版は新しい通知種別を enum に持たないので、
/// 除外に入れるとこれが返る。
///
/// - `INVALID_PARAM` で `param` が `excludeTypes` を指している → true
/// - `INVALID_PARAM` だが `param` が別の引数 → false（別の原因）
/// - `code` が別のもの → false
/// - ⚠ **本文から読み取れないときは true**（`info` を返さないフォーク向け。
///   読み取れないからと false にすると、そのサーバーでは通知が出なくなる ——
///   広く読むほうの最悪は「絞り込みが手元処理になる」で、狭く読むほうの最悪は
///   「通知が出ない」）
bool misskeyRejectedExcludeTypes(Object? body) {
  final error = body is Map ? body['error'] : null;
  if (error is! Map) return true;
  final code = error['code'];
  if (code is! String) return true;
  if (code != 'INVALID_PARAM') return false;
  final info = error['info'];
  final param = info is Map ? info['param'] : null;
  if (param is! String) return true;
  return param.contains('excludeTypes');
}

class MisskeyAdapter extends DecentralizedBackendAdapter
    with
        MisskeyFamily,
        AchievementSupport,
        AvatarDecorationSupport,
        BookmarkSupport,
        ThreadMuteSupport,
        RepostMuteSupport,
        FollowRepliesSupport,
        AnnouncementSupport,
        FollowSupport,
        FollowRequestSupport,
        NotificationSupport,
        // 既読を全部の単位で返す (#1205)。Mastodon は位置で返せるので
        // MarkerSupport の側。
        NotificationReadSupport,
        NotificationUnreadCountSupport,
        SearchSupport,
        ReactionSupport,
        // ローカルのみ（`localOnly`・どの公開範囲とも組み合わさる・#1440）。
        LocalOnlyPostSupport,
        CustomEmojiSupport,
        ListSupport,
        HashtagSupport,
        PollSupport,
        LoginSupport,
        StreamSupport,
        NotificationStreamSupport,
        MediaUpdateSupport,
        ProfileEditSupport,
        ChannelSupport,
        ChannelManagementSupport,
        ClipSupport,
        ClipManagementSupport,
        ClipFavoriteSupport,
        FlashSupport,
        GallerySupport,
        AntennaSupport,
        AntennaManagementSupport,
        ReportSupport,
        PinSupport,
        PushSubscriptionSupport,
        ScheduleSupport,
        DraftSupport,
        TranslationSupport,
        DriveSupport,
        PagesSupport,
        TimelineCacheSupport,
        MulukhiyaRepostSupport,
        ChatSupport,
        WordMuteSupport,
        // サーバーミュート (#1455)。
        ServerBlockSupport,
        // プライバシーとつながりやすさ (#1375)。
        PrivacySettingsSupport,
        // アカウントの削除でトークンを取り消す (#1401)。
        TokenRevokeSupport {
  /// 本線 TL の購読。キーごとに 1 本ずつソケットを張る (#1089)。
  ///
  /// ⚠ 以前は単数で持っており、2 本目の購読が 1 本目を黙って止めていた（B-1）。
  /// ルーム購読（[_chatRoomStreamings]）と同じ「キー付きレジストリ」の形。
  final Map<String, MisskeyStreaming> _streamings = {};

  /// 本線 TL の WebSocket を開く手段。**テスト用**（ローカルのサーバーへ向ける）。
  /// null なら実際に [host] へ接続する。
  WebSocketChannel Function(Uri uri)? timelineChannelFactory;
  MisskeyNotificationStreaming? _notificationStreaming;
  MisskeyChatStreaming? _chatStreaming;
  // ルーム毎に 1 本ずつ WebSocket を張る (chatRoom channel は roomId 必須で
  // aggregate 不可、#438)。表示中のルームに対して都度購読 / 切断する。
  final Map<String, MisskeyChatRoomStreaming> _chatRoomStreamings = {};
  final MisskeyClient client;

  /// 要素は `List<String>`（キーワードの AND）か `String`（正規表現）。#1288
  List<Object> _mutedWords = [];
  List<Object> _hardMutedWords = [];
  final Set<String> _adminRoleIds = {};
  User? _myUser;
  // _canWriteChat は user.canChat (chatAvailability == 'available') と一致。
  // readonly / unavailable はどちらも false。
  // 読み取り側は permissive に倒す方針なので flag を持たず、`canReadChat`
  // は常に true を返す (#446)。
  bool _canWriteChat = true;

  void applyAdminRoleIds(List<String> ids) => _adminRoleIds.addAll(ids);

  @override
  final String host;

  @override
  final AdapterCapabilities capabilities = MisskeyCapabilities();

  static const _permissions = [
    'read:account',
    'write:account',
    'read:blocks',
    'write:blocks',
    'read:channels',
    'write:channels',
    'read:chat',
    'write:chat',
    'read:drive',
    'write:drive',
    'read:favorites',
    'write:favorites',
    'read:following',
    'write:following',
    'read:mutes',
    'write:mutes',
    'read:notifications',
    'write:notifications',
    'write:notes',
    // Pages の「いいね」一覧取得 (i/page-likes) と like/unlike (#615 / #617)。
    // これが無いと getLikedPages / likePage が permission denied で失敗する。
    'read:page-likes',
    'write:page-likes',
    // 自分のページ一覧 (i/pages) に非公開ページを含めるため (#847)。これが無い
    // 旧トークンでは getMyPages が permission denied になり、呼び出し側が
    // users/pages（公開のみ）へフォールバックする。
    'read:pages',
    // Play（Flash）の like/unlike と自分/いいねした Play 一覧 (#830)。これが無い
    // と flash/like・flash/unlike が write:flash-likes 不足で 403 になり、いいねが
    // 全ユーザーで機能不全になる（page-likes と同型）。既存トークンは再ログインで
    // 新スコープを取得する。
    'read:flash',
    'read:flash-likes',
    'write:flash-likes',
    // 自分の Play の削除 (#1351)。旧トークンは 403 で、再ログインを案内する。
    'write:flash',
    // ギャラリーのいいね / 取り消し (#1053)。旧トークンは 403 で、再ログインを
    // 案内する（Play のいいねと同じ）。
    'write:gallery-likes',
    // ほかの人のクリップのお気に入りと、その一覧 (#1377)。旧トークンは 403 で、
    // 再ログインを案内する（ギャラリーのいいねと同じ）。
    'read:clip-favorite',
    'write:clip-favorite',
    'read:reactions',
    'write:reactions',
    'write:report-abuse',
    'write:votes',
  ];

  MisskeyAdapter._(this.client, this.host);

  static Future<MisskeyAdapter> create(String host) async {
    final client = MisskeyClient(host);
    return MisskeyAdapter._(client, host);
  }

  // BackendAdapter

  @override
  FutureOr<void> applySecrets(
    ClientSecretData? clientSecret,
    UserSecret userSecret,
  ) {
    client.setAccessToken(userSecret.accessToken);
  }

  // TokenRevokeSupport (#1401)

  /// アカウントを削除したときに、トークンを `/api/i/revoke-token` で取り消す。
  /// ⚠ 2026.9.0 より前のサーバーではエラーになる（呼ぶ側はベストエフォート）。
  @override
  Future<void> revokeOwnToken(
    UserSecret userSecret, {
    ClientSecretData? clientSecret,
  }) => client.revokeOwnToken(userSecret.accessToken);

  // PrivacySettingsSupport (#1375)

  @override
  Future<PrivacySettings> getPrivacySettings() async =>
      misskeyPrivacySettingsFromJson(await client.getIJson());

  @override
  Future<PrivacySettings> updatePrivacySettings(
    PrivacySettings changes,
  ) async => misskeyPrivacySettingsFromJson(
    await client.updateIPrivacy(
      isLocked: changes.locked,
      isExplorable: changes.discoverable,
      autoAcceptFollowed: changes.autoAcceptFollowed,
      publicReactions: changes.publicReactions,
      followingVisibility: changes.followingVisibility?.serverValue,
      followersVisibility: changes.followersVisibility?.serverValue,
      hideOnlineStatus: changes.hideOnlineStatus,
      noCrawle: changes.searchEngineHidden,
      preventAiLearning: changes.preventAiLearning,
      requireSigninToViewContents: changes.requireSigninToViewContents,
    ),
  );

  // WordMuteSupport (#1290)

  @override
  Future<({List<Object> soft, List<Object> hard})> getWordMutes() async {
    final user = await client.getI();
    _mutedWords = user.mutedWords ?? [];
    _hardMutedWords = user.hardMutedWords ?? [];
    return (soft: _mutedWords, hard: _hardMutedWords);
  }

  /// ⚠ **応答の `MeDetailed` で保持語を更新する。**しないと、次の TTL（#1185）で
  /// `getMyself` が走るまで古い語で判定し続ける。
  @override
  Future<void> setWordMutes({List<Object>? soft, List<Object>? hard}) async {
    final user = await client.updateI(mutedWords: soft, hardMutedWords: hard);
    _mutedWords = user.mutedWords ?? [];
    _hardMutedWords = user.hardMutedWords ?? [];
  }

  @override
  ServerBlockKind get serverBlockKind => ServerBlockKind.mute;

  @override
  Future<({List<String> hosts, String? nextCursor})> getBlockedServers({
    String? cursor,
  }) async => (hosts: await _mutedInstances(), nextCursor: null);

  @override
  Future<void> blockServer(String host) => _changeMutedInstances(
    (current) => current.contains(host) ? null : [...current, host],
  );

  @override
  Future<void> unblockServer(String host) => _changeMutedInstances(
    (current) => current.contains(host)
        ? [
            for (final h in current)
              if (h != host) h,
          ]
        : null,
  );

  Future<void> _mutedInstancesChange = Future<void>.value();

  /// 一覧を [change] の結果に変える。null なら変えない。
  ///
  /// ⚠ 読んでから書き終えるまでを 1 件ずつにする。続けて解除すると、先の解除を
  /// 後の書き込みが巻き戻すため。
  Future<void> _changeMutedInstances(
    List<String>? Function(List<String> current) change,
  ) {
    final result = _mutedInstancesChange.then((_) async {
      final next = change(await _mutedInstances());
      if (next != null) await client.updateI(mutedInstances: next);
    });
    _mutedInstancesChange = result.catchError((_) {});
    return result;
  }

  /// ⚠⚠ `i/update` は全置換なので、変える直前に必ず取り直す（ほかの端末で
  /// 足したものを消さない）。⚠ 項目が無い応答を空と読むと、1 件足しただけで
  /// 残りを全部消すので、読めなかったことにする。
  Future<List<String>> _mutedInstances() async {
    final user = await client.getI();
    return user.mutedInstances ??
        (throw const FormatException('mutedInstances is missing'));
  }

  @override
  Future<User> getMyself() async {
    final user = await client.getI();
    _mutedWords = user.mutedWords ?? [];
    _hardMutedWords = user.hardMutedWords ?? [];
    // canChat は roleService.getUserPolicies(...).chatAvailability === 'available'
    // をサーバー側で boolean 化したもの (UserEntityService.ts:561)。Misskey が
    // フィールドを返さない古いフォーク・bot 不許可ロール等では null になる。
    // 書き込み (canWriteChat) は strictly available のみ true。読み取り側
    // (canReadChat) は permissive 方針で常に true (#446)。
    _canWriteChat = user.canChat ?? false;
    final me = user.toCapsicum(host, adminRoleIds: _adminRoleIds);
    _myUser = me;
    return me;
  }

  @override
  Future<User?> getUser(String username, [String? remoteHost]) async {
    final user = await client.showUserByName(username, remoteHost);
    return user?.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  @override
  Future<User> getUserById(String id) async {
    final user = await client.showUser(id);
    return user.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  Future<List<Post>> getUserPosts(
    String id, {
    String? maxId,
    bool? onlyMedia,
    // Mastodon の show_media_replies (#809) 相当が Misskey には無いため受理のみ。
    // プロフィール画面は dynamic dispatch で両アダプタに同じ引数を渡すので、
    // シグネチャを揃える。Misskey のユーザー投稿では常に未指定 (null) になる。
    bool? excludeReplies,
  }) async {
    final notes = await client.getUserNotes(
      id,
      untilId: maxId,
      limit: 20,
      withFiles: onlyMedia,
    );
    return _safeConvert(
      notes,
      (n) => n.toCapsicum(host, adminRoleIds: _adminRoleIds),
      (n) => n.id,
    ).results;
  }

  Future<List<Post>> getPinnedPosts(String id) async {
    final user = await client.showUser(id);
    final rawNotes = user.pinnedNotes ?? [];
    final notes = rawNotes.map((e) => MisskeyNote.fromJson(e)).toList();
    return _safeConvert(
      notes,
      (n) => n.toCapsicum(host, pinned: true, adminRoleIds: _adminRoleIds),
      (n) => n.id,
    ).results;
  }

  /// モロヘイヤの再投稿レスポンスは `POST /api/notes/create` と同じ形で、
  /// **`createdNote` に包まれる**（mulukhiya#4491）。
  @override
  Post? parseRepostedPost(Map<String, dynamic> json) {
    try {
      final note = json['createdNote'];
      if (note is! Map<String, dynamic>) return null;
      return MisskeyNote.fromJson(
        note,
      ).toCapsicum(host, adminRoleIds: _adminRoleIds);
    } catch (_) {
      // 版差で形が違っても、サーバー側では再投稿は成功している。素通しして
      // streaming / リフレッシュに委ねる。
      return null;
    }
  }

  @override
  Future<Post?> postStatus(PostDraft draft) async {
    if (draft.scheduledAt != null) {
      await client.createScheduledNote(
        text: draft.content ?? '',
        visibility: misskeyVisibilityFromScope(draft.scope),
        scheduledAt: draft.scheduledAt!,
        replyId: draft.inReplyToId,
        renoteId: draft.quoteId,
        fileIds: draft.mediaIds.isNotEmpty ? draft.mediaIds : null,
        cw: draft.spoilerText,
        localOnly: draft.localOnly ? true : null,
        channelId: draft.channelId,
        visibleUserIds: _visibleUserIdsOf(draft),
      );
      return null;
    }
    Map<String, dynamic>? poll;
    if (draft.pollOptions != null && draft.pollOptions!.isNotEmpty) {
      poll = {
        'choices': draft.pollOptions,
        'multiple': draft.pollMultiple,
        if (draft.pollExpiresIn != null)
          'expiredAfter': draft.pollExpiresIn! * 1000,
      };
    }
    final note = await client.createNote(
      text: draft.content ?? '',
      visibility: misskeyVisibilityFromScope(draft.scope),
      replyId: draft.inReplyToId,
      renoteId: draft.quoteId,
      fileIds: draft.mediaIds.isNotEmpty ? draft.mediaIds : null,
      cw: draft.spoilerText,
      localOnly: draft.localOnly ? true : null,
      channelId: draft.channelId,
      visibleUserIds: _visibleUserIdsOf(draft),
      poll: poll,
      extraHeaders: draft.skipMulukhiya ? {'X-Mulukhiya': 'capsicum'} : null,
    );
    return note.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  @override
  Future<List<ScheduledPost>> getScheduledPosts() async {
    return client.getScheduledNotes();
  }

  @override
  Future<void> cancelScheduledPost(String id) async {
    await client.deleteNoteDraft(id);
  }

  @override
  Future<void> rescheduleScheduledPost(String id, DateTime scheduledAt) =>
      updateScheduledNote(id: id, scheduledAt: scheduledAt);

  /// 予約投稿の本文か時刻を変える (#1212)。[text] が null なら本文は変えない。
  ///
  /// ⚠⚠ **`client.updateScheduledNote` を画面から直に呼ばない。**投票つきの
  /// 予約投稿は、投票を送り直さないと期限が消える（上流の挙動）。ここで
  /// いまの下書きを引いて投票を添える。⚠ **引くのに失敗した回は更新しない**
  /// （例外をそのまま返す）—— 投票の有無が分からないまま送ると、期限を消す側に
  /// 倒れる。一覧に見つからなかった回は投票なしで送り、サーバーの判定に任せる。
  Future<void> updateScheduledNote({
    required String id,
    String? text,
    required DateTime scheduledAt,
  }) async {
    final draft = (await client.getScheduledNotesRaw())
        .where((d) => d['id'] == id)
        .firstOrNull;
    await client.updateScheduledNote(
      draftId: id,
      text: text,
      scheduledAt: scheduledAt,
      poll: draft == null ? null : misskeyDraftPollParams(draft),
    );
  }

  // DraftSupport (#174)

  @override
  Future<void> saveDraft(PostDraft draft) async {
    // 予約投稿と同じ notes/drafts に載るが、scheduledAt を渡さないので素の
    // 下書きになる。visibility / メディア / リプライ等は postStatus と同じ
    // マッピングを流用する。
    await client.createNoteDraft(
      text: draft.content ?? '',
      visibility: misskeyVisibilityFromScope(draft.scope),
      replyId: draft.inReplyToId,
      renoteId: draft.quoteId,
      fileIds: draft.mediaIds.isNotEmpty ? draft.mediaIds : null,
      cw: draft.spoilerText,
      localOnly: draft.localOnly ? true : null,
      channelId: draft.channelId,
      visibleUserIds: _visibleUserIdsOf(draft),
    );
  }

  @override
  Future<List<Draft>> getDrafts() async {
    final raw = await client.getNoteDrafts();
    final drafts = <Draft>[];
    for (final json in raw) {
      try {
        final attachments =
            (json['files'] as List?)
                ?.map(
                  (f) => MisskeyDriveFile.fromJson(
                    f as Map<String, dynamic>,
                  ).toCapsicum(),
                )
                .toList() ??
            const <Attachment>[];
        // リプライ/引用の文脈は `notes/drafts/list` の埋め込み（reply / renote、
        // pack detail:true）から復元する。追加リクエスト不要 (#833)。元投稿が
        // 削除済み等で埋め込みが無ければ null（本文だけ復元）。
        final replyJson = json['reply'] as Map<String, dynamic>?;
        final renoteJson = json['renote'] as Map<String, dynamic>?;
        final reply = replyJson != null
            ? MisskeyNote.fromJson(
                replyJson,
              ).toCapsicum(host, adminRoleIds: _adminRoleIds)
            : null;
        final renote = renoteJson != null
            ? MisskeyNote.fromJson(
                renoteJson,
              ).toCapsicum(host, adminRoleIds: _adminRoleIds)
            : null;
        final channelJson = json['channel'] as Map<String, dynamic>?;
        drafts.add(
          Draft(
            id: json['id'] as String,
            content: json['text'] as String?,
            spoilerText: json['cw'] as String?,
            scope:
                misskeyVisibilityRosetta[json['visibility']] ??
                PostScope.public,
            attachments: attachments,
            createdAt: DateTime.parse(json['createdAt'] as String),
            reply: reply,
            renote: renote,
            channelId: json['channelId'] as String?,
            channelName: channelJson?['name'] as String?,
            // 連合なしも読み戻す (#1440)。
            localOnly: json['localOnly'] == true,
            // 指名の宛先も読み戻す (#1165)。
            visibleUserIds: [
              for (final id in json['visibleUserIds'] as List<dynamic>? ?? [])
                if (id is String) id,
            ],
          ),
        );
      } catch (e) {
        // 1 件の壊れた draft でリスト全体を error state に落とさず、当該 draft
        // のみ skip する（#839）。下書きは自作なので稀だが、下書き画面全体が
        // 使えなくなるのを防ぐ。
        // ⚠ 生の `$e` を出さない (#1035-B3)。下書き本文が Linux のログ /
        // logcat / Console.app に落ちる。`_safeConvert` (#1027-A5) と同じ形。
        developer.log(
          'skipping malformed draft: ${describeConversionFailure(e)}',
          name: 'capsicum',
        );
      }
    }
    return drafts;
  }

  @override
  Future<void> deleteDraft(String id) async {
    await client.deleteNoteDraft(id);
  }

  @override
  Future<void> deletePost(String id) async {
    await client.deleteNote(id);
  }

  @override
  Future<TimelineResponse> getTimeline(
    TimelineType type, {
    TimelineQuery? query,
  }) async {
    final notes = switch (type) {
      TimelineType.home => await client.getTimeline(
        sinceId: query?.sinceId,
        untilId: query?.maxId,
        limit: query?.limit,
      ),
      TimelineType.local => await client.getLocalTimeline(
        sinceId: query?.sinceId,
        untilId: query?.maxId,
        limit: query?.limit,
      ),
      TimelineType.social => await client.getHybridTimeline(
        sinceId: query?.sinceId,
        untilId: query?.maxId,
        limit: query?.limit,
      ),
      TimelineType.federated => await client.getGlobalTimeline(
        sinceId: query?.sinceId,
        untilId: query?.maxId,
        limit: query?.limit,
      ),
      _ => throw UnimplementedError('Timeline type $type not supported'),
    };
    final converted = _safeConvert(
      notes,
      (n) => n.toCapsicum(host, adminRoleIds: _adminRoleIds),
      (n) => n.id,
      toRaw: (n) => n.toJson(),
    );
    final posts = converted.results.map(_applyWordFilter).toList();
    return TimelineResponse(
      posts: posts,
      rawCount: converted.rawCount,
      rawLastId: converted.rawLastId,
      skippedPosts: converted.skipped,
      rawJson: converted.raws,
    );
  }

  @override
  List<Post> decodeCachedPosts(List<Map<String, dynamic>> raw) {
    // 壊れた要素は捨てる。キャッシュは先出しの表示でしかなく、直後に REST の
    // 結果で置き換わるため、1 件でも読めれば得になる (#890)。ワードフィルタは
    // 取得時と同じく通す（設定が変わっていれば直後の REST 結果で正される）。
    return _safeConvert(
      raw,
      (json) => MisskeyNote.fromJson(
        json,
      ).toCapsicum(host, adminRoleIds: _adminRoleIds),
      (json) => '${json['id']}',
    ).results.map(_applyWordFilter).toList();
  }

  /// ワードミュートを適用する。
  ///
  /// ⚠⚠ **`Post` を手で組み直さない (#1117-B)。**以前はここで `Post(...)` を
  /// 全フィールド書き写していたため、**quote / quoteState / poll / card /
  /// channel / localOnly / language / url / reactionAcceptance などを軒並み
  /// 捨てていた**。warn が掛かった自分の投稿を「削除して再編集」すると、
  /// 「ローカルのみ」やチャンネル・投票・引用が落ちる形で表に出ていた。
  /// **判定結果だけを [Post.copyWith] で載せる。**
  ///
  /// ⚠⚠ **自分の投稿はワードミュートの対象外**（Misskey 本家と同じ）。
  /// `check-word-mute.ts` は backend / frontend の両方で
  /// `if (me && note.userId === me.id) return false` を先頭に持つ。per-server の
  /// workaround ではなく**上流の仕様に合わせる**話。⚠ 自分の投稿が隠れると
  /// 「投稿したのに無い」に見えるうえ、再編集の入口にも辿れない。
  ///
  /// ⚠ [_myUser] は [getMyself] が埋める。まだ null のあいだ（起動直後の
  /// キャッシュ復元など）は従来どおり判定する —— 隠す側に倒しておき、直後の
  /// REST 結果で正される。
  /// ⚠⚠ **ブースト / 引用の中身も見る (#1117 レビュー)。**以前は `post` 本体の
  /// `content` + `spoilerText` しか見ておらず、**純 Renote は `content` が null
  /// なので即 return していた** —— ミュート語を含む投稿が Renote されると全文が
  /// そのまま出る、という抜けがあった（拡散経路が丸ごと素通り）。
  ///
  /// 本家も同じ形で、`use-note.ts` が **note 本体 → `reply` → `renote`** の順に
  /// `checkWordMute` を 3 回呼ぶ。ここでは capsicum のモデルに合わせて
  /// `reblog`（renote）と `quote` を対象に足す。
  ///
  /// ⚠ **自分除外はノートごとに掛ける**（本家と同じ）。自分の投稿を他人が
  /// Renote した場合、外側は他人でも中身は自分なので、中身は判定から外れる。
  Post _applyWordFilter(Post post) {
    if (_mutedWords.isEmpty && _hardMutedWords.isEmpty) return post;
    final myId = _myUser?.id;
    if (myId != null && post.author.id == myId) return post;

    final targets = <Post>[post, ?post.reblog, ?post.quote];
    var matchedHard = false;
    var matchedSoft = false;
    for (final target in targets) {
      if (myId != null && target.author.id == myId) continue;
      final text = '${target.content ?? ''} ${target.spoilerText ?? ''}';
      if (text.trim().isEmpty) continue;
      if (_matchesMuteWords(text, _hardMutedWords)) {
        matchedHard = true;
        break;
      }
      if (_matchesMuteWords(text, _mutedWords)) matchedSoft = true;
    }

    // Misskey に適用先の概念は無いので「全画面」（contexts: null）で載せる (#1289)。
    // ⚠ 題は設定画面の段の名前と揃える（#1293）。hide を warn に弱める画面
    // （詳細など）では「ハードワードミュート」の題で畳む。
    if (matchedHard) {
      return post.copyWith(
        filterMatches: const [
          FilterMatch(
            action: FilterAction.hide,
            title: 'ハードワードミュート',
            wordMute: true,
          ),
        ],
      );
    }
    if (matchedSoft) {
      return post.copyWith(
        filterMatches: const [
          FilterMatch(
            action: FilterAction.warn,
            title: 'ワードミュート',
            wordMute: true,
          ),
        ],
      );
    }
    return post;
  }

  /// 本家の `check-word-mute.ts` に倣う（#1288）。
  ///
  /// - **`String` の要素は正規表現**（`/pattern/flags`）。⚠ フラグを効かせ、
  ///   **小文字化していない本文**に当てる —— 以前は全文を小文字化してから
  ///   `caseSensitive: false` で当てていたので、`i` の無い正規表現も大文字小文字を
  ///   区別しなかった。
  /// - **`List<String>` の要素はキーワードの AND**。空のキーワードは捨てる（本家と
  ///   同じ。捨てないと `['']` が全投稿に当たる）。⚠ 配列の中の `/…/` は正規表現に
  ///   しない（本家も素の文字列として比べる）。
  /// - ⚠ **キーワードは大文字小文字を区別する**（本家と同じ・#1290 で揃えた・
  ///   2026-10-15 pooza 判断）。以前の capsicum は区別しなかったので、管理 UI を
  ///   付けると「Web で効かない語が capsicum では効く」差が見えるようになっていた。
  ///   ⚠ 既存の利用者には「いままで伏せていた投稿が出る」変化
  static bool _matchesMuteWords(String text, List<Object> muteWords) {
    for (final filter in muteWords) {
      if (filter is String) {
        final regex = _compileMuteRegex(filter);
        if (regex != null && regex.hasMatch(text)) return true;
        continue;
      }
      if (filter is! List<String>) continue;
      final keywords = filter.where((word) => word.isNotEmpty).toList();
      if (keywords.isEmpty) continue;
      if (keywords.every(text.contains)) {
        return true;
      }
    }
    return false;
  }

  static final Map<String, RegExp?> _muteRegexCache = {};

  /// `/pattern/flags` を Dart の `RegExp` にする。形が崩れている・知らないフラグ・
  /// コンパイルできない、のいずれも null（その行は当たらない扱い・本家と同じ）。
  ///
  /// JS のフラグのうち `g` / `y` / `d` は 1 回の判定に影響しないので読み捨てる。
  ///
  /// ⚠ 読めなかったことはログに残す（キャッシュがあるので 1 パターン 1 回）。
  /// 利用者には、ワードミュートの画面がその行を知らせる (#1293)。⚠ 中身（語句）は
  /// 出さない。
  ///
  /// ⚠ 判定はメインの isolate で回る。病的なパターン（壊滅的なバックトラック）は
  /// UI を止めうるが、サーバーの RE2 で受け付けた形しか来ない前提で置いていない。
  static RegExp? _compileMuteRegex(String filter) =>
      _muteRegexCache.putIfAbsent(filter, () {
        final parts = RegExp(r'^/(.+)/(.*)$', dotAll: true).firstMatch(filter);
        if (parts == null) return _unreadableMuteRegex('shape');
        final flags = parts.group(2)!;
        if (flags.split('').any((flag) => !'gimsuyvd'.contains(flag))) {
          return _unreadableMuteRegex('flags');
        }
        try {
          return RegExp(
            parts.group(1)!,
            caseSensitive: !flags.contains('i'),
            multiLine: flags.contains('m'),
            dotAll: flags.contains('s'),
            unicode: flags.contains('u') || flags.contains('v'),
          );
        } on FormatException {
          return _unreadableMuteRegex('compile');
        }
      });

  static RegExp? _unreadableMuteRegex(String reason) {
    developer.log(
      'word mute regex is not usable in Dart ($reason); skipped',
      name: 'capsicum',
    );
    return null;
  }

  @override
  Future<Post> getPostById(String id) async {
    final note = await client.getNote(id);
    return note.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  @override
  Future<List<Post>> getThread(String postId) async {
    final target = await client.getNote(postId);
    final children = await client.getNoteChildren(noteId: postId, limit: 100);

    // Walk up the reply chain to get ancestors.
    final ancestors = <Post>[];
    var currentNote = target;
    while (currentNote.replyId != null) {
      final parent = await client.getNote(currentNote.replyId!);
      ancestors.insert(0, parent.toCapsicum(host, adminRoleIds: _adminRoleIds));
      currentNote = parent;
    }

    return [
      ...ancestors,
      target.toCapsicum(host, adminRoleIds: _adminRoleIds),
      ...children.map((n) => n.toCapsicum(host, adminRoleIds: _adminRoleIds)),
    ];
  }

  @override
  Future<Post> repeatPost(String id, {PostScope? visibility}) async {
    final note = await client.renote(
      id,
      visibility: visibility != null
          ? misskeyVisibilityRosetta.entries
                .firstWhere((e) => e.value == visibility)
                .key
          : null,
    );
    return note.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  @override
  Future<Post> repeatPostToChannel(
    String postId, {
    required String channelId,
  }) async {
    final note = await client.renote(postId, channelId: channelId);
    return note.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  @override
  Future<void> unrepeatPost(Post post) async {
    // ⚠⚠ Misskey のリノートの取り消しは、リノートのノート自体の削除。元の投稿を
    // 渡されると**元の投稿が消える**ので、リノートのノート以外は断る (#1430)。
    if (post.reblog == null) {
      throw ArgumentError('unrepeatPost requires a renote');
    }
    await client.deleteNote(post.id);
  }

  @override
  Future<Instance> getInstance() async {
    final data = await client.getMeta();

    // 設立日 = 最古のローカルユーザーの作成日 (#804)。付加情報なので失敗しても
    // getInstance 本体は壊さない。
    DateTime? foundedAt;
    try {
      foundedAt = await client.getOldestLocalUserCreatedAt();
    } catch (_) {
      foundedAt = null;
    }
    final rulesRaw = data['serverRules'] as List<dynamic>? ?? [];
    final rules = rulesRaw
        .map((r) {
          if (r is Map<String, dynamic>) return r['text'] as String? ?? '';
          if (r is String) return r;
          return '';
        })
        .where((t) => t.isNotEmpty)
        .toList();

    // Misskey は MIME によらず単一値（bytes）。image/video/audio すべてに
    // 同じ値を入れて呼び出し側を統一する。
    final maxFileSize = (data['maxFileSize'] as num?)?.toInt();

    return Instance(
      name: data['name'] as String? ?? host,
      description: data['description'] as String?,
      iconUrl: data['iconUrl'] as String?,
      version: data['version'] as String?,
      themeColor: data['themeColor'] as String?,
      contactEmail: data['maintainerEmail'] as String?,
      contactUrl: data['impressumUrl'] as String?,
      rules: rules,
      privacyPolicyUrl: data['privacyPolicyUrl'] as String?,
      statusUrl: data['statusUrl'] as String?,
      foundedAt: foundedAt,
      imageSizeLimit: maxFileSize,
      videoSizeLimit: maxFileSize,
      audioSizeLimit: maxFileSize,
    );
  }

  @override
  Future<Attachment> uploadAttachment(AttachmentDraft draft) async {
    final file = await client.createDriveFile(
      draft.filePath,
      comment: draft.description,
      mimeType: draft.mimeType,
      isSensitive: draft.sensitive ? true : null,
      folderId: draft.folderId,
    );
    return Attachment(
      id: file['id'] as String,
      type: _driveFileType(file['type'] as String?),
      url: file['url'] as String,
      previewUrl: file['thumbnailUrl'] as String?,
      description: file['comment'] as String?,
    );
  }

  static AttachmentType _driveFileType(String? mimeType) {
    if (mimeType == null) return AttachmentType.unknown;
    if (mimeType.startsWith('image/')) return AttachmentType.image;
    if (mimeType.startsWith('video/')) return AttachmentType.video;
    if (mimeType.startsWith('audio/')) return AttachmentType.audio;
    return AttachmentType.unknown;
  }

  // MediaUpdateSupport

  /// ⚠ **Misskey では投稿済みの添付もドライブファイルそのもの。**Mastodon の
  /// ように投稿の更新 API を経由しないので、`postId` を使うことが無く、
  /// [updateDriveFileDescription] と**本体が完全に同じ**になる。
  ///
  /// ⚠ **同じ本体を 2 つ持たない (#1035-E3)。**「空文字は消す」の分岐（#1005）を
  /// 2 箇所に置いていたため、#1005 の再発点が 2 つあった。実装は
  /// [updateDriveFileDescription] 側に 1 本だけ持ち、こちらは委譲する。
  @override
  Future<void> updateAttachmentDescription(
    String mediaId,
    String description, {
    required String postId,
  }) => updateDriveFileDescription(mediaId, description);

  // LoginSupport

  @override
  Future<LoginResult> startLogin(
    ApplicationInfo application, {
    // ⚠ **MiAuth に `force_login` 相当は無いので無視する** (#1109)。承認画面は
    // セッションがあってもアカウントの確認を挟むので、Mastodon の
    // 「黙って既存アカウントで承認される」形にならない。
    bool forceLogin = true,
  }) async {
    try {
      final session = const Uuid().v4();
      final authUrl = Uri.https(host, '/miauth/$session', {
        'name': application.name,
        'permission': _permissions.join(','),
        'callback': application.redirectUri.toString(),
      });
      return LoginNeedsOAuth(
        authorizationUrl: authUrl,
        extra: {'session': session},
      );
    } catch (e, s) {
      return LoginFailure(e, s);
    }
  }

  /// #276 MiAuth ポーリングの間隔と最大試行回数。ユーザー承認とサーバー反映の
  /// 間のレース窓 (数百 ms〜1 秒程度) と、一過性の通信エラー (Sentry
  /// CAPSICUM-39: connectionError) を吸収する。既定 8 回 × 400ms ≒ 3 秒弱。
  /// テストからゼロ遅延に差し替えられるよう可変フィールドにしている。
  Duration miauthPollDelay = const Duration(milliseconds: 400);
  int miauthPollMaxAttempts = 8;

  @override
  Future<LoginResult> completeLogin(
    Uri callbackUri,
    Map<String, String> extra,
  ) async {
    try {
      final session = extra['session']!;
      final response = await _pollCheckSession(session);
      client.setAccessToken(response.token);

      return LoginSuccess(
        userSecret: UserSecret(accessToken: response.token),
        user: response.user.toCapsicum(host, adminRoleIds: _adminRoleIds),
      );
    } catch (e, s) {
      return LoginFailure(e, s);
    }
  }

  /// MiAuth の `/check` を短時間ポーリングする (#276)。承認反映のレースで
  /// 返る未承認応答 ([MisskeyMiAuthPending]) と、一過性の通信エラー
  /// (connectionError / 各種 timeout) のみ再試行する。恒久的なエラー
  /// (4xx 等の badResponse) は即座に投げ直して無駄な待ちを避ける。従来は
  /// 単発チェックだったため、承認直後に叩くと「ログインに失敗しました」と
  /// 出て手動で数回やり直す必要があった。
  ///
  /// 注意 (one-shot): `/check` はトークンを初回成功時のみ返し、以降は
  /// `{ok:false}` になる。よって**成功したら即 return** し、成功後に再度
  /// `/check` を呼んではならない（呼ぶと pending 扱いになりトークンを失う）。
  /// また Misskey は「拒否」も `{ok:false}` で返すため、拒否時は本ループが
  /// 枯渇（既定 8 回 ≒ 3 秒）してから失敗する（client 側で短絡不可）。
  Future<MisskeyCheckSessionResponse> _pollCheckSession(String session) async {
    var attempt = 0;
    while (true) {
      attempt++;
      try {
        return await client.checkSession(session);
      } on MisskeyMiAuthPending {
        if (attempt >= miauthPollMaxAttempts) rethrow;
      } on DioException catch (e) {
        if (!_isTransientDioError(e) || attempt >= miauthPollMaxAttempts) {
          rethrow;
        }
      }
      await Future<void>.delayed(miauthPollDelay);
    }
  }

  static bool _isTransientDioError(DioException e) =>
      e.type == DioExceptionType.connectionError ||
      e.type == DioExceptionType.connectionTimeout ||
      e.type == DioExceptionType.receiveTimeout ||
      e.type == DioExceptionType.sendTimeout;

  // PinSupport

  @override
  Future<Post> pinPost(String id) async {
    await client.pinNote(id);
    final note = await client.getNote(id);
    return note.toCapsicum(host, pinned: true, adminRoleIds: _adminRoleIds);
  }

  @override
  Future<Post> unpinPost(String id) async {
    await client.unpinNote(id);
    final note = await client.getNote(id);
    return note.toCapsicum(host, pinned: false, adminRoleIds: _adminRoleIds);
  }

  // BookmarkSupport (Misskey の「お気に入り」= Mastodon のブックマーク相当)

  @override
  Future<Post> bookmarkPost(String id) async {
    try {
      await client.favoriteNote(id);
    } on DioException catch (e) {
      // 既にお気に入り済み (ALREADY_FAVORITED) は冪等に成功扱いとする。
      // Misskey はタイムラインにお気に入り状態を返さず事前判定できないため、
      // 長押しメニューからの二重実行で 400 が出るのを握りつぶす (#565)。
      // それ以外の 400 (rate limit 等) は通常どおり surface させる。
      //
      // 注意: mulukhiya 経由のサーバーでは Ginseng::HTTP が上流の 400 を
      // `{error: "Bad response 400"}` にフラット化して code を捨てるため、
      // この判定は一致せず素通りする。その経路は mulukhiya 側で冪等化する
      // (mulukhiya #4380)。本判定は vanilla Misskey 直結時のみ効く。
      if (!_isAlreadyFavorited(e)) rethrow;
    }
    return _noteWithFavoriteState(id, fallback: true);
  }

  /// Misskey の note はお気に入り状態を持たないため、`toCapsicum` だけでは
  /// `bookmarked` が常に false になり、タッチ操作行のトグルが「解除」に到達
  /// できない (#902)。notes/state を照会して `bookmarked` を補完する。
  ///
  /// 照会に失敗したときは [fallback]（＝いま完了した操作の結果）を使う。素の変換に
  /// 落とすと `bookmarked` が常に false になり、**お気に入り登録が成功しているのに
  /// タッチ操作行が「登録」のまま**になって、この issue で直したはずの双方向トグルが
  /// notes/state の一時的な失敗で崩れる。
  Future<Post> _noteWithFavoriteState(
    String id, {
    required bool fallback,
  }) async {
    final note = await client.getNote(id);
    final post = note.toCapsicum(host, adminRoleIds: _adminRoleIds);
    try {
      final favorited = await client.isNoteFavorited(id);
      return post.copyWith(bookmarked: favorited);
    } on DioException {
      return post.copyWith(bookmarked: fallback);
    }
  }

  bool _isAlreadyFavorited(DioException e) {
    if (e.response?.statusCode != 400) return false;
    final data = e.response?.data;
    if (data is Map) {
      final error = data['error'];
      if (error is Map && error['code'] == 'ALREADY_FAVORITED') {
        return true;
      }
    }
    return false;
  }

  @override
  Future<Post> unbookmarkPost(String id) async {
    await client.unfavoriteNote(id);
    return _noteWithFavoriteState(id, fallback: false);
  }

  // ThreadMuteSupport (#1208)

  @override
  Future<Post> muteThread(String postId) async {
    try {
      await client.muteThread(postId);
    } on DioException catch (e) {
      // 既にミュート中なら成功と同じに倒す。状態は投稿に載っておらず、押す前に
      // 引いた値が古いことがある（別の端末でミュートした等）。
      if (!_hasErrorCode(e, 'ALREADY_MUTING')) rethrow;
    }
    return _noteWithThreadMuted(postId, true);
  }

  @override
  Future<Post> unmuteThread(String postId) async {
    await client.unmuteThread(postId);
    return _noteWithThreadMuted(postId, false);
  }

  @override
  Future<bool> isThreadMuted(String postId) => client.isThreadMuted(postId);

  /// Note は状態を持たないので、いま終えた操作の結果を載せて返す。
  ///
  /// ⚠ お気に入りの状態も引き直す。返した投稿は TL の行を置き換えるので、
  /// 素の変換のまま返すと `bookmarked` が false へ戻る（#902 と同じ筋）。
  Future<Post> _noteWithThreadMuted(String id, bool muted) async {
    final post = await _noteWithFavoriteState(id, fallback: false);
    return post.copyWith(threadMuted: muted);
  }

  bool _hasErrorCode(DioException e, String code) {
    final data = e.response?.data;
    if (data is! Map) return false;
    final error = data['error'];
    return error is Map && error['code'] == code;
  }

  @override
  Future<List<Post>> getBookmarks({TimelineQuery? query}) async {
    final notes = await client.getFavorites(
      untilId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
    );
    return _safeConvert(
      notes,
      (n) => n.toCapsicum(host, adminRoleIds: _adminRoleIds),
      (n) => n.id,
    ).results;
  }

  // AchievementSupport

  @override
  Future<List<Achievement>> getAchievements(String userId) async {
    final items = await client.getUserAchievements(userId);
    return items
        .map(
          (e) => Achievement(
            name: e['name'] as String,
            unlockedAt: DateTime.fromMillisecondsSinceEpoch(
              e['unlockedAt'] as int,
            ),
          ),
        )
        .toList();
  }

  // AnnouncementSupport

  @override
  Future<List<Announcement>> getAnnouncements() async {
    final announcements = await client.getAnnouncements();
    return announcements.map((a) => a.toCapsicum()).toList();
  }

  @override
  Future<void> dismissAnnouncement(String id) => client.readAnnouncement(id);

  // FollowSupport

  @override
  Future<UserRelationship> getRelationship(String userId) async {
    final r = await client.getUserRelation(userId);
    return UserRelationship(
      following: r['isFollowing'] as bool? ?? false,
      requested: r['hasPendingFollowRequestFromYou'] as bool? ?? false,
      followedBy: r['isFollowed'] as bool? ?? false,
      muting: r['isMuted'] as bool? ?? false,
      blocking: r['isBlocking'] as bool? ?? false,
      showingReposts: !(r['isRenoteMuted'] as bool? ?? false),
      showingReplies: misskeyFollowWithReplies(r),
    );
  }

  // FollowRepliesSupport (#1211)

  @override
  Future<void> setShowReplies(String userId, {required bool show}) =>
      client.updateFollowing(userId, withReplies: show);

  // RepostMuteSupport (#1245)

  @override
  bool get repostMuteRequiresFollow => false;

  @override
  Future<void> setShowReposts(String userId, {required bool show}) async {
    try {
      await (show ? client.unmuteRenotes(userId) : client.muteRenotes(userId));
    } on DioException catch (e) {
      // 既にその状態なら成功と同じに倒す（会話のミュートと同じ扱い）。押す前に
      // 引いた関係が古いことがある（別の端末で切り替えた等）。失敗にすると、
      // メニューの文面が古いまま残り、押すたびに失敗し続ける。
      if (!_hasErrorCode(e, show ? 'NOT_MUTING' : 'ALREADY_MUTING')) rethrow;
    }
  }

  @override
  Future<void> followUser(String id) => client.followUser(id);

  @override
  Future<void> unfollowUser(String id) => client.unfollowUser(id);

  /// ⚠ `following/delete` はフォロー中でないと断るので、別の口 (#1400)。
  @override
  Future<void> cancelFollowRequest(String id) => client.cancelFollowRequest(id);

  @override
  Future<void> muteUser(String id, {Duration? duration}) {
    final expiresAt = duration != null && duration.inMilliseconds > 0
        ? DateTime.now().add(duration).millisecondsSinceEpoch
        : null;
    return client.muteUser(id, expiresAt: expiresAt);
  }

  @override
  Future<void> unmuteUser(String id) => client.unmuteUser(id);

  @override
  Future<void> blockUser(String id) => client.blockUser(id);

  @override
  Future<void> unblockUser(String id) => client.unblockUser(id);

  @override
  Future<({List<User> users, String? nextCursor})> getFollowers(
    String userId, {
    TimelineQuery? query,
  }) async {
    final items = await client.getUserFollowers(
      userId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    // ⚠ カーソルは関係レコード（following）の id（[_relationList] の doc）。
    return _relationList(items, 'follower');
  }

  // FollowRequestSupport (#1040)

  @override
  Future<({List<User> users, String? nextCursor})> getFollowRequests({
    TimelineQuery? query,
  }) async {
    final items = await client.getFollowRequests(
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return _relationList(items, 'follower');
  }

  @override
  Future<void> authorizeFollowRequest(String userId) =>
      client.acceptFollowRequest(userId);

  @override
  Future<void> rejectFollowRequest(String userId) =>
      client.rejectFollowRequest(userId);

  @override
  Future<({List<User> users, String? nextCursor})> getBlockedUsers({
    TimelineQuery? query,
  }) async {
    final items = await client.getBlockingList(
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return _relationList(items, 'blockee');
  }

  @override
  Future<({List<User> users, String? nextCursor})> getMutedUsers({
    TimelineQuery? query,
  }) async {
    // ⚠ **期限付きミュート（`expiresAt`）は一覧に出していない。**`muteUser` は
    // 期限を送れるので対称にする余地はあるが、User モデルに載せる情報では
    // ないため、必要になった時点で別の見せ方を考える。
    final items = await client.getMutingList(
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return _relationList(items, 'mutee');
  }

  /// Blocking / Muting / Following のような「関係レコード + 相手の User」形式の
  /// 一覧を [User] のリストへ均す (#1039)。
  ///
  /// ⚠⚠ **カーソルは関係レコードの `id`。**`users.last.id`（相手の User id）を
  /// 渡すとページが飛ぶ。サーバーは関係レコードの id でページングしている
  /// （`users/followers.ts` などの `makePaginationQuery(followingsRepository…)`）。
  ///
  /// ⚠ **`getFollowers` / `getFollowing` も以前は User id を返していた**
  /// （2026-03 から・v1.64 のリリース前レビューで発見）。User id はアカウント
  /// 作成時刻、関係レコードの id はフォローした時刻なので、2 ページ目が「最後に
  /// 表示した人のアカウント作成時刻より前のフォロー」から始まり、その間が
  /// 抜けていた。ここへ寄せた。
  ({List<User> users, String? nextCursor}) _relationList(
    List<Map<String, dynamic>> items,
    String userKey,
  ) {
    final users = items
        .map(
          (item) => MisskeyUser.fromJson(
            item[userKey] as Map<String, dynamic>,
          ).toCapsicum(client.host, adminRoleIds: _adminRoleIds),
        )
        .toList();
    return (users: users, nextCursor: items.lastOrNull?['id'] as String?);
  }

  @override
  Future<({List<User> users, String? nextCursor})> getFollowing(
    String userId, {
    TimelineQuery? query,
  }) async {
    final items = await client.getUserFollowing(
      userId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    // ⚠ カーソルは関係レコード（following）の id（[_relationList] の doc）。
    return _relationList(items, 'followee');
  }

  /// [type] を渡すと特定の絵文字でリアクションしたユーザーのみを取得する。
  @override
  Future<({List<User> users, String? nextCursor})> getReactedBy(
    String postId, {
    TimelineQuery? query,
    String? type,
  }) async {
    final reactions = await client.getNoteReactions(
      postId,
      untilId: query?.maxId,
      limit: query?.limit,
      type: type,
    );
    final users = reactions.where((r) => r['user'] is Map<String, dynamic>).map(
      (r) {
        final u = MisskeyUser.fromJson(r['user'] as Map<String, dynamic>);
        return u.toCapsicum(host, adminRoleIds: _adminRoleIds);
      },
    ).toList();
    return (users: users, nextCursor: reactions.lastOrNull?['id'] as String?);
  }

  Future<({List<User> users, String? nextCursor})> getRenotedBy(
    String noteId, {
    TimelineQuery? query,
  }) async {
    final notes = await client.getNoteRenotes(
      noteId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    final users = notes.where((n) => n['user'] is Map<String, dynamic>).map((
      n,
    ) {
      final u = MisskeyUser.fromJson(n['user'] as Map<String, dynamic>);
      return u.toCapsicum(host, adminRoleIds: _adminRoleIds);
    }).toList();
    return (users: users, nextCursor: notes.lastOrNull?['id'] as String?);
  }

  // NotificationSupport

  @override
  Set<NotificationType> get filterableNotificationTypes =>
      misskeyFilterableNotificationTypes;

  /// このサーバーに `i/notifications-grouped` が無いと分かったか (#1048)。
  /// 理由は Mastodon 側の同名フィールドの doc が正本。
  bool _groupingUnsupported = false;

  /// このサーバーが 400 で断った `excludeTypes` の組 (#1236)。同じ組をもう一度
  /// 送らないために覚える。⚠ 組が変われば（利用者が絞り込みを変えれば）
  /// あらためて送る —— 通る組なら、絞り込みはサーバー側に載せたい。
  String? _rejectedExcludeKey;

  @override
  Future<NotificationResponse> getNotifications({
    TimelineQuery? query,
    NotificationQuery? filter,
  }) async {
    final excludeTypes = <String>[
      for (final type in filter?.excludeTypes ?? const <NotificationType>{})
        ...misskeyNotificationWireNames(type),
    ];
    final excludeKey = excludeTypes.join(',');
    var grouped = (filter?.grouped ?? false) && !_groupingUnsupported;
    // このサーバーが断ったことのある除外指定は、最初から送らない（ページごとに
    // 400 を踏み直さない）。
    var sentExclude = excludeKey == _rejectedExcludeKey
        ? const <String>[]
        : excludeTypes;
    List<MisskeyNotification> notifications;
    while (true) {
      try {
        notifications = await client.getNotifications(
          sinceId: query?.sinceId,
          untilId: query?.maxId,
          limit: query?.limit,
          excludeTypes: sentExclude,
          grouped: grouped,
        );
        break;
      } on DioException catch (e) {
        final status = e.response?.statusCode;
        // ⚠⚠ **400 を先に「除外の指定が通らなかった」と読む** (#1236)。
        // `excludeTypes` は enum で検証されるので、その種別を持たない古い
        // Misskey は 400 を返す。以前はこれを「グループ化のエンドポイントが
        // 無い」と読んで [_groupingUnsupported] を立て、同じ `excludeTypes` で
        // 非グループを試してまた 400 になっていた ＝ **通知が出ず、除外を外しても
        // グループ化が戻らない**。除外を外して同じ経路をもう一度試す（絞り込みは
        // 下で手元に倒す）。⚠ 版では分岐しない（対応バージョン方針）。
        //
        // ⚠ **400 なら何でも、とは読まない** (#1251)。別の原因の 400 でこの覚えが
        // 立つと、アダプターの寿命のあいだ絞り込みが手元処理に倒れる（グループ
        // 経路ではグループ化も無効になる）。本文で絞る（[misskeyRejectedExcludeTypes]）。
        if (status == 400 &&
            sentExclude.isNotEmpty &&
            misskeyRejectedExcludeTypes(e.response?.data)) {
          _rejectedExcludeKey = excludeKey;
          sentExclude = const [];
          // ⚠ 記録に残す。どのサーバーで手元の絞り込みに倒れているかが、これが
          // 無いと分からない（`host` はログの文脈で分かるので載せない）。
          developer.log(
            'misskey rejected notification excludeTypes; filtering locally',
            name: 'capsicum',
          );
          continue;
        }
        // ⚠ エンドポイントが無いサーバーでは通知が丸ごと出なくなるので、必ず
        // 非グループへ落とす。⚠ Misskey は未知のエンドポイントに 404 を返す。
        // 401 / 429 等は落とさない（Mastodon 側と同じ理由）。
        if (grouped && (status == 404 || status == 400 || status == 501)) {
          _groupingUnsupported = true;
          grouped = false;
          continue;
        }
        rethrow;
      }
    }
    final converted = _safeConvert(
      notifications,
      (n) => n.toCapsicum(host, adminRoleIds: _adminRoleIds),
      (n) => n.id,
    );
    // サーバーへ除外を送れなかった回は、手元で落とす（外したはずの種別が
    // 並ばないように）。⚠ カーソルと件数（rawLastId / rawCount）は落とす前の
    // ものを使うので、ページングはずれない。
    final excluded = filter?.excludeTypes ?? const <NotificationType>{};
    final results = sentExclude.isEmpty && excluded.isNotEmpty
        ? [
            for (final n in converted.results)
              if (!excluded.contains(n.type)) n,
          ]
        : converted.results;
    return NotificationResponse(
      notifications: results,
      rawCount: converted.rawCount,
      rawLastId: converted.rawLastId,
      skippedPosts: converted.skipped,
      // ⚠⚠ **グループ化したページでは件数で最終ページを判定できない。**
      // `i/notifications-grouped` は `limit` 件の通知を取ってから束ねるので、
      // 「同じノートへの 20 件のリアクション」は limit 20 に対して 1 件で返る。
      // `rawCount >= limit` で切ると**そこで読み止まる**。
      hasMore: grouped ? notifications.isNotEmpty : null,
      filteredLocally: sentExclude.isEmpty && excluded.isNotEmpty,
    );
  }

  @override
  Future<void> clearAllNotifications() => throw UnimplementedError();

  // NotificationReadSupport

  @override
  Future<void> markAllNotificationsRead() =>
      client.markAllNotificationsAsRead();

  // NotificationUnreadCountSupport

  @override
  Future<int> getUnreadNotificationCount() =>
      client.getUnreadNotificationsCount();

  // SearchSupport

  @override
  Future<SearchResults> search(String query) async {
    final uri = Uri.tryParse(query);
    final isUrl = uri?.hasScheme ?? false;

    if (isUrl) {
      // Misskey の ap/show はローカルの `/@username` プロフィール web URL を
      // 解決できない（`getUserFromApId` が `/users/<id>` 形式しか受けず、自
      // ホストだとリモート resolve にも回らず noSuchObject になる・#820）。
      // プロフィール URL は users/show（handle 解決）で先に試し、取れなければ
      // 下の ap/show（`/users/<id>` 形式や投稿 URL 用）へフォールバックする。
      final handle = _profileHandleFromUri(uri!);
      if (handle != null) {
        try {
          final user = await client.showUserByName(
            handle.username,
            handle.host,
          );
          if (user != null) {
            return SearchResults(
              users: [user.toCapsicum(host, adminRoleIds: _adminRoleIds)],
            );
          }
        } catch (_) {
          // fall through to ap/show
        }
      }
      try {
        final data = await client.apShow(query);
        final type = data['type'] as String?;
        if (type == 'Note') {
          final note = MisskeyNote.fromJson(
            data['object'] as Map<String, dynamic>,
          );
          return SearchResults(
            posts: [note.toCapsicum(host, adminRoleIds: _adminRoleIds)],
          );
        } else if (type == 'User') {
          final user = MisskeyUser.fromJson(
            data['object'] as Map<String, dynamic>,
          );
          return SearchResults(
            users: [user.toCapsicum(host, adminRoleIds: _adminRoleIds)],
          );
        }
      } catch (_) {
        // resolve failed — return empty results.
      }
      return const SearchResults();
    }

    // ⚠ **3 本を並列で投げる (#1041)。**逐次 await していたので、本文検索を
    // 足すとレイテンシが素直に 1.5 倍になる。
    final results = await Future.wait([
      client.searchNotes(query, limit: 20),
      client.searchUsers(query, limit: 20),
      client.searchHashtags(query, limit: 20),
    ]);
    // ⚠ **`null` は「0 件」ではなく「このサーバーでは本文検索が提供されて
    // いない」。**呼び出し側で見せ方を変えるので潰さない。
    final notes = results[0] as List<MisskeyNote>?;
    final users = results[1] as List<MisskeyUser>;
    final hashtags = results[2] as List<String>;

    final seen = <String>{};
    return SearchResults(
      // ⚠ **`_safeConvert` を通す**（リリース前レビューで検出）。ここは
      // Post 変換＝いちばん落ちやすい経路なのに、同ファイルの timeline 系が
      // 全部通しているのにここだけ素の `map` だった。1 件腐ると検索結果が
      // 丸ごと消える。
      posts: notes == null
          ? const []
          : _safeConvert(
              notes,
              (n) => n.toCapsicum(host, adminRoleIds: _adminRoleIds),
              (n) => n.id,
            ).results,
      users: users
          .map((u) => u.toCapsicum(host, adminRoleIds: _adminRoleIds))
          .where((u) => seen.add(u.id))
          .toList(),
      hashtags: hashtags,
      postSearchUnavailable: notes == null,
    );
  }

  /// `/@username` / `/@username@host` 形式のプロフィール web URL から
  /// users/show 用の handle を取り出す (#820)。それ以外（投稿 URL・
  /// `/@user/pages/...`・`/users/<id>` 等）は null を返し ap/show に委ねる。
  ({String username, String? host})? _profileHandleFromUri(Uri uri) {
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    // プロフィールはパスが `@handle` 単一セグメントのときのみ。`/@user/123`
    // (投稿) や `/@user/pages/x` は対象外にする。
    if (segments.length != 1) return null;
    final seg = segments.first;
    if (!seg.startsWith('@')) return null;
    final handle = seg.substring(1);
    final parts = handle.split('@');
    final username = parts.first;
    if (username.isEmpty) return null;
    // `@user@remote` 形式は remote を明示。ホスト無しの `@user` は URL の
    // ホストで判断し、自ホストなら null（ローカル lookup）、他ホストなら
    // そのホストを渡して連合越しに解決する。
    final explicitHost = parts.length > 1 ? parts[1] : null;
    final resolvedHost = explicitHost ?? (uri.host == host ? null : uri.host);
    return (username: username, host: resolvedHost);
  }

  @override
  Future<List<User>> searchUsers(String query, {int? limit}) async {
    // ⚠ `users/search` は「ユーザー名@ホスト」を解さず 0 件を返す (#1344)。
    // Web 版の宛先選択と同じ API へ分けて渡す。自分のサーバーは `.`。
    // ⚠ 分けた先はユーザー名しか見ないので、ユーザー名に使えない字を含むものは
    // 名前や自己紹介の検索として `users/search` に残す。
    final match = RegExp(r'^@?([\w.-]+)@([^@\s]+)$').firstMatch(query.trim());
    final users = match == null
        ? await client.searchUsers(query, limit: limit)
        : await client.searchUsersByUsernameAndHost(
            match.group(1)!,
            match.group(2)!.toLowerCase() == host.toLowerCase()
                ? '.'
                : match.group(2)!,
            limit: limit,
          );
    return users
        .map((u) => u.toCapsicum(host, adminRoleIds: _adminRoleIds))
        .toList();
  }

  @override
  Future<List<String>> searchHashtags(String query, {int? limit}) async {
    return client.searchHashtags(query, limit: limit);
  }

  // ReactionSupport

  @override
  Future<void> addReaction(String postId, String emoji) async {
    await client.createReaction(postId, emoji);
  }

  @override
  Future<void> removeReaction(String postId, String emoji) async {
    await client.deleteReaction(postId);
  }

  // CustomEmojiSupport

  @override
  Future<List<CustomEmoji>> getEmojis() async {
    final emojis = await client.getEmojis();
    return emojis
        .map(
          // ⚠⚠ リアクションの受付条件に効く 3 つ（#1081）は、**false / 空のとき
          // サーバーが値ごと省く**（`EmojiEntityService.packSimple`）。
          // **欠落は「不明」ではなく「制限なし」**として読む。
          (e) => CustomEmoji(
            shortcode: e['name'] as String,
            url: (e['url'] as String?) ?? '',
            category: e['category'] as String?,
            aliases:
                (e['aliases'] as List<dynamic>?)
                    ?.map((a) => a as String)
                    .toList() ??
                const [],
            isSensitive: e['isSensitive'] == true,
            localOnly: e['localOnly'] == true,
            reactionRoleIds:
                (e['roleIdsThatCanBeUsedThisEmojiAsReaction'] as List<dynamic>?)
                    ?.map((r) => r as String)
                    .toList() ??
                const [],
          ),
        )
        .toList();
  }

  @override
  Future<List<String>> getEmojiPalette() async {
    try {
      final data = await client.registryGet('reactions', ['client', 'base']);
      if (data is List) {
        return data.map((e) => e.toString()).toList();
      }
      return const [];
    } catch (_) {
      return const [];
    }
  }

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
    final notes = await client.getUserListTimeline(
      listId,
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return notes
        .map((n) => n.toCapsicum(host, adminRoleIds: _adminRoleIds))
        .map(_applyWordFilter)
        .toList();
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

  /// ⚠ [repliesPolicy] / [exclusive] は Misskey に無い項目なので送らない。
  /// [isPublic] が null なら、変えるものが無いので送らない（空の更新は送らない）。
  @override
  Future<PostList> updateListSettings(
    String id, {
    ListRepliesPolicy? repliesPolicy,
    bool? exclusive,
    bool? isPublic,
  }) async {
    if (isPublic == null) {
      return MisskeyList.fromJson(await client.showList(id)).toCapsicum();
    }
    final list = await client.updateListVisibility(id, isPublic: isPublic);
    return list.toCapsicum();
  }

  @override
  Future<void> deleteList(String id) async {
    await client.deleteList(id);
  }

  @override
  Future<List<User>> getListAccounts(String listId) async {
    final data = await client.showList(listId);
    final userIds =
        (data['userIds'] as List?)?.cast<String>().toSet().toList() ?? [];
    final users = <User>[];
    for (final userId in userIds) {
      final misskeyUser = await client.showUser(userId);
      users.add(misskeyUser.toCapsicum(host, adminRoleIds: _adminRoleIds));
    }
    return users;
  }

  @override
  Future<void> addListAccounts(String listId, List<String> accountIds) async {
    for (final id in accountIds) {
      await client.pushListUser(listId, id);
    }
  }

  @override
  Future<void> removeListAccounts(
    String listId,
    List<String> accountIds,
  ) async {
    for (final id in accountIds) {
      await client.pullListUser(listId, id);
    }
  }

  // HashtagSupport

  @override
  Future<bool> isFollowingHashtag(String hashtag) => throw UnimplementedError();

  @override
  Future<void> followHashtag(String hashtag) => throw UnimplementedError();

  @override
  Future<void> unfollowHashtag(String hashtag) => throw UnimplementedError();

  /// Misskey にハッシュタグのフォローという概念は無い (#1070)。
  ///
  /// ⚠ **`UnimplementedError` を投げない。**呼び出し側は「一覧を出す画面」で、
  /// 例外にすると画面ごと落ちる。**空 = フォローしているタグが無い**として
  /// 素直に扱えるので、そちらへ倒す。
  @override
  Future<({List<String> tags, String? nextCursor})> getFollowedHashtags({
    TimelineQuery? query,
  }) async => (tags: const <String>[], nextCursor: null);

  @override
  Future<List<Post>> getPostsByHashtag(
    HashtagQuery condition, {
    TimelineQuery? query,
  }) async {
    final tagQuery = condition.orOfAnds;
    // 含む側の条件が無い。サーバーは空の `query` を受けない。
    if (tagQuery.isEmpty) return const [];
    // ⚠ 除外（`condition.none`）はサーバーに受け口が無い。呼び出し側が落とす
    // （[HashtagSupport.getPostsByHashtag] の注記）。
    final notes = await client.searchByTag(
      tagQuery,
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return notes
        .map((n) => n.toCapsicum(host, adminRoleIds: _adminRoleIds))
        .map(_applyWordFilter)
        .toList();
  }

  // ChannelSupport

  @override
  Future<List<Channel>> getFollowedChannels() async {
    final channels = <Channel>[];
    String? untilId;
    const pageSize = 100;

    while (true) {
      final data = await client.getFollowedChannels(
        limit: pageSize,
        untilId: untilId,
      );
      channels.addAll(data.map(_channelFromJson));
      if (data.length < pageSize) break;
      untilId = data.last['id'] as String;
    }

    return channels;
  }

  @override
  Future<Channel> getChannel(String channelId) async {
    return _channelFromJson(await client.showChannel(channelId));
  }

  Channel _channelFromJson(Map<String, dynamic> ch) => Channel(
    id: ch['id'] as String,
    name: ch['name'] as String? ?? '',
    description: ch['description'] as String?,
    userId: ch['userId'] as String?,
    usersCount: (ch['usersCount'] as num?)?.toInt(),
    notesCount: (ch['notesCount'] as num?)?.toInt(),
    isFollowing: ch['isFollowing'] == true,
    isFavorited: ch['isFavorited'] == true,
    isMuting: ch['isMuting'] == true,
    isSensitive: ch['isSensitive'] == true,
    allowRenoteToExternal: ch['allowRenoteToExternal'] as bool? ?? true,
  );

  Map<String, dynamic> _channelDraftParams(ChannelDraft draft) => {
    'name': draft.name,
    // ⚠ 空文字ではなく null で消す（Web 版と同じ）。
    'description': draft.description.isEmpty ? null : draft.description,
    'isSensitive': draft.isSensitive,
    'allowRenoteToExternal': draft.allowRenoteToExternal,
  };

  // ChannelManagementSupport

  /// `channels/search` と `owned` の既定は 5 件なので、上限を明示する。
  static const _channelListLimit = 100;

  /// 1 回の表示で追うページの上限。広い語の検索でサーバーを叩き続けない。
  static const _channelListMaxPages = 10;

  /// `untilId` で最後まで（[_channelListMaxPages] まで）読む (#1353)。
  Future<List<Channel>> _pagedChannels(
    String endpoint,
    Map<String, dynamic> params,
  ) async {
    final channels = <Channel>[];
    String? untilId;
    for (var page = 0; page < _channelListMaxPages; page++) {
      final data = await client.listChannels(
        endpoint,
        params: {...params, 'limit': _channelListLimit, 'untilId': ?untilId},
      );
      channels.addAll(data.map(_channelFromJson));
      if (data.length < _channelListLimit) break;
      untilId = data.last['id'] as String;
    }
    return channels;
  }

  @override
  Future<List<Channel>> searchChannels(String query) =>
      _pagedChannels('search', {'query': query});

  @override
  Future<List<Channel>> getFeaturedChannels() async {
    return (await client.listChannels(
      'featured',
    )).map(_channelFromJson).toList();
  }

  @override
  Future<List<Channel>> getFavoriteChannels() async {
    return (await client.listChannels(
      'my-favorites',
    )).map(_channelFromJson).toList();
  }

  @override
  Future<List<Channel>> getOwnedChannels() => _pagedChannels('owned', const {});

  @override
  Future<void> followChannel(String channelId) =>
      client.channelAction('follow', channelId);

  @override
  Future<void> unfollowChannel(String channelId) =>
      client.channelAction('unfollow', channelId);

  @override
  Future<void> favoriteChannel(String channelId) =>
      client.channelAction('favorite', channelId);

  @override
  Future<void> unfavoriteChannel(String channelId) =>
      client.channelAction('unfavorite', channelId);

  @override
  Future<void> muteChannel(String channelId) =>
      client.channelAction('mute/create', channelId);

  @override
  Future<void> unmuteChannel(String channelId) =>
      client.channelAction('mute/delete', channelId);

  @override
  Future<void> createChannel(ChannelDraft draft) =>
      client.createChannel(_channelDraftParams(draft));

  @override
  Future<void> updateChannel(String channelId, ChannelDraft draft) =>
      client.updateChannel(channelId, _channelDraftParams(draft));

  @override
  Future<List<Post>> getChannelTimeline(
    String channelId, {
    TimelineQuery? query,
  }) async {
    final notes = await client.getChannelTimeline(
      channelId,
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return notes
        .map((n) => n.toCapsicum(host, adminRoleIds: _adminRoleIds))
        .map(_applyWordFilter)
        .toList();
  }

  // FlashSupport

  Flash _mapFlash(Map<String, dynamic> f) {
    final user = MisskeyUser.fromJson(f['user'] as Map<String, dynamic>);
    final createdAt = DateTime.parse(
      f['createdAt'] as String? ?? '1970-01-01T00:00:00Z',
    );
    return Flash(
      id: f['id'] as String,
      title: f['title'] as String? ?? '',
      summary: f['summary'] as String?,
      // 一覧系でも script は返るが、欠けていても一覧表示は成立させたいので
      // 空文字に倒す。実行前に呼び出し側が空でないことを確認する (#830)。
      script: f['script'] as String? ?? '',
      author: user.toCapsicum(host, adminRoleIds: _adminRoleIds),
      createdAt: createdAt,
      updatedAt: f['updatedAt'] == null
          ? createdAt
          : DateTime.parse(f['updatedAt'] as String),
      visibility: f['visibility'] as String? ?? 'public',
      likedCount: f['likedCount'] as int? ?? 0,
      isLiked: f['isLiked'] as bool? ?? false,
    );
  }

  /// Play の一覧の 1 ページの件数。⚠ 各経路の既定は 10 件（検索は 5 件）なので、
  /// 上限を明示する。
  static const _flashListLimit = 100;

  /// 1 回の表示で追うページの上限。広い語の検索でサーバーを叩き続けない。
  static const _flashListMaxPages = 10;

  /// `untilId` で最後まで（[_flashListMaxPages] まで）読む (#1361)。
  ///
  /// [cursorOf] は続きの起点。⚠ いいねの一覧は Flash の ID ではなく、いいねの
  /// エントリの ID が起点になる（#1360）。[flashOf] が null を返す行（壊れた
  /// エントリ）は読み飛ばすが、起点には数える。
  Future<List<Flash>> _pagedFlashes(
    Future<List<Map<String, dynamic>>> Function(String? untilId) fetch, {
    String? Function(Map<String, dynamic> row)? cursorOf,
    Map<String, dynamic>? Function(Map<String, dynamic> row)? flashOf,
  }) async {
    final flashes = <Flash>[];
    String? untilId;
    for (var page = 0; page < _flashListMaxPages; page++) {
      final data = await fetch(untilId);
      for (final row in data) {
        final flash = flashOf == null ? row : flashOf(row);
        if (flash != null) flashes.add(_mapFlash(flash));
      }
      if (data.length < _flashListLimit) break;
      untilId = (cursorOf ?? (row) => row['id'] as String?)(data.last);
      if (untilId == null) break;
    }
    return flashes;
  }

  @override
  Future<List<Flash>> getFeaturedFlashes() async {
    // ⚠ featured のページングは offset + limit で untilId を受けない。1 回で
    // 取れる上限まで。
    final data = await client.getFeaturedFlashes(limit: _flashListLimit);
    return data.map(_mapFlash).toList();
  }

  @override
  Future<Flash> getFlashById(String flashId) async {
    return _mapFlash(await client.getFlashById(flashId));
  }

  @override
  Future<List<Flash>> getMyFlashes() => _pagedFlashes(
    (untilId) => client.getMyFlashes(untilId: untilId, limit: _flashListLimit),
  );

  @override
  Future<List<Flash>> searchFlashes(String text) => _pagedFlashes(
    (untilId) =>
        client.searchFlashes(text, untilId: untilId, limit: _flashListLimit),
  );

  @override
  Future<void> deleteFlash(String flashId) => client.deleteFlash(flashId);

  /// ⚠ `/api/flash/my-likes` は `{id, flash}` の配列を返す。`id` はいいねの
  /// エントリの ID で、続きの起点に渡すのはこちら（Flash の ID ではない）。
  @override
  Future<List<Flash>> getLikedFlashes() => _pagedFlashes(
    (untilId) =>
        client.getMyFlashLikes(untilId: untilId, limit: _flashListLimit),
    cursorOf: (row) => row['id'] as String?,
    flashOf: (row) =>
        row['id'] is String ? row['flash'] as Map<String, dynamic>? : null,
  );

  @override
  Future<void> likeFlash(String flashId) => client.likeFlash(flashId);

  @override
  Future<void> unlikeFlash(String flashId) => client.unlikeFlash(flashId);

  // GallerySupport

  GalleryPost _mapGalleryPost(Map<String, dynamic> g) {
    final user = MisskeyUser.fromJson(g['user'] as Map<String, dynamic>);
    final files = (g['files'] as List? ?? [])
        .map((f) => MisskeyDriveFile.fromJson(f as Map<String, dynamic>))
        .map((f) => f.toCapsicum())
        .toList();
    return GalleryPost(
      id: g['id'] as String,
      title: g['title'] as String? ?? '',
      description: g['description'] as String?,
      author: user.toCapsicum(host, adminRoleIds: _adminRoleIds),
      files: files,
      createdAt: DateTime.parse(
        g['createdAt'] as String? ?? '1970-01-01T00:00:00Z',
      ),
      isSensitive: g['isSensitive'] as bool? ?? false,
      likedCount: g['likedCount'] as int? ?? 0,
      // ⚠ 認証付きで引いたときだけ返る (#1053)。無ければ null のまま。
      isLiked: g['isLiked'] as bool?,
    );
  }

  @override
  Future<List<GalleryPost>> getGalleryPosts({TimelineQuery? query}) async {
    final data = await client.getGalleryFeatured(
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return data.map(_mapGalleryPost).toList();
  }

  @override
  Future<List<GalleryPost>> getRecentGalleryPosts({
    TimelineQuery? query,
  }) async {
    final data = await client.getRecentGalleryPosts(
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return data.map(_mapGalleryPost).toList();
  }

  @override
  Future<void> likeGalleryPost(String postId) => client.likeGalleryPost(postId);

  @override
  Future<void> unlikeGalleryPost(String postId) =>
      client.unlikeGalleryPost(postId);

  @override
  Future<List<GalleryPost>> getUserGalleryPosts(
    String userId, {
    TimelineQuery? query,
  }) async {
    final data = await client.getUserGalleryPosts(
      userId,
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return data.map(_mapGalleryPost).toList();
  }

  @override
  Future<GalleryPost> getGalleryPostById(String postId) async =>
      _mapGalleryPost(await client.showGalleryPost(postId));

  // PagesSupport (#186)

  Page _mapPage(Map<String, dynamic> p) {
    final user = MisskeyUser.fromJson(p['user'] as Map<String, dynamic>);
    final eyeCatching = p['eyeCatchingImage'] as Map<String, dynamic>?;
    final eyeCatchingAttachment = eyeCatching == null
        ? null
        : MisskeyDriveFile.fromJson(eyeCatching).toCapsicum();
    // pages/show のレスポンスに含まれる attachedFiles を fileId→Attachment
    // で索引化する。ブロックレンダラが image ブロックの fileId で引く。
    // users/pages では空のことがあるが、ページ詳細表示 (getPageById /
    // getPageByName) で必要十分。
    final attachedFiles = <String, Attachment>{};
    for (final raw in (p['attachedFiles'] as List? ?? const [])) {
      if (raw is! Map<String, dynamic>) continue;
      final file = MisskeyDriveFile.fromJson(raw).toCapsicum();
      attachedFiles[file.id] = file;
    }
    return Page(
      id: p['id'] as String,
      name: p['name'] as String? ?? '',
      title: p['title'] as String? ?? '',
      summary: p['summary'] as String?,
      content: ((p['content'] as List?) ?? const [])
          .cast<Map<String, dynamic>>(),
      author: user.toCapsicum(host, adminRoleIds: _adminRoleIds),
      createdAt: DateTime.parse(
        p['createdAt'] as String? ?? '1970-01-01T00:00:00Z',
      ),
      updatedAt: DateTime.parse(
        p['updatedAt'] as String? ??
            p['createdAt'] as String? ??
            '1970-01-01T00:00:00Z',
      ),
      eyeCatchingImage: eyeCatchingAttachment,
      attachedFiles: attachedFiles,
      likedCount: p['likedCount'] as int? ?? 0,
      isLiked: p['isLiked'] as bool? ?? false,
    );
  }

  @override
  Future<List<Page>> getUserPages(String userId, {TimelineQuery? query}) async {
    final data = await client.getUserPages(
      userId,
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return data.map(_mapPage).toList();
  }

  @override
  Future<List<Page>> getMyPages({TimelineQuery? query}) async {
    final data = await client.getMyPages(
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return data.map(_mapPage).toList();
  }

  @override
  Future<Page> getPageById(String pageId) async {
    final data = await client.getPageById(pageId);
    return _mapPage(data);
  }

  @override
  Future<Page> getPageByName({
    required String username,
    required String name,
  }) async {
    final data = await client.getPageByName(username: username, name: name);
    return _mapPage(data);
  }

  @override
  Future<List<Page>> getFeaturedPages({TimelineQuery? query}) async {
    final data = await client.getFeaturedPages(limit: query?.limit);
    return data.map(_mapPage).toList();
  }

  @override
  Future<List<LikedPageEntry>> getLikedPages({TimelineQuery? query}) async {
    final data = await client.getMyPageLikes(
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    // /api/i/page-likes は {id, page} の配列を返す。`id` はライクエントリ
    // 自体の ID で、pagination cursor として渡すべきはこちら (#631)。
    final entries = <LikedPageEntry>[];
    for (final e in data) {
      final likeId = e['id'] as String?;
      final pageMap = e['page'] as Map<String, dynamic>?;
      if (likeId == null || pageMap == null) continue;
      entries.add((likeId: likeId, page: _mapPage(pageMap)));
    }
    return entries;
  }

  @override
  Future<void> likePage(String pageId) => client.likePage(pageId);

  @override
  Future<void> unlikePage(String pageId) => client.unlikePage(pageId);

  // DriveSupport

  @override
  Future<List<Attachment>> getDriveFiles({
    String? folderId,
    TimelineQuery? query,
  }) async {
    final files = await client.getDriveFiles(
      folderId: folderId,
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return files.map((f) => f.toCapsicum()).toList();
  }

  @override
  Future<List<DriveFolder>> getDriveFolders({
    String? folderId,
    TimelineQuery? query,
  }) async {
    final data = await client.getDriveFolders(
      folderId: folderId,
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return data
        .map(
          (f) => DriveFolder(
            id: f['id'] as String,
            name: f['name'] as String? ?? '',
            parentId: f['parentId'] as String?,
          ),
        )
        .toList();
  }

  @override
  Future<Attachment?> getDriveFile(String fileId) async {
    final file = await client.showDriveFile(fileId);
    return file?.toCapsicum();
  }

  @override
  Future<void> deleteDriveFile(String fileId) async {
    await client.deleteDriveFile(fileId);
  }

  @override
  Future<void> renameDriveFile(String fileId, String newName) async {
    await client.updateDriveFile(fileId, name: newName);
  }

  /// ⚠ **空文字は「消す」経路へ分ける (#1005 と同じ理由)。**
  /// [MisskeyClient.updateDriveFile] は null をキーごと省略するので、空文字を
  /// そのまま渡すと body が `{fileId}` だけになり **500** になる。
  @override
  Future<void> updateDriveFileDescription(
    String fileId,
    String description,
  ) async {
    if (description.isEmpty) {
      await client.clearDriveFileComment(fileId);
      return;
    }
    await client.updateDriveFile(fileId, comment: description);
  }

  @override
  Future<void> moveDriveFile(String fileId, String? folderId) async {
    // Misskey API ではキー省略=変更なし、明示的 null=ルートへ移動。
    // updateDriveFile は null-aware で省略するため、直接 POST する。
    await client.dio.post(
      '/api/drive/files/update',
      data: client.createBody({'fileId': fileId, 'folderId': folderId}),
    );
  }

  @override
  Future<DriveFolder> createDriveFolder(String name, {String? parentId}) async {
    final data = await client.createDriveFolder(name, parentId: parentId);
    return DriveFolder(
      id: data['id'] as String,
      name: data['name'] as String? ?? '',
      parentId: data['parentId'] as String?,
    );
  }

  @override
  Future<void> deleteDriveFolder(String folderId) async {
    await client.deleteDriveFolder(folderId);
  }

  @override
  Future<void> renameDriveFolder(String folderId, String newName) async {
    await client.updateDriveFolder(folderId, name: newName);
  }

  @override
  Future<void> moveDriveFolder(String folderId, String? parentId) async {
    // Misskey API はキー省略=変更なし、明示的 null=ルートへ移動。
    // updateDriveFolder は null-aware で省略するため、直接 POST する。
    //
    // 単階層前提: caller (drive_manager_screen._promptMoveFolder) は現在
    // 開いているフォルダの直下の子だけを候補に出し、folderId 自身と祖先は
    // 候補から除外しているため、ここで循環防止のサーバーチェック (Misskey
    // は子孫を parentId に渡すと 400/422) を踏まないことを前提にしている。
    // 将来 candidate に親フォルダや遠縁を含めるなら、Misskey の error
    // ハンドリング (DioException response) を caller 側で吸収すること。
    await client.dio.post(
      '/api/drive/folders/update',
      data: client.createBody({'folderId': folderId, 'parentId': parentId}),
    );
  }

  // AntennaSupport

  @override
  Future<List<Antenna>> getAntennas() async {
    final data = await client.getAntennas();
    return data.map(misskeyAntennaFromJson).toList();
  }

  // AntennaManagementSupport

  @override
  Future<void> createAntenna(AntennaDraft draft) =>
      _antennaWrite(() => client.createAntenna(misskeyAntennaParams(draft)));

  @override
  Future<void> updateAntenna(String antennaId, AntennaDraft draft) =>
      _antennaWrite(
        () => client.updateAntenna(antennaId, misskeyAntennaParams(draft)),
      );

  @override
  Future<void> deleteAntenna(String antennaId) async {
    try {
      await client.deleteAntenna(antennaId);
    } on DioException catch (e) {
      // 一覧を取ったあとに Web などで消されていた。消すという目的は果たして
      // いるので成功として扱う（失敗を出して Sentry へ送らない）。
      if (!_hasErrorCode(e, 'NO_SUCH_ANTENNA')) rethrow;
    }
  }

  /// ⚠ ロールの上限（`TOO_MANY_ANTENNAS`）は [AntennaLimitReached] に写す。画面が
  /// バックエンドのエラーコードに依らないため（デコの #1361 と同じ）。
  ///
  /// 既に消えたアンテナ（`NO_SUCH_ANTENNA`・更新のみ）とリスト
  /// （`NO_SUCH_USER_LIST`）も型に写す (#1372)。写さないと画面は一般的な失敗と
  /// して Sentry へ送っていた。
  Future<void> _antennaWrite(Future<void> Function() write) async {
    try {
      await write();
    } on DioException catch (e) {
      if (_hasErrorCode(e, 'TOO_MANY_ANTENNAS')) {
        throw const AntennaLimitReached();
      }
      if (_hasErrorCode(e, 'NO_SUCH_ANTENNA')) {
        throw const AntennaNotFound();
      }
      if (_hasErrorCode(e, 'NO_SUCH_USER_LIST')) {
        throw const AntennaUserListNotFound();
      }
      rethrow;
    }
  }

  @override
  Future<List<Post>> getAntennaNotes(
    String antennaId, {
    TimelineQuery? query,
  }) async {
    final notes = await client.getAntennaNotes(
      antennaId,
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return notes
        .map((n) => n.toCapsicum(host, adminRoleIds: _adminRoleIds))
        .map(_applyWordFilter)
        .toList();
  }

  // ClipSupport

  @override
  Future<List<NoteClip>> getClips() async {
    final data = await client.getClips();
    return data.map(misskeyClipFromJson).toList();
  }

  // ClipManagementSupport

  @override
  Future<NoteClip> createClip(ClipDraft draft) => _clipWrite(
    () async =>
        misskeyClipFromJson(await client.createClip(misskeyClipParams(draft))),
  );

  @override
  Future<void> updateClip(String clipId, ClipDraft draft) =>
      _clipWrite(() => client.updateClip(clipId, misskeyClipParams(draft)));

  @override
  Future<void> deleteClip(String clipId) async {
    try {
      await client.deleteClip(clipId);
    } on DioException catch (e) {
      // 一覧を取ったあとに Web などで消されていた。消すという目的は果たして
      // いるので成功として扱う（アンテナと同じ）。
      if (!_hasErrorCode(e, 'NO_SUCH_CLIP')) rethrow;
    }
  }

  @override
  Future<void> addNoteToClip(String clipId, String noteId) =>
      _clipWrite(() => client.addNoteToClip(clipId, noteId));

  @override
  Future<void> removeNoteFromClip(String clipId, String noteId) =>
      _clipWrite(() => client.removeNoteFromClip(clipId, noteId));

  // ClipFavoriteSupport (#1377)

  @override
  Future<List<NoteClip>> getUserClips(
    String userId, {
    TimelineQuery? query,
  }) async {
    final data = await client.getUserClips(
      userId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return data.map(misskeyClipFromJson).toList();
  }

  @override
  Future<NoteClip> getClip(String clipId) => _clipWrite(
    () async => misskeyClipFromJson(await client.showClip(clipId)),
  );

  @override
  Future<List<NoteClip>> getFavoriteClips() async {
    final data = await client.getFavoriteClips();
    return data.map(misskeyClipFromJson).toList();
  }

  @override
  Future<void> favoriteClip(String clipId) async {
    try {
      await _clipWrite(() => client.favoriteClip(clipId));
    } on DioException catch (e) {
      // 既に入っていた（Web など）。入れるという目的は果たしている。
      if (!_hasErrorCode(e, 'ALREADY_FAVORITED')) rethrow;
    }
  }

  @override
  Future<void> unfavoriteClip(String clipId) async {
    try {
      await _clipWrite(() => client.unfavoriteClip(clipId));
    } on DioException catch (e) {
      // もう外れていた。外すという目的は果たしている。
      if (!_hasErrorCode(e, 'NOT_FAVORITED')) rethrow;
    }
  }

  @override
  Future<Set<String>> getPublicClipIdsContaining(String noteId) async {
    final data = await client.getClipsContainingNote(noteId);
    return {for (final clip in data) ?clip['id'] as String?};
  }

  /// ⚠ サーバーのエラーコードを型に写す (#1050)。画面がバックエンドの
  /// エラーコードに依らないため（アンテナの `_antennaWrite` と同じ）。
  Future<T> _clipWrite<T>(Future<T> Function() write) async {
    try {
      return await write();
    } on DioException catch (e) {
      if (_hasErrorCode(e, 'TOO_MANY_CLIPS')) throw const ClipLimitReached();
      if (_hasErrorCode(e, 'TOO_MANY_CLIP_NOTES')) {
        throw const ClipNoteLimitReached();
      }
      if (_hasErrorCode(e, 'ALREADY_CLIPPED')) throw const AlreadyClipped();
      if (_hasErrorCode(e, 'NO_SUCH_CLIP')) throw const ClipNotFound();
      // 入れる投稿が消えていた / 外す投稿がもう外れていた (#1379)。
      if (_hasErrorCode(e, 'NO_SUCH_NOTE')) throw const ClipNoteNotFound();
      rethrow;
    }
  }

  @override
  Future<List<Post>> getClipNotes(String clipId, {TimelineQuery? query}) async {
    final notes = await client.getClipNotes(
      clipId,
      sinceId: query?.sinceId,
      untilId: query?.maxId,
      limit: query?.limit,
    );
    return notes
        .map((n) => n.toCapsicum(host, adminRoleIds: _adminRoleIds))
        .map(_applyWordFilter)
        .toList();
  }

  // PollSupport

  @override
  Future<void> votePoll(String pollId, List<int> choices) async {
    for (final choice in choices) {
      await client.votePoll(pollId, choice);
    }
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
    // 同じキーの前の購読だけを閉じる。他のキーには触らない (#1089)。
    _streamings.remove(key)?.dispose();
    final token = client.accessToken;
    if (token == null) return const Stream.empty();
    final streaming = MisskeyStreaming(
      host: host,
      accessToken: token,
      adminRoleIds: _adminRoleIds,
      onParseError: onParseError,
      onStreamError: onStreamError,
      onReconnectExhausted: onReconnectExhausted,
      onConnectionState: onConnectionState,
      onDisconnect: onDisconnect,
      channelFactory: timelineChannelFactory,
    );
    _streamings[key] = streaming;
    return streaming.connect(tab).map(_applyWordFilter);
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
    _notificationStreaming = MisskeyNotificationStreaming(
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

  // URL preview

  Future<PreviewCard?> fetchUrlPreview(String url) async {
    try {
      final data = await client.getUrlPreview(url);
      final title = data['title'] as String?;
      final description = data['description'] as String?;
      final imageUrl = data['thumbnail'] as String?;
      if (title == null || title.isEmpty) return null;
      // タイトルのみで thumbnail も description もない場合はプレビュー不可とみなす
      if (imageUrl == null && (description == null || description.isEmpty)) {
        return null;
      }
      return PreviewCard(
        url: url,
        title: title,
        description: description,
        imageUrl: imageUrl,
      );
    } catch (_) {
      return null;
    }
  }

  // ProfileEditSupport

  @override
  Future<int?> getMaxProfileFields() async => null;

  @override
  Future<User> updateProfile({
    String? displayName,
    String? description,
    String? avatarFilePath,
    String? bannerFilePath,
    List<UserField>? fields,
    // Misskey は i/update の avatarId/bannerId を明示 null で消せるが、
    // 現状 client が「省略」と「null 送信」を区別しないため未対応（#736 は
    // Mastodon 4.6 スコープ）。supportsProfileImageRemoval は既定 false。
    bool removeAvatar = false,
    bool removeHeader = false,
    bool? locked,
    bool? discoverable,
    // Misskey にアイコン・ヘッダーの ALT は無い（#1210・受け取って捨てる）。
    String? avatarDescription,
    String? headerDescription,
  }) async {
    String? avatarId;
    String? bannerId;
    if (avatarFilePath != null) {
      final file = await client.createDriveFile(avatarFilePath);
      avatarId = file['id'] as String;
    }
    if (bannerFilePath != null) {
      final file = await client.createDriveFile(bannerFilePath);
      bannerId = file['id'] as String;
    }
    final mappedFields = fields
        ?.where((f) => f.name.isNotEmpty || f.value.isNotEmpty)
        .map((f) => {'name': f.name, 'value': f.value})
        .toList();
    final user = await client.updateI(
      name: displayName != null
          ? (displayName.isEmpty ? '' : displayName)
          : null,
      description: description,
      avatarId: avatarId,
      bannerId: bannerId,
      fields: mappedFields?.isNotEmpty == true ? mappedFields : null,
      isLocked: locked,
      isExplorable: discoverable,
    );
    return user.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  // AvatarDecorationSupport

  @override
  Future<List<AvatarDecorationOption>> getAvatarDecorationOptions() async {
    final data = await client.getAvatarDecorations();
    return data
        .map(
          (d) => AvatarDecorationOption(
            id: d['id'] as String? ?? '',
            name: d['name'] as String? ?? '',
            description: d['description'] as String?,
            url: d['url'] as String? ?? '',
          ),
        )
        .where((d) => d.id.isNotEmpty && d.url.isNotEmpty)
        .toList();
  }

  /// ⚠⚠ **手元の値ではなく、サーバーの今の値から組み立てる。**配列ごと置き換わる
  /// ので、手元が古いと、モロヘイヤのタグセット連動（#24 / #219）が付けたものや
  /// Web で変えたものを消してしまう。
  @override
  Future<User> attachAvatarDecoration(String id) async {
    final (rawMe, limit) = await client.getIWithAvatarDecorationLimit();
    final me = rawMe.toCapsicum(host, adminRoleIds: _adminRoleIds);
    final current = me.avatarDecorations;
    if (current.any((d) => d.id == id)) return me;
    final List<AvatarDecoration> kept;
    if (limit != null && current.length >= limit) {
      // ⚠ 1 つだけのサーバーでは、外してから付ける手間を掛けさせない。
      if (limit != 1) throw AvatarDecorationLimitReached(limit);
      kept = const [];
    } else {
      kept = current;
    }
    final MisskeyUser user;
    try {
      user = await client.updateI(
        avatarDecorations: [
          ...kept.map(_decorationParams),
          {'id': id},
        ],
      );
    } on DioException catch (e) {
      // ⚠ ロールで数を絞られていると `i/update` は `RESTRICTED_BY_ROLE` で断る。
      // 画面がバックエンドのエラーコードに依らないよう、上限に当たったものとして
      // 返す (#1361)。上限が読めなかったときは、今付いている数を上限とみなす。
      if (_hasErrorCode(e, 'RESTRICTED_BY_ROLE')) {
        throw AvatarDecorationLimitReached(limit ?? current.length);
      }
      rethrow;
    }
    final updated = user.toCapsicum(host, adminRoleIds: _adminRoleIds);
    // ⚠ 権限のないものは、エラーにならず黙って落とされる。
    if (!updated.avatarDecorations.any((d) => d.id == id)) {
      // ⚠⚠ 入れ替えのために外したものは、この保存で消えている。調整値ごと
      // 付け直す（付け直さないと、使えないものを選んだだけで今のものを失う）。
      if (kept.length == current.length) {
        throw AvatarDecorationRejected(updated);
      }
      final restored = await client.updateI(
        avatarDecorations: current.map(_decorationParams).toList(),
      );
      throw AvatarDecorationRejected(
        restored.toCapsicum(host, adminRoleIds: _adminRoleIds),
      );
    }
    return updated;
  }

  @override
  Future<User> detachAvatarDecoration(String id) async {
    final (rawMe, limit) = await client.getIWithAvatarDecorationLimit();
    final current = rawMe
        .toCapsicum(host, adminRoleIds: _adminRoleIds)
        .avatarDecorations;
    final kept = current.where((d) => d.id != id).toList();
    final user = await _updateDecorations(
      kept.map(_decorationParams).toList(),
      limit: limit,
      count: kept.length,
    );
    return user.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  /// `i/update` でデコを置き換える。⚠ ロールで上限が下がり、付いている数が上限を
  /// 超えたままだと、調整・外すときも `RESTRICTED_BY_ROLE` で断られる（上流
  /// `i/update.ts` は件数で見る）。付けるとき（[attachAvatarDecoration]）と同じく
  /// [AvatarDecorationLimitReached] に写す (#1379)。上限が読めなかったときは、
  /// 保存しようとした数（[count]）より 1 つ少ない数を上限とみなす。
  Future<MisskeyUser> _updateDecorations(
    List<Map<String, Object>> decorations, {
    required int? limit,
    required int count,
  }) async {
    try {
      return await client.updateI(avatarDecorations: decorations);
    } on DioException catch (e) {
      if (_hasErrorCode(e, 'RESTRICTED_BY_ROLE')) {
        throw AvatarDecorationLimitReached(
          limit ?? (count > 0 ? count - 1 : 0),
        );
      }
      rethrow;
    }
  }

  @override
  Future<int?> getAvatarDecorationLimit() async =>
      (await client.getIWithAvatarDecorationLimit()).$2;

  /// ⚠ 付け外しと同じく、サーバーの今の値から組み立てる（#1359）。
  @override
  Future<User> adjustAvatarDecoration(
    String id, {
    required double angle,
    required bool flipH,
    required double offsetX,
    required double offsetY,
  }) async {
    final (rawMe, limit) = await client.getIWithAvatarDecorationLimit();
    final me = rawMe.toCapsicum(host, adminRoleIds: _adminRoleIds);
    final current = me.avatarDecorations;
    if (!current.any((d) => d.id == id)) return me;
    final user = await _updateDecorations(limit: limit, count: current.length, [
      for (final d in current)
        if (d.id == id)
          _decorationParams(
            AvatarDecoration(
              id: d.id,
              url: d.url,
              angle: angle.clamp(-0.5, 0.5),
              flipH: flipH,
              offsetX: offsetX.clamp(-0.25, 0.25),
              offsetY: offsetY.clamp(-0.25, 0.25),
            ),
          )
        else
          _decorationParams(d),
    ]);
    return user.toCapsicum(host, adminRoleIds: _adminRoleIds);
  }

  /// ⚠ 省略した値は既定に戻るので、今の調整値を必ず添える。
  Map<String, Object> _decorationParams(AvatarDecoration d) => {
    'id': d.id,
    'angle': d.angle,
    'flipH': d.flipH,
    'offsetX': d.offsetX,
    'offsetY': d.offsetY,
  };

  // ReportSupport

  @override
  Future<void> reportPost(
    String postId,
    String authorId, {
    String? comment,
    // ⚠ Misskey は通報者が転送を指定する口を持たない（転送はモデレータが
    // 管理画面から行う）。`reportForwardHost` が null なので画面も出さない。
    bool forward = false,
    // ⚠ 分類の口も無い（#1257）。`supportsReportCategory` が false なので
    // 画面も出さない。
    ReportCategory category = ReportCategory.other,
    List<String> ruleIds = const [],
  }) async {
    await client.reportAbuse(authorId, comment: comment ?? '投稿 $postId に対する通報');
  }

  @override
  Future<void> reportUser(
    String userId, {
    String? comment,
    bool forward = false,
    ReportCategory category = ReportCategory.other,
    List<String> ruleIds = const [],
  }) async {
    // report-abuse はもともとユーザー単位なので、投稿を指さない通報はこちらが
    // 素直な形 (#998)。comment は必須なので、未入力なら理由なしと明示する。
    await client.reportAbuse(userId, comment: comment ?? 'このユーザーに対する通報');
  }

  // TranslationSupport

  @override
  Future<TranslationResult> translatePost(
    String postId, {
    String? targetLang,
  }) async {
    final data = await client.translateNote(
      postId,
      targetLang: targetLang ?? 'ja',
    );
    return TranslationResult(
      content: data['text'] as String? ?? '',
      detectedLanguage: data['sourceLang'] as String?,
    );
  }

  // -- PushSubscriptionSupport --

  @override
  Future<String?> getVapidPublicKey() async {
    try {
      final data = await client.getMeta();
      return data['swPublickey'] as String?;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<Map<String, dynamic>> subscribePush({
    required String endpoint,
    required String p256dh,
    required String auth,
    // ⚠ Misskey には種類で絞る口が無い（[supportsPushAlertFilter] は false）。
    Set<PushAlertCategory> mutedCategories = const {},
  }) async {
    try {
      return await client.subscribePush(
        endpoint: endpoint,
        publickey: p256dh,
        auth: auth,
      );
    } on DioException catch (e) {
      // Misskey upstream は /api/sw/register を `secure: true` で制限しており
      // （GHSA-7pxq-6xx9-xpgm, 2023-12）、サードパーティアプリのアクセストークン
      // では HTTP 400 + `{error: {code: 'ACCESS_DENIED'}}` を返す。再試行しても
      // 成功しない既知の仕様制約。Misskey フォークによっては `/api/sw/register`
      // 自体を削除している場合 (404) や、別形状の 400 を返す場合もあるため、
      // /api/sw/register に対する 400 / 403 / 404 はすべて非対応扱いに寄せる
      // (#365 / #705)。
      if (_isUnsupportedRegistration(e)) {
        throw PushRegistrationNotSupportedException(
          'Misskey upstream blocks third-party Web Push registration '
          '(/api/sw/register requires secure session; see GHSA-7pxq-6xx9-xpgm)',
        );
      }
      rethrow;
    }
  }

  bool _isUnsupportedRegistration(DioException e) {
    // サーバー・バージョンによっては同じ push 登録拒否を 400 / 404 のほか
    // 403 で返すものもある（misskey.io ほか非プリセットの公開サーバーで実測。
    // Sentry CAPSICUM-1T）。特定サーバー分岐ではなくステータスコード一般で
    // graceful 降格し、いずれも「このサーバーは push 非対応」に寄せる (#705)。
    final status = e.response?.statusCode;
    return status == 400 || status == 403 || status == 404;
  }

  @override
  Future<void> unsubscribePush({
    String? endpoint,
    String? p256dh,
    String? auth,
  }) async {
    if (endpoint == null) return;
    // ⚠ 2026.10.0 以降は auth / publickey が必須 (#1201)。鍵が読めなければ
    // null のまま渡す（送らない）—— 従来どおり endpoint だけで試す。
    await client.unsubscribePush(
      endpoint: endpoint,
      publickey: p256dh,
      auth: auth,
    );
  }

  // -- ChatSupport --

  // readonly ロールでも履歴閲覧は試させる方針 (#446)。実際の 403 は UI 側
  // で error builder が処理する。
  @override
  bool get canReadChat => true;

  @override
  bool get canWriteChat => _canWriteChat;

  Future<User> _ensureMyUser() async {
    final cached = _myUser;
    if (cached != null) return cached;
    return getMyself();
  }

  @override
  Future<List<ChatThread>> getChatHistory({TimelineQuery? query}) async {
    final me = await _ensureMyUser();
    // /api/chat/history はサーバー側ページング非対応 (#445)。query.maxId は
    // 無視し、limit のみ通す。
    final entries = await client.getChatHistory(limit: query?.limit);
    return entries
        .map(
          (e) => misskeyChatThreadFromHistoryEntry(
            e,
            host,
            me.id,
            adminRoleIds: _adminRoleIds,
          ),
        )
        .toList();
  }

  @override
  Future<List<ChatMessage>> getUserMessages({
    required String userId,
    TimelineQuery? query,
  }) async {
    final me = await _ensureMyUser();
    // user-timeline は fromUser / toUser オブジェクトを省略するレスポンスを
    // 返すことがあるため、self と counterparty を事前解決して helper に
    // フォールバックとして渡す。
    final counterparty = await getUserById(userId);
    final messages = await client.getChatUserMessages(
      userId: userId,
      untilId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
    );
    return messages
        .map(
          (m) => misskeyChatMessageFromMap(
            m,
            host,
            adminRoleIds: _adminRoleIds,
            selfUser: me,
            counterpartyUser: counterparty,
            // user-timeline は呼び出し時点で既読更新されるため、isRead を
            // 持たない lite スキーマでは既読扱いに倒す (#447)。
            defaultIsRead: true,
          ),
        )
        .toList();
  }

  /// ⚠ 検索の結果は完全な ChatMessage（`fromUser` / `toUser` 込み）で返るので、
  /// 相手のユーザーを先に引かない（ルームの検索では相手が 1 人に決まらない）。
  @override
  Future<List<ChatMessage>> searchChatMessages({
    required String query,
    String? userId,
    String? roomId,
  }) async {
    final me = await _ensureMyUser();
    final messages = await client.searchChatMessages(
      query: query,
      userId: userId,
      roomId: roomId,
    );
    return messages
        .map(
          (m) => misskeyChatMessageFromMap(
            m,
            host,
            adminRoleIds: _adminRoleIds,
            selfUser: me,
            defaultIsRead: true,
          ),
        )
        .toList();
  }

  @override
  Future<ChatMessage> sendUserMessage({
    required String userId,
    String? text,
    String? fileId,
  }) async {
    final me = await _ensureMyUser();
    final counterparty = await getUserById(userId);
    final data = await client.createChatMessageToUser(
      toUserId: userId,
      text: text,
      fileId: fileId,
    );
    return misskeyChatMessageFromMap(
      data,
      host,
      adminRoleIds: _adminRoleIds,
      selfUser: me,
      counterpartyUser: counterparty,
      // create のレスポンス (ChatMessageLiteFor1on1) には `isRead` が無く、
      // 自分が送ったメッセージなので未読扱いにすると自前未読バッジに乗る。
      defaultIsRead: true,
    );
  }

  @override
  Future<void> deleteChatMessage(String messageId) async {
    await client.deleteChatMessage(messageId);
  }

  @override
  Future<void> reactToChatMessage({
    required String messageId,
    required String reaction,
  }) => client.reactToChatMessage(messageId: messageId, reaction: reaction);

  @override
  Future<void> unreactToChatMessage({
    required String messageId,
    required String reaction,
  }) => client.unreactToChatMessage(messageId: messageId, reaction: reaction);

  @override
  Stream<ChatMessage> streamChatMessages({
    void Function(Object error, StackTrace stack)? onParseError,
    void Function(Object error, StackTrace stack)? onStreamError,
    void Function()? onReconnectExhausted,
  }) {
    _chatStreaming?.dispose();
    final token = client.accessToken;
    if (token == null) return const Stream.empty();
    _chatStreaming = MisskeyChatStreaming(
      host: host,
      accessToken: token,
      adminRoleIds: _adminRoleIds,
      selfUser: _myUser,
      onParseError: onParseError,
      onStreamError: onStreamError,
      onReconnectExhausted: onReconnectExhausted,
    );
    return _chatStreaming!.connect();
  }

  @override
  void disposeChatStream() {
    _chatStreaming?.dispose();
    _chatStreaming = null;
  }

  @override
  Future<void> markAllChatRead() async {
    await client.markAllChatRead();
  }

  // -- ChatSupport (rooms, #438) ---------------------------------------------

  @override
  Future<List<ChatThread>> getRoomHistory({TimelineQuery? query}) async {
    final me = await _ensureMyUser();
    // /api/chat/history はサーバー側ページング非対応 (#445)。query.maxId は
    // 無視し、limit のみ通す。room: true でルーム履歴を取得。
    final entries = await client.getChatHistory(
      limit: query?.limit,
      room: true,
    );
    return entries
        .map(
          (e) => misskeyChatThreadFromHistoryEntry(
            e,
            host,
            me.id,
            adminRoleIds: _adminRoleIds,
          ),
        )
        .toList();
  }

  @override
  Future<List<ChatRoom>> getJoiningRooms({TimelineQuery? query}) async {
    // /joining は ChatRoomMembership を返し、room が populate されている。
    // 呼び出し側はルーム本体を欲しているので unwrap する。
    final memberships = await client.getJoiningChatRooms(
      untilId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
    );
    return memberships
        .map(
          (m) => misskeyChatRoomMemberFromMap(
            m,
            host,
            adminRoleIds: _adminRoleIds,
          ),
        )
        .whereType<ChatRoomMember>()
        .map((m) => m.room)
        .whereType<ChatRoom>()
        .toList();
  }

  @override
  Future<List<ChatRoom>> getOwnedRooms({TimelineQuery? query}) async {
    final rooms = await client.getOwnedChatRooms(
      untilId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
    );
    return rooms
        .map(
          (r) => misskeyChatRoomFromMap(r, host, adminRoleIds: _adminRoleIds),
        )
        .whereType<ChatRoom>()
        .toList();
  }

  @override
  Future<ChatRoom> getRoom(String roomId) async {
    final data = await client.getChatRoom(roomId);
    final room = misskeyChatRoomFromMap(
      data,
      host,
      adminRoleIds: _adminRoleIds,
    );
    if (room == null) {
      throw const FormatException(
        'Misskey chat room response missing required fields',
      );
    }
    return room;
  }

  @override
  Future<ChatRoom> createRoom({
    required String name,
    String? description,
  }) async {
    final data = await client.createChatRoom(
      name: name,
      description: description,
    );
    final room = misskeyChatRoomFromMap(
      data,
      host,
      adminRoleIds: _adminRoleIds,
    );
    if (room == null) {
      throw const FormatException(
        'Misskey chat room create response missing required fields',
      );
    }
    return room;
  }

  @override
  Future<ChatRoom> updateRoom({
    required String roomId,
    String? name,
    String? description,
  }) async {
    final data = await client.updateChatRoom(
      roomId: roomId,
      name: name,
      description: description,
    );
    final room = misskeyChatRoomFromMap(
      data,
      host,
      adminRoleIds: _adminRoleIds,
    );
    if (room == null) {
      throw const FormatException(
        'Misskey chat room update response missing required fields',
      );
    }
    return room;
  }

  @override
  Future<void> deleteRoom(String roomId) async {
    await client.deleteChatRoom(roomId);
  }

  @override
  Future<void> joinRoom(String roomId) async {
    await client.joinChatRoom(roomId);
  }

  @override
  Future<void> leaveRoom(String roomId) async {
    await client.leaveChatRoom(roomId);
  }

  @override
  Future<List<ChatRoomMember>> getRoomMembers({
    required String roomId,
    TimelineQuery? query,
  }) async {
    final members = await client.getChatRoomMembers(
      roomId: roomId,
      untilId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
    );
    return members
        .map(
          (m) => misskeyChatRoomMemberFromMap(
            m,
            host,
            adminRoleIds: _adminRoleIds,
          ),
        )
        .whereType<ChatRoomMember>()
        .toList();
  }

  @override
  Future<List<ChatMessage>> getRoomMessages({
    required String roomId,
    TimelineQuery? query,
  }) async {
    final me = await _ensureMyUser();
    final messages = await client.getChatRoomMessages(
      roomId: roomId,
      untilId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
    );
    return messages
        .map(
          (m) => misskeyChatMessageFromMap(
            m,
            host,
            adminRoleIds: _adminRoleIds,
            selfUser: me,
            // room-timeline はサーバー側で既読更新済み (room-timeline.ts
            // readRoomChatMessage)。isRead を持たない lite スキーマ
            // (`ChatMessageLiteForRoom`) なので true に倒す (DM の
            // user-timeline と同方針 #447)。
            defaultIsRead: true,
          ),
        )
        .toList();
  }

  @override
  Future<ChatMessage> sendRoomMessage({
    required String roomId,
    String? text,
    String? fileId,
  }) async {
    final me = await _ensureMyUser();
    final data = await client.createChatMessageToRoom(
      toRoomId: roomId,
      text: text,
      fileId: fileId,
    );
    return misskeyChatMessageFromMap(
      data,
      host,
      adminRoleIds: _adminRoleIds,
      selfUser: me,
      // create のレスポンス (ChatMessageLiteForRoom) には `isRead` が無く、
      // 自分が送ったメッセージなので未読扱いにすると自前未読バッジに乗る。
      defaultIsRead: true,
    );
  }

  @override
  Future<void> setRoomMute({required String roomId, required bool mute}) async {
    await client.setChatRoomMute(roomId: roomId, mute: mute);
  }

  @override
  Future<void> inviteToRoom({
    required String roomId,
    required String userId,
  }) async {
    await client.createChatRoomInvitation(roomId: roomId, userId: userId);
  }

  @override
  Future<void> ignoreInvitation(String roomId) async {
    await client.ignoreChatRoomInvitation(roomId);
  }

  @override
  Future<List<ChatRoomInvitation>> getInvitationInbox({
    TimelineQuery? query,
  }) async {
    final invitations = await client.getChatRoomInvitationInbox(
      untilId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
    );
    return invitations
        .map(
          (i) => misskeyChatRoomInvitationFromMap(
            i,
            host,
            adminRoleIds: _adminRoleIds,
          ),
        )
        .whereType<ChatRoomInvitation>()
        .toList();
  }

  @override
  Future<List<ChatRoomInvitation>> getInvitationOutbox({
    TimelineQuery? query,
  }) async {
    final invitations = await client.getChatRoomInvitationOutbox(
      untilId: query?.maxId,
      sinceId: query?.sinceId,
      limit: query?.limit,
    );
    return invitations
        .map(
          (i) => misskeyChatRoomInvitationFromMap(
            i,
            host,
            adminRoleIds: _adminRoleIds,
          ),
        )
        .whereType<ChatRoomInvitation>()
        .toList();
  }

  @override
  Stream<ChatMessage> streamRoomMessages({
    required String roomId,
    void Function(Object error, StackTrace stack)? onParseError,
    void Function(Object error, StackTrace stack)? onStreamError,
    void Function()? onReconnectExhausted,
  }) {
    _chatRoomStreamings.remove(roomId)?.dispose();
    final token = client.accessToken;
    if (token == null) return const Stream.empty();
    final streaming = MisskeyChatRoomStreaming(
      host: host,
      accessToken: token,
      roomId: roomId,
      adminRoleIds: _adminRoleIds,
      selfUser: _myUser,
      onParseError: onParseError,
      onStreamError: onStreamError,
      onReconnectExhausted: onReconnectExhausted,
    );
    _chatRoomStreamings[roomId] = streaming;
    return streaming.connect();
  }

  @override
  void disposeRoomChatStream({String? roomId}) {
    if (roomId == null) {
      for (final s in _chatRoomStreamings.values) {
        s.dispose();
      }
      _chatRoomStreamings.clear();
      return;
    }
    _chatRoomStreamings.remove(roomId)?.dispose();
  }
}

/// 下書きの指名先を、API へ送る形にする (#1166)。
///
/// - 重複を落とす（サーバーは重複した id を弾く）
/// - 空なら**キーごと送らない**（null）。空の配列を送ると「宛先なし」の指定になる
///
/// ⚠ 投稿・予約投稿・下書き保存の 3 か所が同じ式を持っていた。片方だけ直すと、
/// 同じ下書きが経路によって違う宛先で出る。
List<String>? _visibleUserIdsOf(PostDraft draft) =>
    draft.visibleUserIds.isNotEmpty
    ? draft.visibleUserIds.toSet().toList()
    : null;
