import 'package:json_annotation/json_annotation.dart';

part 'account.g.dart';

@JsonSerializable(fieldRename: FieldRename.snake)
class MastodonAccount {
  final String id;
  final String username;
  final String acct;
  final String displayName;
  final String note;
  final String avatar;
  final String header;

  /// Mastodon 4.6 で追加されたアバター/ヘッダー画像の alt テキスト
  /// （アクセシビリティ、#733）。未対応サーバーでは null。
  final String? avatarDescription;
  final String? headerDescription;

  /// Mastodon 4.6 のプロフィールタブ表示設定（#732）。所有者が閲覧側に対して
  /// メディア/フィーチャー/フォロー一覧の表示可否を制御する。未対応サーバーでは
  /// null（＝従来どおり全て表示）。
  final bool? showMedia;

  /// メディアタブに返信の添付を含めるか（Mastodon 4.6 `show_media_replies`、
  /// #809）。false のとき所有者はメディア返信を非表示にしたいので、メディアタブ
  /// の取得で返信を除外する。null は未対応サーバー（＝従来どおり返信も表示）。
  final bool? showMediaReplies;
  final bool? showFeatured;
  final bool? hideCollections;

  /// 承認制アカウント（フォローを手動承認にする、標準 Mastodon の `locked`、
  /// #865）。プロフィール編集トグルの現在値 prefill に使う。未取得では null。
  final bool? locked;

  /// ディレクトリ掲載・発見可能（`discoverable`、#865）。プロフィールディレクトリ
  /// やおすすめに載せてよいか。未対応・未取得では null。
  final bool? discoverable;

  /// Mastodon 4.6 の feature_approval（コレクション掲載の承認ポリシー、#742）。
  /// `{ automatic: [...], manual: [...], current_user: ... }`。未対応では null。
  final Map<String, dynamic>? featureApproval;
  final int followersCount;
  final int followingCount;
  final int statusesCount;
  final bool? bot;

  /// 標準 Mastodon API の `group` boolean。Group アクター（PieFed コミュニティ
  /// 等）を表す。`actor_type` は REST シリアライザが公開しないため、Group 判定
  /// は基本的にこの field を使う（actorType はフォーク独自経路のフォールバック）。
  final bool? group;
  final String? actorType;
  final Map<String, dynamic>? role;
  final List<Map<String, dynamic>>? roles;
  final List<Map<String, dynamic>> fields;
  final List<Map<String, dynamic>>? emojis;
  final Map<String, dynamic>? source;

  /// Akkoma / Pleroma の拡張（`pleroma.hide_follows_count` など・#1446）。本家
  /// Mastodon では null。
  final Map<String, dynamic>? pleroma;
  final String? url;
  final DateTime? createdAt;

  /// 引っ越し先のアカウント (#1055)。引っ越していなければ null。
  ///
  /// ⚠ **入れ子の Account そのもの**が返るので、`acct` / `url` / `id` まで分かる
  /// （Misskey の `movedTo` は URI 1 本しか来ない）。⚠ **`moved` の中の `moved` は
  /// 読まない** — 多段の引っ越しを辿る画面は作らないため、1 段で足りる。
  final MastodonAccount? moved;

  /// 凍結・削除済みか (#1055)。
  ///
  /// ⚠ **serializer は `if: :unavailable?` 付きで、`unavailable? = deleted? ||
  /// suspended?`**（`account_serializer.rb` / `concerns/account/suspensions.rb`）。
  /// つまり**削除済みもここに畳まれる**ので、`deleted` を別に持たない。
  /// 該当しないアカウントではキーごと来ないので null になる。
  final bool? suspended;

  /// サイレンス（制限）されているか (#1055)。
  ///
  /// ⚠⚠ **JSON のキーは `silenced` ではなく `limited`。**serializer が
  /// `attribute :silenced, key: :limited, if: :silenced?` と改名している。
  /// キー名で grep すると見落とすので注意。
  @JsonKey(name: 'limited')
  final bool? limited;

  const MastodonAccount({
    required this.id,
    required this.username,
    required this.acct,
    required this.displayName,
    required this.note,
    required this.avatar,
    required this.header,
    this.avatarDescription,
    this.headerDescription,
    this.showMedia,
    this.showMediaReplies,
    this.showFeatured,
    this.hideCollections,
    this.locked,
    this.discoverable,
    this.featureApproval,
    required this.followersCount,
    required this.followingCount,
    required this.statusesCount,
    this.bot,
    this.group,
    this.actorType,
    this.role,
    this.roles,
    this.fields = const [],
    this.emojis,
    this.source,
    this.pleroma,
    this.url,
    this.createdAt,
    this.moved,
    this.suspended,
    this.limited,
  });

  factory MastodonAccount.fromJson(Map<String, dynamic> json) =>
      _$MastodonAccountFromJson(json);

  Map<String, dynamic> toJson() => _$MastodonAccountToJson(this);
}
