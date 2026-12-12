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

  /// 「ローカルのみ」を、公開範囲の 1 つ（排他の選択肢）として見せるか (#1458)。
  ///
  /// - Misskey: false（どの公開範囲とも組み合わさるスイッチ）
  /// - Akkoma: true（`visibility=local` は 5 つめの公開範囲で、WebUI でも排他）
  ///
  /// ⚠ **見せ方だけの話。**中身（公開 + `localOnly`）と送る値は変えない。
  bool get localOnlyIsExclusiveScope => false;

  /// 「連合」のタイムライン（REST）に、ローカルのみの投稿も載るか (#1440)。
  ///
  /// ⚠ Misskey のグローバルには載らない。Akkoma は、ログインしていれば載せて
  /// 返す（`TimelineController.public` の `includes_local_public`）。自分の投稿の
  /// 楽観挿入がこれと食い違うと、再読み込みするまで出ない（または幻の投稿になる）。
  bool get federatedTimelineIncludesLocalOnly => false;
}
