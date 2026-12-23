import '../../model/post_revision.dart';

/// 投稿の更新履歴を読める (#1454)。Misskey には口が無い。
abstract mixin class EditHistorySupport {
  /// [postId] の全部の版。**古い順**（先頭が最初の投稿・末尾が今の内容）。
  Future<List<PostRevision>> getPostRevisions(String postId);
}
