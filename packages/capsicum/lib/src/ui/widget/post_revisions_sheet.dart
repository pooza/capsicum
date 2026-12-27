import 'dart:async';

import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../provider/account_manager_provider.dart';
import '../../provider/preferences_provider.dart';
import '../../service/sentry_op_failure.dart';
import '../../util/emoji_url.dart';
import '../util/fediverse_link.dart';
import '../util/hashtag_actions.dart';
import '../util/provider_scope_carrier.dart';
import '../util/relative_time.dart';
import 'content_parser.dart';

/// 投稿の更新履歴を開けるか (#1454)。
bool canShowPostRevisions(Object? adapter, Post post) =>
    adapter is EditHistorySupport && post.editedAt != null;

/// [post] の更新履歴のシートを開く (#1454)。
Future<void> showPostRevisions(BuildContext context, WidgetRef ref, Post post) {
  final account = ref.read(currentAccountProvider);
  final adapter = account?.adapter;
  if (adapter is! EditHistorySupport) return Future.value();
  final support = adapter as EditHistorySupport;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => PostRevisionsSheet(
      fallbackHost: post.emojiHost,
      load: () async {
        try {
          return await support.getPostRevisions(post.id);
        } catch (e, st) {
          reportOpFailure(
            tagKey: 'post.op',
            operation: 'revisions',
            error: e,
            stackTrace: st,
            account: account,
          );
          rethrow;
        }
      },
    ),
  );
}

class PostRevisionsSheet extends StatefulWidget {
  const PostRevisionsSheet({super.key, required this.load, this.fallbackHost});

  /// 古い順に返す（[EditHistorySupport.getPostRevisions]）。
  final Future<List<PostRevision>> Function() load;
  final String? fallbackHost;

  @override
  State<PostRevisionsSheet> createState() => _PostRevisionsSheetState();
}

class _PostRevisionsSheetState extends State<PostRevisionsSheet> {
  late Future<List<PostRevision>> _revisions = widget.load();

  @override
  Widget build(BuildContext context) => SafeArea(
    child: DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      maxChildSize: 0.95,
      builder: (context, controller) => FutureBuilder<List<PostRevision>>(
        future: _revisions,
        builder: (context, snapshot) {
          final loading = snapshot.connectionState != ConnectionState.done;
          final revisions = snapshot.data ?? const <PostRevision>[];
          return ListView(
            controller: controller,
            padding: const EdgeInsets.all(16),
            children: [
              Text('更新履歴', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              if (loading)
                const Padding(
                  padding: EdgeInsets.all(32),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (snapshot.hasError) ...[
                const Text('更新履歴を取得できませんでした'),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: () => setState(() {
                      _revisions = widget.load();
                    }),
                    child: const Text('再試行'),
                  ),
                ),
              ] else if (revisions.isEmpty)
                const Text('更新履歴はありません')
              else
                // 新しい順に並べる（開いた人が見たいのは、直前との違い）。
                for (var i = revisions.length - 1; i >= 0; i--) ...[
                  const Divider(),
                  _RevisionView(
                    revision: revisions[i],
                    // ⚠ 1 件だけなら今の内容（以前の版が残っていない）。
                    label: i == revisions.length - 1
                        ? '今の内容'
                        : i == 0
                        ? '最初の投稿'
                        : '$i 回目の更新',
                    fallbackHost: widget.fallbackHost,
                  ),
                  if (revisions.length == 1)
                    const Text('以前の内容は、このサーバーに残っていません。'),
                ],
            ],
          );
        },
      ),
    ),
  );
}

class _RevisionView extends ConsumerStatefulWidget {
  const _RevisionView({
    required this.revision,
    required this.label,
    required this.fallbackHost,
  });

  final PostRevision revision;
  final String label;
  final String? fallbackHost;

  @override
  ConsumerState<_RevisionView> createState() => _RevisionViewState();
}

class _RevisionViewState extends ConsumerState<_RevisionView> {
  final _contentSpans = ContentSpanCache();

  /// ⚠ 本文とは別に持つ（中身が変わると前のレンダラを破棄するので共有しない）。
  final _cwSpans = ContentSpanCache();

  /// 閲覧注意の付いた版は畳んでおく（投稿の側と同じ。実況のネタバレなど）。
  late bool _open = widget.revision.spoilerText == null;

  @override
  void dispose() {
    _contentSpans.dispose();
    _cwSpans.dispose();
    super.dispose();
  }

  TextSpan _render(
    ContentSpanCache cache,
    String text,
    TextStyle style,
    TextSpan Function(ContentRenderer renderer) build,
  ) {
    final emojiSize = ref.watch(emojiSizeProvider);
    final animateMfm = ref.watch(mfmAnimationEnabledProvider);
    return cache.resolve(
      [widget.revision, text, style, emojiSize, animateMfm],
      () => ContentRenderer(
        baseStyle: style,
        resolveEmoji: (shortcode) {
          final host = widget.fallbackHost;
          return widget.revision.emojis[shortcode] ??
              (host == null ? null : fallbackEmojiUrl(host, shortcode));
        },
        onLinkTap: (url) => openFediverseLink(context, ref, url),
        onHashtagTap: (tag) => showHashtagActionMenu(context, tag),
        emojiSize: emojiSize,
        animateMfm: animateMfm,
      ),
      build,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodyMedium ?? const TextStyle();
    final revision = widget.revision;
    final cw = revision.spoilerText;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${widget.label}・${formatAbsoluteTime(revision.createdAt)}',
          style: theme.textTheme.labelLarge?.copyWith(
            color: theme.colorScheme.primary,
          ),
        ),
        const SizedBox(height: 4),
        if (cw != null) ...[
          Text.rich(_render(_cwSpans, cw, style, (r) => r.renderPlain(cw))),
          TextButton(
            onPressed: () => setState(() => _open = !_open),
            child: Text(_open ? '閉じる' : '続きを表示'),
          ),
        ],
        if (_open) ...[
          SelectionArea(
            child: Text.rich(
              _render(
                _contentSpans,
                revision.content,
                style,
                (r) => r.renderHtml(revision.content),
              ),
            ),
          ),
          for (final option in revision.pollOptions) Text('○ $option'),
          // ⚠ 画像は並べず、押して開く。閲覧注意の画像を、ぼかさずに見せない。
          for (final (index, attachment) in revision.attachments.indexed)
            TextButton.icon(
              icon: const Icon(Icons.attachment, size: 18),
              label: Text(
                attachment.description?.isNotEmpty == true
                    ? '添付 ${index + 1}: ${attachment.description}'
                    : '添付 ${index + 1}',
              ),
              onPressed: () => unawaited(
                context.push(
                  '/media',
                  extra: extraWithProviderScope(context, {
                    'attachments': revision.attachments,
                    'initialIndex': index,
                  }),
                ),
              ),
            ),
        ],
        const SizedBox(height: 8),
      ],
    );
  }
}
