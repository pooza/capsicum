/// 投稿アクションの呼称を 1 箇所で決める (#1035-E1)。
///
/// ⚠⚠ **同じ三項式が 4 箇所 + ネイティブ 1 箇所へ写されていた。**
/// `server_config_provider`（現在アカウント用の provider）/
/// `account_manager_provider`（プッシュ通知のラベル解決）/
/// `cross_account_boost`（別アカウントの文脈）/ `main.dart`（プッシュ payload の
/// アカウント文字列から解決）に、`mulukhiya?.reblogLabel ?? (adapter is
/// ReactionSupport ? 'リノート' : 'ブースト')` が同じ形で並んでいた。
///
/// ⚠ **#1027-C2 は「用語の正本は `reblogLabelProvider`」を掲げた回**なのに、
/// その回で畳んだのは `userAcct` と `ReactionPhase` で、**主題である用語の複写は
/// 畳まれていなかった**。provider だけでは足りないのは、**別アカウント / プッシュ
/// payload の文脈では provider を使えない**（現在アカウントではない）ため。
/// [Account] を受ける関数にして初めて 4 箇所とも同じ実装を通せる。
///
/// ⚠ **Windows native の既定（`notification_type_label.cpp`）とは手動同期。**
/// Dart から共有できないので、文言を変えるときは向こうも直す。
library;

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';

import '../model/account.dart';

/// ブースト / リノートの呼称。
///
/// モロヘイヤの `reblog_label`（例: キュアスタ！の「リキュア！」）があれば
/// それを優先し、無ければ backend の種別で分岐する。
///
/// ⚠ **判定は `adapter is MisskeyFamily`**（#1449・docs/product-policy.md の機能マッピング）。
/// Misskey 判定をここ以外の形で書かないこと。
String reblogLabelFrom(MulukhiyaService? mulukhiya, Object? adapter) =>
    mulukhiya?.reblogLabel ?? (adapter is MisskeyFamily ? 'リノート' : 'ブースト');

/// いいね（Mastodon のお気に入り）/ リアクションの呼称 (#1238)。
///
/// ⚠ **provider（`favouriteLabelProvider`）だけでは足りない。**デッキの見出しは
/// 「周りのスコープのアカウント」ではなく**そのカラムのアダプタ**で決めるので、
/// アダプタを受ける関数が要る。provider も中でこれを呼ぶ。
///
/// ⚠ **Mastodon 5.0 で「お気に入り」が「いいね」になった**（#1373・上流の
/// `status.like`）。版や種類で分けない方針なので、4.7 の Mastodon と Akkoma
/// （同じアダプタを通る）も「いいね」になる（2026-12-03 pooza）。⚠ Misskey の
/// 「お気に入り」はブックマーク相当の別機能で、[BookmarkLabels] の側にある。
String favouriteLabelFrom(Object? adapter) =>
    adapter is MisskeyFamily ? 'リアクション' : 'いいね';

/// リスト（Mastodon 5.0 の「カスタムフィード」）の呼称 (#1373)。
///
/// 上流の `column.custom_feeds`。⚠ Misskey は「リスト」のまま（Misskey 自身の
/// 呼び名）。⚠ 5.0.0 の ja はカスタムフィードまわりの細かい文言（メンバーの
/// 管理・返信の範囲など）が未訳なので、capsicum は「リスト」の語をこの呼び名に
/// 置き換えた文を組む。⚠ フィルターの適用先（`filter_labels.dart` の
/// 「ホームおよびリスト」）は上流の ja.yml に揃える側で、5.0.0 でも変わって
/// いないので、ここを通さない。
String listLabelFrom(Object? adapter) =>
    adapter is MisskeyFamily ? 'リスト' : 'カスタムフィード';

/// いいねした投稿の一覧の見出し (#1373・上流の `navigation_bar.liked_posts`)。
///
/// 一覧は [FavoriteSupport] にだけある（Misskey には出さない・`home_menu`）。
/// Misskey で呼ばれたときは [favouriteLabelFrom] と同じ呼び名に落とす。
String favouritesListLabelFrom(Object? adapter) =>
    adapter is MisskeyFamily ? favouriteLabelFrom(adapter) : 'いいねした投稿';

/// 保存（Mastodon のブックマーク）/ お気に入り（Misskey）の文言 (#1373)。
///
/// ⚠ **Misskey の「お気に入り」は意味的に Mastodon のブックマーク相当**で、
/// Mastodon の「いいね」(`FavoriteSupport`) とは別機能（docs/CLAUDE.md の
/// 機能マッピング）。呼び名だけ `MisskeyFamily` の有無で切り替える（#1449）。
///
/// ⚠ **Mastodon 5.0 で操作名と一覧名が分かれた**（上流の `status.save`「投稿を
/// 保存」/ `column.saved_posts`「保存した投稿」）。4.7 までは「ブックマーク」の
/// 1 語で両方を呼んでいたので、呼び出し側は「`$label`に追加しました」の形で
/// 文を組んでいた。**文の組み立てもここに寄せる**（「投稿を保存に追加しました」に
/// ならないように）。
///
/// 「投稿」はモロヘイヤの投稿の呼び名に従う（キュアスタ！では「キュア！を保存」・
/// フォークが ja の「投稿」を置き換えるのと同じ）。
class BookmarkLabels {
  const BookmarkLabels._({
    required this.action,
    required this.list,
    required this.added,
    required this.remove,
    required this.removed,
  });

  /// [adapter] の文脈での呼び名。[postLabel] は [postLabelFrom] の値。
  factory BookmarkLabels.from(Object? adapter, {String postLabel = '投稿'}) =>
      adapter is MisskeyFamily
      ? const BookmarkLabels._(
          action: 'お気に入り',
          list: 'お気に入り',
          added: 'お気に入りに追加しました',
          remove: 'お気に入りを解除',
          removed: 'お気に入りを解除しました',
        )
      : BookmarkLabels._(
          action: '$postLabelを保存',
          list: '保存した$postLabel',
          added: '保存しました',
          remove: '保存を解除',
          removed: '保存を解除しました',
        );

  /// 投稿のメニューの項目（「投稿を保存」/「お気に入り」）。
  final String action;

  /// 一覧の見出し（「保存した投稿」/「お気に入り」）。
  final String list;

  /// 入れたあとの通知。
  final String added;

  /// 外す項目。
  final String remove;

  /// 外したあとの通知。
  final String removed;
}

/// 投稿の呼称（例: キュアスタ！の「キュア！」）。
String postLabelFrom(MulukhiyaService? mulukhiya) =>
    mulukhiya?.postLabel ?? '投稿';

/// 返信・引用の呼称 (#1336)。
///
/// ⚠ **サーバーごとの呼称は無い。**モロヘイヤが返すのは投稿（`status.label`）と
/// ブースト（`reblog_label`）の 2 つだけ（2026-10-26 時点）。増えたらここで
/// [postLabelFrom] と同じ形に直す（2026-10-26 pooza: 呼称に合わせる）。
const replyLabel = '返信';
const quoteLabel = '引用';

/// 投稿画面がいま何を書いているか (#1336)。タイトルと入力欄のヒントが使う。
///
/// ⚠ **返信を引用より先に見る。**再編集では両方を引き継ぐことがあり、送信先が
/// 決まるのは返信のほう（タイトルは従来から返信を優先していた）。
String composeActionLabel({
  required bool isReply,
  required bool isQuote,
  required String postLabel,
}) => isReply
    ? replyLabel
    : isQuote
    ? quoteLabel
    : postLabel;

/// [account] の文脈での [reblogLabelFrom]。
///
/// [account] が null（プッシュ payload のアカウントが手元に無い等）のときは
/// backend が分からないので既定の「ブースト」になる。従来の 4 箇所も同じ
/// 振る舞いだった。
String reblogLabelFor(Account? account) =>
    reblogLabelFrom(account?.mulukhiya, account?.adapter);

/// [account] の文脈での [postLabelFrom]。
String postLabelFor(Account? account) => postLabelFrom(account?.mulukhiya);
