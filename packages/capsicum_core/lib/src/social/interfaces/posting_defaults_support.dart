import '../../model/post_scope.dart';
import '../../model/user.dart';

/// サーバー側の投稿の既定を変える (#1210)。Mastodon の
/// `PATCH /api/v1/accounts/update_credentials` の `source[*]`。
///
/// 投稿フォームは新規の投稿を開くとき、これらを [User] から読んで使う
/// （#1185 / #1194）。端末側に別の既定は持たない。
///
/// ⚠ **Mastodon だけ。**Misskey の `i/update` にも等価物はあるが、今回は作らない
/// （2026-10-18 pooza 判断）。
abstract mixin class PostingDefaultsSupport {
  /// 「メディアを常に閲覧注意にする」を保存できるか (#1443)。
  ///
  /// ⚠⚠ **Akkoma は保存しない**（`update_credentials` が `source` のうち `privacy`
  /// しか読まず、`source.sensitive` は常に false を返す）。出すと「保存しました」
  /// と出て、開き直すと戻っている。
  bool get supportsDefaultSensitive => true;

  /// 投稿の言語の既定を保存できるか (#1443)。⚠ Akkoma は `source.language` を
  /// 持たない（[supportsDefaultSensitive] と同じ理由で出さない）。
  bool get supportsDefaultLanguage => true;

  /// null の項目は変えない。返すのは更新後の自分。
  ///
  /// - [scope]: 公開・ひかえめな公開・フォロワーのみ（⚠ Mastodon は DM を既定に
  ///   できない）
  /// - [quotePolicy]: `public` / `followers` / `nobody`（4.5〜）
  /// - [spoilerField]: 投稿欄の CW を最初から開くか（5.0〜・#1322）
  /// - [localOnly]: 既定を「ローカルのみ」にする（Akkoma の `local`・#1440）。
  ///   [scope] が公開のときだけ効く。⚠⚠ **既定が「ローカルのみ」の利用者が
  ///   保存し直したときに公開へ書き換えないため**（#1440 の 4）
  Future<User> updatePostingDefaults({
    PostScope? scope,
    bool? sensitive,
    String? language,
    String? quotePolicy,
    bool? spoilerField,
    bool localOnly = false,
  });
}
