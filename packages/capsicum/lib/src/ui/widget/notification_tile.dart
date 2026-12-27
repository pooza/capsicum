import 'dart:async';

import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart' hide Notification;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../constants.dart';
import '../../provider/account_manager_provider.dart';
import '../../provider/preferences_provider.dart';
import '../../provider/server_config_provider.dart';
import '../../service/tco_resolver.dart';
import '../../util/emoji_url.dart';
import '../../util/notification_filter.dart';
import '../util/annual_report_link.dart';
import '../util/deck_navigation.dart';
import '../util/fediverse_link.dart';
import '../util/hashtag_actions.dart';
import '../util/launch_url_toast.dart';
import '../util/moderation_notification_text.dart';
import '../util/notification_detail_text.dart';
import '../util/notification_group_text.dart';
import '../util/notification_type_display.dart';
import '../util/post_actions.dart';
import '../util/post_scope_display.dart';
import '../util/provider_scope_carrier.dart';
import '../util/reaction_acceptance.dart';
import '../util/relative_time.dart';
import '../util/visible_timeline.dart';
import 'animated_image_gate.dart';
import 'clip_add_sheet.dart';
import 'content_parser.dart';
import 'cross_account_boost.dart';
import 'emoji_action_sheet.dart';
import 'emoji_text.dart';
import 'filter_notice_row.dart';
import 'post_touch_action_row.dart';
import 'reaction_picker_sheet.dart';
import 'stacked_avatars.dart';
import 'user_avatar.dart';

class NotificationTile extends ConsumerStatefulWidget {
  final Notification notification;
  final String postLabel;
  final String reblogLabel;

  const NotificationTile({
    super.key,
    required this.notification,
    this.postLabel = '投稿',
    this.reblogLabel = 'ブースト',
  });

  @override
  ConsumerState<NotificationTile> createState() => _NotificationTileState();
}

class _NotificationTileState extends ConsumerState<NotificationTile> {
  /// 本文の span。⚠ 組み直しのたびに作り直さない理由は [ContentSpanCache]（#1365）。
  final _contentSpans = ContentSpanCache();

  Notification get notification => widget.notification;

  /// t.co の解決が終わった回数。本文の span の鍵に入れて、解決した URL で
  /// 描き直させる（#1365）。
  int _tcoResolvedCount = 0;

  @override
  void initState() {
    super.initState();
    _resolveTcoUrls();
  }

  void _resolveTcoUrls() {
    TcoResolver.resolveAllIn(notification.post?.content, () {
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _tcoResolvedCount++);
      });
    });
  }

  @override
  void dispose() {
    _contentSpans.dispose();
    super.dispose();
  }

  TextSpan _renderContent(String content, TextStyle baseStyle) {
    final post = notification.post;
    final emojiSize = ref.watch(emojiSizeProvider);
    final animateMfm = ref.watch(mfmAnimationEnabledProvider);
    final isHtml = post?.isHtml ?? false;
    // 絵文字・host・isCat とコールバックが掴む post は投稿から決まるので、投稿
    // （同一性）で代える。
    return _contentSpans.resolve(
      [post, content, baseStyle, emojiSize, animateMfm, _tcoResolvedCount],
      () {
        final allEmojis = {...?post?.emojis, ...?post?.author.emojis};
        final host = post?.author.host;
        return ContentRenderer(
          baseStyle: baseStyle,
          resolveEmoji: (shortcode) {
            final url = allEmojis[shortcode];
            if (url != null) return url;
            if (host != null) return fallbackEmojiUrl(host, shortcode);
            return null;
          },
          resolveUrl: (url) =>
              TcoResolver.isTcoUrl(url) ? TcoResolver.getCached(url) : null,
          onLinkTap: (url) => openFediverseLink(context, ref, url),
          onHashtagTap: (tag) => showHashtagActionMenu(context, tag),
          onEmojiTap: post != null
              ? (shortcode, emojiUrl) =>
                    _showEmojiActionMenu(context, post, shortcode, emojiUrl)
              : null,
          emojiSize: emojiSize,
          animateMfm: animateMfm,
          applyNyaize: post?.author.isCat ?? false,
        );
      },
      (renderer) =>
          isHtml ? renderer.renderHtml(content) : renderer.renderMfm(content),
    );
  }

  /// 書き出したファイルを開く (#1187)。`exportCompleted` 通知は `fileId` しか
  /// 載せてこないので、**開くと決めた時点で** `drive/files/show` を 1 往復する。
  ///
  /// ⚠⚠ **「無い」は普通の結末。**書き出したファイルは期限で消えることがある
  /// ので、見つからなかったことを利用者へ伝えて終わる（黙って何も起きない形に
  /// しない —— タップが効かないのと区別できない）。
  Future<void> _openExportedFile(
    BuildContext context,
    ExportCompletion export,
  ) async {
    final adapter = ref.read(currentAdapterProvider);
    if (adapter is! DriveSupport) return;
    final drive = adapter as DriveSupport;
    final messenger = ScaffoldMessenger.maybeOf(context);
    Attachment? file;
    try {
      file = await drive.getDriveFile(export.fileId);
    } catch (_) {
      file = null;
    }
    final url = file?.url;
    if (url == null) {
      messenger?.showSnackBar(
        const SnackBar(content: Text('書き出したファイルが見つかりませんでした')),
      );
      return;
    }
    // ⚠ **開けなかったことも伝える** (#1251)。`launchUrlSafely` の裸呼び出しは
    // 失敗を黙って捨てるので、タップが効かないのと区別できない。
    if (!context.mounted) return;
    await launchUrlOrToast(context, Uri.parse(url));
  }

  /// 実績一覧を開く (#918)。実績は自分のものしか通知されないので、対象は
  /// 常に現在のアカウント。
  ///
  /// 解決できないときは何もしない（この通知が並んでいる時点でログイン済みな
  /// ので実際には起きないが、`extra` 無しで push すると router 側が落ちる）。
  void _openAchievements(BuildContext context) {
    final user = ref.read(currentAccountProvider)?.user;
    if (user == null) return;
    openAchievements(
      context,
      userId: user.id,
      displayName: user.displayName ?? user.username,
    );
  }

  /// 年間まとめを開く (#1467)。実績と同じく自分宛てなので、対象は現在の
  /// アカウント（デッキのカラムではそのカラムのアカウント）。
  void _openAnnualReport(BuildContext context) {
    final account = ref.read(currentAccountProvider);
    if (account == null) return;
    unawaited(openAnnualReport(context, account));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (icon, label) = _iconAndLabel;
    final content = notification.post?.content;
    // 通知の適用先でフィルターに当たった本文は畳む (#1289)。hide は一覧の側で
    // 落としてあるので、ここに来るのは warn（と、メディアだけの blur）。
    // 開くと詳細画面で「表示する」から読める。
    final filterVerdict = notificationFilterVerdict(notification);
    final contentFiltered =
        filterVerdict != null && filterVerdict.action != FilterAction.blur;
    // 関係の切断・モデレーション警告 (#1084)。post も user も持たないので、
    // 何が起きたかを本文として組み立てて出す。
    final localHost = ref.watch(currentAccountProvider)?.key.host;
    final moderationText = localHost == null
        ? null
        : moderationNotificationText(
            notification,
            localHost: localHost,
            postLabel: widget.postLabel,
          );
    final moderationUri = localHost == null
        ? null
        : moderationNotificationWebUri(notification, localHost: localHost);

    return InkWell(
      onTap: notification.post != null
          ? () => openPost(context, notification.post!)
          // Collections 通知 (#741): post を持たないため、タップで対象コレクション
          // の詳細（#742）を開く。
          : notification.collection != null
          ? () => openCollection(context, notification.collection!.id)
          // お知らせ (#1308): お知らせの画面を開く（既読はそちらで付く）。
          : notification.announcement != null
          ? () => openAnnouncements(context)
          // 実績解除通知 (#918): post を持たないため、タップで実績一覧を開く。
          // ⚠ **`extra` は省略できない。** `/achievements` の builder は
          // `state.extra!` で `userId` を取り出すので、付けずに push すると
          // その場で例外になる（プロフィール画面の導線と同じ形で渡す）。
          : notification.type == NotificationType.achievementEarned
          ? () => _openAchievements(context)
          // チャットルームへの招待 (#1187): post を持たないため、タップで招待
          // 一覧（#626）を開く。⚠ **承諾 / 無視の導線はあちらが持っている**ので、
          // ここで作り直さない。
          : notification.chatInvitation != null
          ? () => context.push('/chat/invitations')
          // 書き出しの完了 (#1187): `fileId` しか無いので、ここで drive を 1 往復
          // してから開く。⚠ **一覧を描くたびには引かない**（通知 1 件につき
          // 1 往復になる）。
          : notification.export != null
          ? () => unawaited(_openExportedFile(context, notification.export!))
          // 年間まとめ (#1467): ドロワーの「Wrapstodon」と同じ処理で開く
          // （作成済みでなければ作成を依頼して待つ）。
          : notification.type == NotificationType.annualReport
          ? () => _openAnnualReport(context)
          // 関係の切断・モデレーション警告 (#1084): 対応する画面が capsicum に
          // 無いので、WebUI の「詳細を確認」と同じページをブラウザで開く。
          : moderationUri != null
          ? () => unawaited(launchUrlOrToast(context, moderationUri))
          : null,
      onLongPress: notification.post != null
          ? () => _showActionMenu(context)
          : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (notification.type == NotificationType.reaction &&
                notification.reaction != null)
              SizedBox(
                width: 20,
                height: 20,
                child: Center(
                  child: _buildReactionEmoji(notification.reaction!),
                ),
              )
            else
              Icon(icon, size: 20, color: theme.colorScheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHeader(context, label),
                  if (content != null && contentFiltered) ...[
                    const SizedBox(height: 4),
                    FilterNoticeRow(verdict: filterVerdict),
                  ] else if (content != null) ...[
                    const SizedBox(height: 4),
                    Text.rich(
                      _renderContent(
                        content,
                        theme.textTheme.bodyMedium ?? const TextStyle(),
                      ),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                  // Collections 通知 (#741): post を持たないため、対象コレクション名を
                  // 表示する。タイル全体のタップで詳細（#742）へ遷移する。
                  if (notification.collection != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      notification.collection!.name,
                      style: theme.textTheme.bodyMedium,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                  // 実績解除通知 (#918): 解除した実績名（見出しのみ・説明文は出さない）を
                  // 表示する。タイル全体のタップで実績一覧へ遷移する。
                  if (notification.type ==
                      NotificationType.achievementEarned) ...[
                    const SizedBox(height: 4),
                    Text(
                      _achievementLabel(notification.achievement),
                      style: theme.textTheme.bodyMedium,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                  // 種別固有の荷物 (#1187)。ロール名 / 書き出した対象 / 失敗した
                  // 予約投稿の本文 / 招待されたルーム名 / 承認時の一言。
                  //
                  // ⚠⚠ **#1177 で種別名は出るようになったが、中身は空のまま
                  // だった。**ここが埋まらないと「ロールが付与されました（どの
                  // ロール？）」「予約投稿に失敗しました（どれ？）」のように、
                  // **読めても行動できない**通知になる。
                  if (notificationDetailText(notification)
                      case final detail?) ...[
                    const SizedBox(height: 4),
                    Text(
                      detail,
                      style: theme.textTheme.bodyMedium,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    // 開ける先があるときだけ、何が起きるかを 1 行で予告する。
                    // ⚠ モデレーション警告 (#1084) の「詳細を確認」と同じ形。
                    if (notification.export != null ||
                        notification.chatInvitation != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        notification.export != null
                            ? 'ファイルを開く（ブラウザで開きます）'
                            : '招待を確認',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.primary,
                        ),
                      ),
                    ],
                  ],
                  // capsicum が名前を知らない種別に、サーバーが用意した文言を
                  // 出す (#1042)。⚠ **HTML なのでタグを落として出す。**リンクは
                  // 捨てる（本文より上に「詳細を確認」の導線を作るほどの頻度で
                  // はなく、`ContentRenderer` は 1 タイルに 1 つしか持てない）。
                  //
                  // ⚠ **これが出るのは非 baseline の未知種別だけ**（実質は
                  // `admin.report` / `admin.sign_up`）。本当に新しい種別では
                  // サーバー側も文言を持っておらず null で来るので、
                  // 「通知」の既定表示が引き続き受け皿になる。
                  if (_fallbackText case final fallback?) ...[
                    const SizedBox(height: 4),
                    Text(
                      fallback,
                      style: theme.textTheme.bodyMedium,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                  if (moderationText != null) ...[
                    const SizedBox(height: 4),
                    Text(moderationText, style: theme.textTheme.bodyMedium),
                    // 管理者が添えた説明文（警告のみ・任意）。
                    if (notification.moderationWarning?.text
                        case final note?) ...[
                      const SizedBox(height: 4),
                      Text(
                        note,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                    if (moderationUri != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        '詳細を確認（ブラウザで開きます）',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.primary,
                        ),
                      ),
                    ],
                  ],
                  if (notification.post != null)
                    PostTouchActionRow(
                      targetPost:
                          notification.post!.reblog ?? notification.post!,
                      outerPost: notification.post!,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showActionMenu(BuildContext context) {
    final post = notification.post;
    if (post == null) return;

    final adapter = ref.read(currentAdapterProvider);
    if (adapter == null) return;

    final targetPost = post.reblog ?? post;
    final messenger = ScaffoldMessenger.of(context);
    final boostLabel = ref.read(reblogLabelProvider);
    final favoriteLabel = ref.read(favouriteLabelProvider);
    final bookmarkLabels = ref.read(bookmarkLabelsProvider);

    showModalBottomSheet(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.reply),
                title: const Text('返信'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  context.push(
                    '/compose',
                    extra: extraWithProviderScope(context, {
                      'replyTo': targetPost,
                    }),
                  );
                },
              ),
              if (targetPost.quotable)
                ListTile(
                  leading: const Icon(Icons.format_quote),
                  title: const Text('引用'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    context.push(
                      '/compose',
                      extra: extraWithProviderScope(context, {
                        'quoteTo': targetPost,
                      }),
                    );
                  },
                ),
              if (adapter is FavoriteSupport)
                ListTile(
                  leading: const Icon(Icons.star_outline),
                  title: Text(favoriteLabel),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _runAction(
                      messenger,
                      () => (adapter as FavoriteSupport).favoritePost(
                        targetPost.id,
                      ),
                      '$favoriteLabelしました',
                    );
                  },
                ),
              if (reactionSupportOf(adapter) != null)
                ListTile(
                  leading: const Icon(Icons.add_reaction_outlined),
                  title: const Text('リアクション'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _showEmojiPicker(context);
                  },
                ),
              if (targetPost.scope == PostScope.public ||
                  targetPost.scope == PostScope.unlisted)
                ListTile(
                  leading: const Icon(Icons.repeat),
                  title: Text(boostLabel),
                  subtitle: boostableScopes(targetPost.scope).isNotEmpty
                      ? Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Wrap(
                            spacing: 8,
                            children: boostableScopes(targetPost.scope).map((
                              scope,
                            ) {
                              final display = postScopeDisplay(scope, adapter);
                              return ActionChip(
                                avatar: Icon(display.icon, size: 16),
                                label: Text(display.label),
                                onPressed: () {
                                  Navigator.pop(sheetContext);
                                  _runAction(
                                    messenger,
                                    () => adapter.repeatPost(
                                      targetPost.id,
                                      visibility: scope,
                                    ),
                                    '$boostLabelしました（${display.label}）',
                                  );
                                },
                              );
                            }).toList(),
                          ),
                        )
                      : null,
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _runAction(
                      messenger,
                      () => adapter.repeatPost(targetPost.id),
                      '$boostLabelしました',
                    );
                  },
                ),
              if ((targetPost.scope == PostScope.public ||
                      targetPost.scope == PostScope.unlisted) &&
                  targetPost.url != null &&
                  hasOtherAccounts(ref))
                ListTile(
                  leading: const Icon(Icons.repeat),
                  title: Text('別アカウントで$boostLabel'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    showCrossAccountBoostPicker(
                      context: context,
                      ref: ref,
                      targetPost: targetPost,
                    );
                  },
                ),
              if (adapter is BookmarkSupport)
                ListTile(
                  leading: const Icon(Icons.bookmark_outline),
                  title: Text(bookmarkLabels.action),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _runAction(
                      messenger,
                      () => (adapter as BookmarkSupport).bookmarkPost(
                        targetPost.id,
                      ),
                      bookmarkLabels.added,
                    );
                  },
                ),
              // クリップ (#1050)。投稿のメニューと揃える。
              if (adapter is ClipManagementSupport)
                ListTile(
                  leading: const Icon(Icons.content_paste),
                  title: const Text('クリップに追加'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    showAddToClipSheet(context, ref, targetPost);
                  },
                ),
              // 会話のミュート (#1208)。⚠ **通知では常に出す** —— 通知が来ている
              // 時点でその会話に関わっており、「荒れたスレッドの通知を止める」の
              // 入口はここが本命。
              if (adapter is ThreadMuteSupport)
                ListTile(
                  leading: Icon(
                    targetPost.threadMuted == true
                        ? Icons.notifications_active_outlined
                        : Icons.notifications_off_outlined,
                  ),
                  title: Text(threadMuteLabel(targetPost)),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _runner(messenger).toggleThreadMute(
                      adapter: adapter as ThreadMuteSupport,
                      post: targetPost,
                      confirmUnmute: () => confirmThreadUnmute(context),
                    );
                  },
                ),
              if (targetPost.url != null)
                ListTile(
                  leading: const Icon(Icons.link),
                  title: const Text('URL をコピー'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    Clipboard.setData(ClipboardData(text: targetPost.url!));
                    messenger.showSnackBar(
                      const SnackBar(content: Text('URL をコピーしました')),
                    );
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 実行と失敗の扱いは [PostActionRunner] に寄せた (#943)。以前は post_tile /
  /// post_touch_action_row にも同名・同構造の写しがあり、片方だけ直して
  /// `phase: post_action` の母数からこの導線が欠ける事故を繰り返していた。
  ///
  /// ⚠ 通知画面はタブの上に push されるので、ハッシュタグ / リストタブを開いた
  /// まま来ることがある。反映先を [readVisibleTimelines] で解決するのは runner
  /// 側に入っている (#887)。
  PostActionRunner _runner(
    ScaffoldMessengerState messenger, {
    VisibleTimelineMutator? timeline,
    String? reblogLabel,
  }) => PostActionRunner(
    ref: ref,
    messenger: messenger,
    timeline: timeline,
    reblogLabel: reblogLabel,
  );

  Future<void> _runAction(
    ScaffoldMessengerState messenger,
    Future<Post> Function() action,
    String successMessage,
  ) => _runner(messenger).run(action, successMessage);

  /// 通知本文中のカスタム絵文字をタップしたときに表示するアクションメニュー (#310)。
  /// post_tile 側と対称な実装。BottomSheet 自体は #396 で共通化。
  void _showEmojiActionMenu(
    BuildContext context,
    Post post,
    String shortcode,
    String emojiUrl,
  ) {
    final account = ref.read(currentAccountProvider);
    final adapter = account?.adapter;
    final targetPost = post.reblog ?? post;
    final messenger = ScaffoldMessenger.of(context);
    // シートを開く前に捕まえる (#990)。post_tile と同じ形。
    final timeline = readVisibleTimelines(ref);

    final reaction = reactionSupportOf(adapter);
    EmojiActionSheet.show(
      context: context,
      shortcode: shortcode,
      emojiUrl: emojiUrl,
      onReact: adapter != null && reaction != null
          ? () => _runReactionAction(
              messenger,
              adapter,
              targetPost.id,
              // 通知タイルからの経路も判定を通す (#1044・Codex P1)。
              () => reaction.addReaction(
                targetPost.id,
                // ⚠ host はシートを開く前に捕まえた `account` から取る
                // （#990 / #1064 と同じ理由・Codex P2）。
                effectiveReaction(
                  ':$shortcode:',
                  targetPost,
                  myHost: account?.key.host,
                ),
              ),
              'リアクションしました',
              timeline: timeline,
            )
          : null,
    );
  }

  void _showEmojiPicker(BuildContext context) {
    final account = ref.read(currentAccountProvider);
    final adapter = account?.adapter;
    final reaction = reactionSupportOf(adapter);
    if (adapter == null || reaction == null) return;

    final post = notification.post;
    if (post == null) return;
    final targetPost = post.reblog ?? post;
    final messenger = ScaffoldMessenger.of(context);
    final BackendAdapter backend = adapter;
    // ⚠ **シートを開く前に捕まえる** (#990)。onSelected はシートを pop した後に
    // 走るので、その間にこのタイルが dispose されていると実行時の解決が投げ、
    // リアクションが送信されないまま無言で消える（post_tile と同じ形）。
    final timeline = readVisibleTimelines(ref);
    // 失敗文言のラベルも同じ窓で dispose されうる (#1027-C2)。渡さないと失敗時に
    // `ref.read` が走り、**失敗の SnackBar ごと落ちる**（post_tile と同じ形）。
    final reblogLabel = ref.read(reblogLabelProvider);

    // 受付条件が ❤️ のみならピッカーを開かず直接送る (#1044・Codex P1)。
    // ⚠ **通知タイルにはこの判定が入っていなかった。**post_tile と
    // post_touch_action_row にだけ入れて、ここを取りこぼしていた。
    if (reactionPickerMode(targetPost, myHost: account?.key.host) ==
        ReactionPickerMode.likeOnly) {
      unawaited(
        _runReactionAction(
          messenger,
          backend,
          targetPost.id,
          () => reaction.addReaction(targetPost.id, kMisskeyReactionFallback),
          'リアクションしました',
          timeline: timeline,
          reblogLabel: reblogLabel,
        ),
      );
      return;
    }

    unawaited(
      showReactionPickerSheet(
        context: context,
        ref: ref,
        // 受付条件で使えない絵文字を無効化する (#1081)。
        target: targetPost,
        onSelected: (emoji) => _runReactionAction(
          messenger,
          backend,
          targetPost.id,
          () => reaction.addReaction(
            targetPost.id,
            effectiveReaction(emoji, targetPost, myHost: account?.key.host),
          ),
          'リアクションしました',
          timeline: timeline,
          reblogLabel: reblogLabel,
        ),
      ),
    );
  }

  Future<void> _runReactionAction(
    ScaffoldMessengerState messenger,
    BackendAdapter adapter,
    String postId,
    Future<void> Function() action,
    String successMessage, {
    String phase = ReactionPhase.add,
    VisibleTimelineMutator? timeline,
    String? reblogLabel,
  }) => _runner(
    messenger,
    timeline: timeline,
    reblogLabel: reblogLabel,
  ).runReaction(adapter, postId, action, successMessage, phase: phase);

  Widget _buildHeader(BuildContext context, String label) {
    final theme = Theme.of(context);
    final user = notification.user;
    final groupCount = notification.groupCount;

    if (user == null) {
      return Row(
        children: [
          Expanded(
            child: Text(
              // 代表を引き当てられなかった束ね（#1048）。ここで
              // `notificationActorSuffix` を使うと「 ほか…」で始まってしまう。
              notificationActorlessLabel(groupCount: groupCount, label: label),
              style: theme.textTheme.bodySmall,
            ),
          ),
          TimestampText(
            notification.createdAt,
            absolute: ref.watch(absoluteTimeProvider),
            style: theme.textTheme.bodySmall,
          ),
        ],
      );
    }

    final displayName = user.displayName ?? user.username;
    // 束ねた通知は代表アカウントを重ねて出す (#1048)。⚠ 1 件のときは従来と
    // 同じ 1 枚（`sampleUsers` は非グループ取得では空なので、ここは `user` から
    // 組む）。
    final samples = notification.sampleUsers.isEmpty
        ? [user]
        : notification.sampleUsers;

    return Row(
      children: [
        if (samples.length > 1)
          StackedAvatars(
            users: samples,
            onTapFirst: () => openProfile(context, samples.first),
          )
        else
          GestureDetector(
            onTap: () => openProfile(context, user),
            child: UserAvatar(user: user, size: 24, borderRadius: 4),
          ),
        const SizedBox(width: 8),
        Expanded(
          child: Row(
            children: [
              Flexible(
                child: EmojiText(
                  displayName,
                  emojis: user.emojis,
                  fallbackHost: user.host,
                  style: theme.textTheme.bodySmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(
                notificationActorSuffix(groupCount: groupCount, label: label),
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        TimestampText(
          notification.createdAt,
          absolute: ref.watch(absoluteTimeProvider),
          style: theme.textTheme.bodySmall,
        ),
      ],
    );
  }

  /// サーバーが用意した代替文言を 1 つの文字列に畳む (#1042)。
  ///
  /// ⚠ 見出し（`title`）と説明（`summary`）は別フィールドだが、通知行に 2 段
  /// 積むと 1 件で画面を占める。改行 1 つで繋いで 3 行で打ち切る。
  String? get _fallbackText {
    final title = notification.fallbackTitle;
    final body = notification.fallbackBody;
    if (title == null && body == null) return null;
    final parts = [
      for (final raw in [title, body])
        if (raw != null && stripHtml(raw).trim().isNotEmpty)
          stripHtml(raw).trim(),
    ];
    return parts.isEmpty ? null : parts.join('\n');
  }

  (IconData, String) get _iconAndLabel {
    final display = notificationTypeDisplay(
      notification.type,
      reblogLabel: widget.reblogLabel,
      postLabel: widget.postLabel,
    );
    return (display.icon, display.label);
  }

  /// 実績キー (`notes1` 等) を実績名（絵文字つき）に解決する (#918)。
  /// カタログに無い未知キーはキーをそのまま出す（新実績で壊れないため）。
  /// キー自体が無ければ汎用の「実績」に倒す。
  String _achievementLabel(String? key) {
    if (key == null) return '実績';
    final meta = achievementCatalog[key];
    if (meta == null) return key;
    return '${meta.emoji} ${meta.label}';
  }

  Widget _buildReactionEmoji(String reaction) {
    final url = _resolveReactionUrl(reaction);
    if (url != null) {
      return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 18, maxWidth: 54),
        // 動く絵文字を設定と電源の状態に合わせて止める (#1427)。
        child: AnimatedImageGate(
          child: Image.network(
            url,
            height: 18,
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) =>
                Text(reaction, style: const TextStyle(fontSize: 14)),
          ),
        ),
      );
    }
    return Text(reaction, style: const TextStyle(fontSize: 16));
  }

  /// Resolve reaction key to an emoji image URL (custom emoji) or null (unicode).
  String? _resolveReactionUrl(String reaction) {
    final isCustom = reaction.startsWith(':') && reaction.endsWith(':');
    if (!isCustom) return null;
    // Akkoma は通知に画像の URL を載せる (#1449)。
    final given = notification.reactionUrl;
    if (given != null && given.isNotEmpty) return given;
    final stripped = reaction.substring(1, reaction.length - 1);
    final nameOnly = stripped.contains('@')
        ? stripped.substring(0, stripped.indexOf('@'))
        : stripped;
    // Check reactionEmojis from the post first.
    final post = notification.post;
    final url =
        post?.reactionEmojis[stripped] ?? post?.reactionEmojis[nameOnly];
    if (url != null) return url;
    // Fallback: construct URL from emoji host.
    final atIndex = stripped.indexOf('@');
    final hostPart = atIndex >= 0 ? stripped.substring(atIndex + 1) : null;
    final isLocal = hostPart == null || hostPart == '.' || hostPart.isEmpty;
    final emojiHost = isLocal
        ? (post?.emojiHost ?? post?.author.host)
        : hostPart;
    if (emojiHost != null) {
      return fallbackEmojiUrl(emojiHost, nameOnly);
    }
    return null;
  }
}
