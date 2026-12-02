import 'dart:async';

import 'package:capsicum_backends/capsicum_backends.dart'
    show knownSoftwareName;
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../constants.dart';
import '../../model/account.dart';
import '../../provider/account_manager_provider.dart';
import '../../provider/announcement_provider.dart';
import '../../provider/preferences_provider.dart';
import '../../service/tco_resolver.dart';
import '../../util/emoji_url.dart';
import '../util/announcement_period.dart';
import '../util/fediverse_link.dart';
import '../util/hashtag_actions.dart';
import 'content_parser.dart';
import 'reaction_picker_sheet.dart';

/// お知らせのリアクションの口を持たないソフトウェア（NodeInfo の名前）。
const _noAnnouncementReactions = {'akkoma', 'pleroma'};

class AnnouncementTile extends ConsumerStatefulWidget {
  final Announcement announcement;
  final String? host;
  final VoidCallback? onDismiss;

  const AnnouncementTile({
    super.key,
    required this.announcement,
    this.host,
    this.onDismiss,
    this.reactionAccount,
    this.onToggleReaction,
  });

  /// リアクションを付け外しするアカウント (#1418)。null なら現在のアカウント。
  /// ⚠ アカウントをまたぐ画面（すべてのお知らせ・#1347）では、そのお知らせを
  /// 取ってきたアカウントを渡す（現在のアカウントへ送ると別のサーバーで付く）。
  final Account? reactionAccount;

  /// 付け外しの送り先。null なら現在のアカウントの `announcementProvider`。
  /// [reactionAccount] を渡すときは一緒に渡す。
  final Future<void> Function(String name, {required bool add})?
  onToggleReaction;

  @override
  ConsumerState<AnnouncementTile> createState() => _AnnouncementTileState();
}

class _AnnouncementTileState extends ConsumerState<AnnouncementTile> {
  /// 本文の span。⚠ 組み直しのたびに作り直さない理由は [ContentSpanCache]（#1365）。
  final _contentSpans = ContentSpanCache();

  Announcement get announcement => widget.announcement;

  /// t.co の解決が終わった回数。本文の span の鍵に入れて、解決した URL で
  /// 描き直させる（#1365）。
  int _tcoResolvedCount = 0;

  @override
  void initState() {
    super.initState();
    _resolveTcoUrls();
  }

  void _resolveTcoUrls() {
    TcoResolver.resolveAllIn(announcement.content, () {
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
    final host = widget.host;
    final emojiSize = ref.watch(emojiSizeProvider);
    final animateMfm = ref.watch(mfmAnimationEnabledProvider);
    final isHtml = announcement.isHtml;
    return _contentSpans.resolve(
      [
        content,
        host,
        isHtml,
        baseStyle,
        emojiSize,
        animateMfm,
        _tcoResolvedCount,
      ],
      () => ContentRenderer(
        baseStyle: baseStyle,
        resolveEmoji: (shortcode) {
          if (host != null) return fallbackEmojiUrl(host, shortcode);
          return null;
        },
        resolveUrl: (url) =>
            TcoResolver.isTcoUrl(url) ? TcoResolver.getCached(url) : null,
        onLinkTap: (url) => openFediverseLink(context, ref, url),
        onHashtagTap: (tag) => showHashtagActionMenu(context, tag),
        emojiSize: emojiSize,
        animateMfm: animateMfm,
      ),
      (renderer) =>
          isHtml ? renderer.renderHtml(content) : renderer.renderMfm(content),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final d = announcement.publishedAt;
    final dateStr = '${d.year}/${d.month}/${d.day}';
    final period = announcementPeriodLabel(announcement);
    final baseStyle =
        theme.textTheme.bodyMedium?.copyWith(
          color: announcement.read ? theme.colorScheme.outline : null,
        ) ??
        const TextStyle();

    return Container(
      color: announcement.read
          ? null
          : theme.colorScheme.primaryContainer.withValues(alpha: 0.3),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.campaign,
                  size: 20,
                  color: announcement.read
                      ? theme.colorScheme.outline
                      : theme.colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    dateStr,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.outline,
                    ),
                  ),
                ),
                if (!announcement.read && widget.onDismiss != null)
                  TextButton(
                    onPressed: widget.onDismiss,
                    child: const Text('既読にする'),
                  ),
              ],
            ),
            if (period != null) ...[
              const SizedBox(height: 4),
              Text(
                '掲載期間: $period',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.outline,
                ),
              ),
            ],
            if (announcement.title != null) ...[
              const SizedBox(height: 4),
              Text(
                announcement.title!,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: announcement.read
                      ? FontWeight.normal
                      : FontWeight.bold,
                ),
              ),
            ],
            const SizedBox(height: 4),
            Text.rich(_renderContent(announcement.content, baseStyle)),
            if (announcement.imageUrl != null) ...[
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.network(
                  announcement.imageUrl!,
                  fit: BoxFit.cover,
                  width: double.infinity,
                ),
              ),
            ],
            _buildReactions(context, theme),
          ],
        ),
      ),
    );
  }

  /// お知らせのリアクション行 (#819)。リアクション対応アダプタ（Mastodon）でのみ
  /// 表示する。既存チップはタップで付け外し、末尾の「+」で絵文字ピッカーを開く。
  ///
  /// サーバーがリアクションを無効にしているお知らせ（[Announcement.reactionsAllowed]
  /// が false・#1321）では「+」を出さず、既存チップも押せなくする（付け外しは
  /// 400 になる）。既に付いているリアクションの表示はそのまま残す。
  Widget _buildReactions(BuildContext context, ThemeData theme) {
    final account = widget.reactionAccount ?? ref.watch(currentAccountProvider);
    final adapter = account?.adapter;
    if (account == null || adapter is! AnnouncementReactionSupport) {
      return const SizedBox.shrink();
    }
    // ⚠ Akkoma はお知らせのリアクションの口を持たない（`reactions_allowed` も
    // 返さないので、capsicum では「付けられる」に倒れて押すと失敗していた・
    // #1418）。Mastodon の一種として同じアダプタで動いているので、名前で外す。
    if (_noAnnouncementReactions.contains(
      knownSoftwareName(account.key.host),
    )) {
      return const SizedBox.shrink();
    }
    final allowed = announcement.reactionsAllowed;
    if (!allowed && announcement.reactions.isEmpty) {
      return const SizedBox.shrink();
    }

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Wrap(
        spacing: 4,
        runSpacing: 4,
        children: [
          for (final r in announcement.reactions)
            _AnnouncementReactionChip(
              reaction: r,
              emojiSize: ref.watch(emojiSizeProvider),
              onTap: allowed ? () => _toggle(r.name, add: !r.me) : null,
            ),
          if (allowed)
            _AddReactionButton(onTap: () => _openReactionPicker(context)),
        ],
      ),
    );
  }

  Future<void> _toggle(String name, {required bool add}) async {
    try {
      final toggle = widget.onToggleReaction;
      if (toggle != null) {
        await toggle(name, add: add);
      } else {
        await ref
            .read(announcementProvider.notifier)
            .toggleReaction(announcement.id, name, add: add);
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('リアクションを更新できませんでした')));
      }
    }
  }

  void _openReactionPicker(BuildContext context) {
    unawaited(
      showReactionPickerSheet(
        context: context,
        ref: ref,
        canReact: (adapter) => adapter is AnnouncementReactionSupport,
        account: widget.reactionAccount,
        onSelected: (emoji) {
          // ピッカーはカスタム絵文字を `:shortcode:`、Unicode は素の文字で
          // 返す。Mastodon の reaction API はコロン無し shortcode を要求
          // するため剥がす。
          final name = emoji.startsWith(':') && emoji.endsWith(':')
              ? emoji.substring(1, emoji.length - 1)
              : emoji;
          _toggle(name, add: true);
        },
      ),
    );
  }
}

/// お知らせのリアクションチップ (#819)。カスタム絵文字は [AnnouncementReaction.url]
/// を画像表示し、無ければ素のテキスト（Unicode 絵文字 / 未 reconcile の shortcode）。
class _AnnouncementReactionChip extends StatelessWidget {
  final AnnouncementReaction reaction;

  /// カスタム絵文字サイズ設定を流用する (#852 / #819)。
  final double emojiSize;

  /// null のときは押せない（サーバーがリアクションを無効にしている・#1321）。
  final VoidCallback? onTap;

  const _AnnouncementReactionChip({
    required this.reaction,
    required this.emojiSize,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isMine = reaction.me;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: isMine ? scheme.primaryContainer : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isMine ? scheme.primary : scheme.outlineVariant,
            width: isMine ? 1.5 : 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (reaction.url != null)
              Image.network(
                reaction.url!,
                height: emojiSize,
                fit: BoxFit.contain,
                // 画像を出せなかったときだけ、生テキストへ落として縮める。
                errorBuilder: (_, _, _) => Text(
                  reaction.name,
                  style: TextStyle(
                    fontSize: emojiSize * AppConstants.emojiFallbackTextScale,
                  ),
                ),
              )
            else
              // Unicode 絵文字はここが通常表示。カスタム絵文字の画像
              // （`height: emojiSize`）と揃うよう等倍で描く。
              Text(reaction.name, style: TextStyle(fontSize: emojiSize)),
            const SizedBox(width: 4),
            Text(
              '${reaction.count}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: isMine ? scheme.onPrimaryContainer : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AddReactionButton extends StatelessWidget {
  final VoidCallback onTap;

  const _AddReactionButton({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Icon(
          Icons.add_reaction_outlined,
          size: 18,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
