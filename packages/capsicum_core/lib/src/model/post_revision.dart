import 'attachment.dart';

/// 投稿の更新履歴の 1 版 (#1454)。
///
/// ⚠ 本文は HTML（更新履歴の口があるのは Mastodon / Akkoma だけ）。
class PostRevision {
  /// この版になった時刻。最初の版は投稿した時刻。
  final DateTime createdAt;
  final String content;
  final String? spoilerText;
  final bool sensitive;
  final List<Attachment> attachments;

  /// アンケートの選択肢。アンケートが無ければ空。
  final List<String> pollOptions;

  /// ショートコード → 画像の URL。
  final Map<String, String> emojis;

  const PostRevision({
    required this.createdAt,
    required this.content,
    this.spoilerText,
    this.sensitive = false,
    this.attachments = const [],
    this.pollOptions = const [],
    this.emojis = const {},
  });
}
