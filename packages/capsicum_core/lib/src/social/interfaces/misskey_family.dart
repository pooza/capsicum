/// Misskey の流儀で見せるアダプタの印 (#1449)。
///
/// 呼び名（リノート・リアクション・リスト・お気に入り）、公開範囲の呼び名
/// （パブリック / ホーム / 指名）、MFM の装飾、絵文字のパレット、丸いアイコン、
/// カスタム絵文字の前後に空白を要らないこと、など**機能の有無ではなく流儀**の
/// 違いを、この印の有無で分ける。
///
/// ⚠⚠ **[ReactionSupport] で代用しない。**#1449 までは「リアクションを持つ =
/// Misskey」と読んでいたが、Akkoma も絵文字リアクションを持つ（Mastodon の
/// adapter に [ReactionSupport] が載る）ので、本家の Mastodon まで Misskey の
/// 見た目になる。[ReactionSupport] は「リアクションを付けられるか」だけに使う。
abstract mixin class MisskeyFamily {}
