import '../../model/post_scope.dart';

/// 「ローカルのみ」（連合しない）で投稿できる (#1440)。
///
/// - Misskey: `localOnly`（どの公開範囲とも組み合わせられる）
/// - Akkoma: 公開範囲 `local`（**公開とだけ**組み合わさる・ほかの範囲には無い）
///
/// ⚠⚠ **[ReactionSupport] で代用しない。**#1440 までは投稿画面がリアクションの
/// 対応で「ローカルのみ」を出し分けていたが、Akkoma のリアクション（#1449）を
/// 入れると Mastodon の adapter が持つので、**本家の Mastodon にも出てしまう**
/// （送ると 422）。
abstract mixin class LocalOnlyPostSupport {
  /// このサーバーで「ローカルのみ」を送れるか。⚠ Mastodon の adapter は
  /// Akkoma 系のときだけ true（同じ adapter で本家も動くため）。
  bool get supportsLocalOnlyPosts => true;

  /// 「ローカルのみ」と組み合わせられる公開範囲か。⚠ Akkoma は公開だけ。
  bool localOnlyAllowedWith(PostScope scope) => true;
}
