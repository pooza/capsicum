/// 設定のバックアップ（書き出し / 読み込み）(#857 / #1001)。
///
/// **アクセストークンは含まない。**平文 YAML に並べると、ファイル 1 つの流出で
/// 全アカウントが乗っ取られるため。⚠ **だからこそ「再接続」が要る** — 移行先へ
/// 持っていくのは**アカウント索引（host + username）だけ**で、トークンの無い
/// アカウントは「未接続」として一覧に並び、ログインし直すとトークンが再設定
/// されて復帰する（#967）。索引と再接続で 1 つの筋書きなので、片方だけでは
/// 「スマホと PC でアカウントを同期する」は成立しない。
///
/// **端末固有の値は書かない**（[deviceLocalKeys]）。「書くがインポート時に無視」は、
/// ファイルに載っているのに反映されない混乱を生むので採らない。#952 で
/// 「その端末だけの値を複製すると壊れる」ことを実証したのと同型の判断。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:yaml/yaml.dart';

import '../model/account_key.dart';
import '../model/deck_column.dart';
import 'account_storage.dart';
import 'announcement_subscription_service.dart';

/// ファイル形式の版。読み込み側は未知の版を弾く。
const settingsBackupFormatVersion = 1;

/// 読み込むファイルの上限バイト数 (#1012)。
///
/// 実際の書き出しは数 KB で、アカウントを 100 件持っていても 10KB に届かない。
/// **「手で編集して壊したファイル」は通し、「別のファイルを選んだ」を弾く**線
/// として 1MiB を置く。ここを通さないと `readAsString` が端末のメモリを埋める。
const maxSettingsBackupBytes = 1024 * 1024;

/// フロースタイル (`[...]` / `{...}`) の入れ子の上限 (#1025)。
///
/// ⚠ **これは CPU 側の境界。**[maxSettingsBackupBytes] はメモリだけを見ており、
/// **1MiB に収まる範囲でパーサを何十秒も回せる**。`package:yaml` は再帰下降なので
/// 深さがそのまま時間に効き、実測（debug JIT）はこうなる。
///
/// | 深さ | サイズ | 経過 |
/// | --- | --- | --- |
/// | 5,000 | 10KB | 59ms |
/// | 50,000 | 100KB | 4,047ms |
/// | 200,000 | 400KB | 約 65,000ms |
///
/// フロースタイルは 1 段 2 バイト (`[` + `]`) なので、1MiB あれば 50 万段書ける。
/// **ブロックスタイルは 1 段ごとにインデントが伸びる**ので、同じ 1MiB でも
/// 深さは 1,500 段ほどが上限（実時間で数十 ms）。危ないのはフローだけ。
///
/// 実ファイルの深さは `settings` / `accounts` の 2〜3 段で、リスト値を数えても
/// 4〜5 段。32 は**実用の遥か上・病的の遥か下**に置いた線。
///
/// ⚠ **`compute()` で別 isolate へ出す案は採らなかった。**UI は固まらなくなるが、
/// **待ち時間は消えない**（数十秒 `_busy` のまま）。そもそも壊れたファイルなので、
/// 数 ms で理由を出して弾くほうが正しい。`YamlMap` を isolate 境界越しに返す
/// リスクも負わずに済む。
const maxSettingsBackupNestingDepth = 32;

/// 索引へ取り込むアカウントの上限 (#1012)。
///
/// プリセット 5 + 手元のサーバーを足しても 2 桁に届かない。手編集や別ファイルで
/// 巨大な `accounts:` が来たときに、SharedPreferences の索引を膨らませない。
/// ⚠ **超えたら黙って切り詰めず、丸ごと取り込まない**（どれが落ちたか分からない
/// 索引を作るより、理由を出して何もしないほうがユーザーは次の手を選べる）。
const maxBackupAccounts = 200;

/// 設定値の型。SharedPreferences の格納型に対応する。
///
/// ⚠ **[integer] と [number] を分けるのは格納型が違うから** (#1119)。`setInt` で
/// 書かれた値を `getDouble` で読むと**取り出せない**（型が合わず null になる）。
/// 現状 [integer] を使うのは [accountScopedSettings] の `theme_color_`（ARGB）だけ。
enum BackupValueType { boolean, number, integer, text, textList }

/// バックアップ対象の設定 1 件。
class BackupSetting {
  const BackupSetting(this.key, this.type, {this.min, this.max});

  /// SharedPreferences のキー。YAML 上のキーも同じものを使う（人が読んで
  /// どの設定か分かるようにするため、別名の対応表を持たない）。
  final String key;

  final BackupValueType type;

  /// [BackupValueType.number] の許容範囲。**読み込み側の最後の砦**。
  ///
  /// 「SharedPreferences に入っている数値は必ず範囲内」という不変条件は、
  /// これまで setter の clamp **だけ**が守っていた（`FontScaleNotifier._load`
  /// 等の読み手は保存値を無検査で state に入れる）。そこへ範囲を見ない第 2 の
  /// 書き手を足すと不変条件が壊れる。バックアップは平文 YAML でキー名も
  /// そのまま＝**手編集が想定内**なので、`1.4` を `14` と打ち間違えるだけで
  /// 全テキストが 14 倍になり、設定画面（「既定に戻す」を含む）へ戻れなくなる。
  /// 値は永続化されるので再起動しても直らず、復旧手段は再インストールしかない。
  ///
  /// 値は `preferences_provider.dart` の `min*` / `max*` と一致させること。
  /// ずれの検出は `test/settings_backup_range_test.dart` が担当する
  /// （こちらを純粋な service に保つため、provider を import しない）。
  final double? min;
  final double? max;
}

/// 書き出す設定 (#857)。
///
/// 追加した設定をここへ足し忘れると黙ってバックアップから漏れるため、
/// `test/settings_backup_coverage_test.dart` が
/// `preferences_provider.dart` のキー定義と突き合わせて検出する。
const exportableSettings = <BackupSetting>[
  // 表示
  BackupSetting('theme_mode', BackupValueType.text),
  BackupSetting('dark_surface_variant', BackupValueType.text),
  BackupSetting('dark_text_color', BackupValueType.text),
  BackupSetting('avatar_shape', BackupValueType.text),
  BackupSetting('font_scale', BackupValueType.number, min: 0.8, max: 1.4),
  BackupSetting('emoji_scale', BackupValueType.number, min: 16, max: 40),
  BackupSetting('thumbnail_scale', BackupValueType.number, min: 0.4, max: 1.2),
  BackupSetting('absolute_time', BackupValueType.boolean),
  BackupSetting('confirm_post_account_after_idle', BackupValueType.boolean),
  // 広い幅でもデッキの帯を出す (#1404)。⚠ #1317 の線では、画面の寸法ではなく
  // 使い方の選択なので含める側。
  BackupSetting('deck_strip_on_wide', BackupValueType.boolean),
  BackupSetting('blur_all_images', BackupValueType.boolean),
  BackupSetting('hide_instance_ticker', BackupValueType.boolean),
  BackupSetting('hide_livecure', BackupValueType.boolean),
  BackupSetting('mfm_animation_enabled', BackupValueType.boolean),
  BackupSetting('animated_image_policy', BackupValueType.text),
  BackupSetting('emoji_zero_width_space', BackupValueType.boolean),
  BackupSetting('color_emoji_fallback', BackupValueType.boolean),
  BackupSetting('user_hover_popup', BackupValueType.boolean),
  BackupSetting('preview_card_mode', BackupValueType.text),
  BackupSetting('compose_font_family', BackupValueType.text),
  // 動作
  BackupSetting('restore_read_position', BackupValueType.boolean),
  BackupSetting('confirm_before_post', BackupValueType.boolean),
  BackupSetting('mouse_drag_scroll', BackupValueType.boolean),
  BackupSetting('streaming_enabled', BackupValueType.boolean),
  BackupSetting('show_stream_reconnect_detail', BackupValueType.boolean),
  BackupSetting('update_check_enabled', BackupValueType.boolean),
  BackupSetting('nowplaying_url_provider', BackupValueType.text),
  BackupSetting('post_touch_actions', BackupValueType.textList),
  // デッキとタブ表示のどちらで開くか (#1239 / #1317)。名前は「前回の状態」だが、
  // 実質は使い方の選択なので含める側（#1317 の線）。⚠ 外していると、カラムを
  // 取り込んでも取り込み先はタブ表示で開き、デッキが戻ったように見えない。
  // ⚠ 値を持ち込むだけ。デッキを出せない幅のときの扱いは起動時の判定に任せる。
  // ⚠ 読み手は起動時の判定だけで provider が無い
  // （`backedUpSettingsWithoutProvider`）。
  BackupSetting('last_view_mode', BackupValueType.text),
  // 通知 (#1042 / #1048)。⚠ 種別名は `NotificationType` の `name`。読み込み側で
  // 未知の名前は落ちる（`NotificationExcludedTypesNotifier.readSaved`）ので、
  // 版が違う端末へ持っていっても設定が丸ごと既定へ戻ることはない。
  BackupSetting('notification_grouping', BackupValueType.boolean),
  BackupSetting('notification_excluded_types', BackupValueType.textList),
  // 専用アプリ (#1345)。⚠ 中身はサービスの id。知らない id は照合に当たらず無害。
  BackupSetting('disabled_preferred_apps', BackupValueType.textList),
  // 履歴
  BackupSetting('recent_emojis', BackupValueType.textList),
  BackupSetting('compose_template_history', BackupValueType.textList),
];

/// **意図的に**書き出さない端末固有の設定 (#857)。
///
/// 新しい設定が増えたときに「対象に入れ忘れた」のか「意図的に外した」のかを
/// 区別できるよう、外した側も明示する。カバレッジテストがこの 2 つの和集合で
/// 突き合わせる。
///
/// ⚠⚠ **構成まわりの線（#1317・2026-10-19 pooza）。**タブとデッキで一貫させる:
///
/// - **含める** … 何をどう並べるか（構成）と、**ユーザーが意図して付けた印**
///   （隠す・ピン留め・ロック・明示的に切った）。デッキとタブのどちらで開くかも
///   使い方の選択なので含める
/// - **外す** … 画面の寸法と、「最後にどこにいたか」
///
/// 新しい設定を足すときも、この線のどちらに当たるかで決める。
const deviceLocalKeys = <String>{
  // ローカルファイルパス。他端末には存在しない。
  'background_image_path',
  // 画面サイズとキーボードに依存する。他端末へ持ち込む意味がない。
  // デッキのカラム幅も画面幅に対する好みなので同じ扱い (#1092)。
  // ⚠ #1317 の線では「寸法」＝外す側。
  'deck_column_width',
  // 最後に見ていたカラム (#1239)。設定ではなく「前回どこで終えたか」という
  // 端末ごとの状態。⚠ #1317 の線では「最後にどこにいたか」＝外す側（タブ側の
  // `last_tab_` と同じ）。
  'deck_last_column',
  // ⚠ 各ピッカーの高さは #1317 の線では「寸法」＝外す側。
  'insert_picker_height',
  'reaction_picker_height',
  'sticker_picker_height',
  // OS 統合。端末ごとに決めるもの。
  'resident_mode',
  'launch_at_login',
  // プッシュ通知をオフにしたアカウント (#1408)。プッシュの登録は端末ごとなので、
  // スマホでは受けるがタブレットでは受けない、を成り立たせる。⚠ 持ち込むと、
  // 取り込み先の端末で黙って通知が止まる。
  'push_disabled_accounts',
  // プッシュ通知で受け取らない通知の分類 (#1411)。上と同じ理由で端末ごと。
  'push_muted_alert_categories',
};

/// **意図的に**書き出さない、アカウントごとの設定 (#857 / #1119)。
///
/// ⚠⚠ **「どのアカウントへ入れるか決められない」はもう除外の理由ではない**
/// （#1119）。バックアップにはアカウント索引が入る（#967 / #1001・v1.59 出荷）ので
/// 復元先は決まる。アカウント別設定の本体は [accountScopedSettings] として
/// 書き出すようになり、ここに残るのは**別の理由で外すもの 2 つ**だけ。
///
/// - `background_opacity` … 実際の保存先が `background_opacity_<アカウント>` で、
///   素のキーは旧版から移行するためだけに読まれる（`setOpacity` は二度と書か
///   ない）。**素のキーを対象にすると、per-account 値をまだ持たない全アカウント
///   へ染み出す**（f331cb53 の壊れ方）。⚠ per-account 側も [accountScopedSettings]
///   へは入れていない —— 背景**画像**が端末固有（ファイルパス・[deviceLocalKeys]）で
///   移らないので、不透明度だけ移しても効く相手が居ない。
/// - `last_tab_` … 「最後に見ていたタブ」で、設定ではなく一時状態。移行先で復元
///   する意味が無く、`addAccount` がログイン直後に上書きする（#1057）。⚠ #1317 の
///   線では「最後にどこにいたか」＝外す側
/// - `capsicum_announcement_sub_` … お知らせのプッシュ通知の relay 上の購読 id
///   （`AnnouncementSubscriptionService`）。端末の登録ごとに relay が振る番号で、
///   取り込み先の端末では誰の購読も指さない。⚠ 明示的に切った印
///   （`capsicum_announcement_optout_`）のほうは含める（[accountScopedSettings]）
const accountScopedKeys = <String>{
  'background_opacity',
  'last_tab_',
  AnnouncementSubscriptionService.prefsKeyPrefix,
};

/// 書き出すかどうかが**まだ決まっていない**設定。今は書き出さない。
///
/// 「足し忘れ」と「意図的に外した」に加えて、**「判断待ち」を明示する**ための枠。
/// ⚠ ここを [deviceLocalKeys] 等へ流用すると、判断が済んだように見えて宿題が消える。
///
/// ⚠ **いまは空。**`deck_columns` が入っていたが、#1101 で**含める**と決めて
/// [deckColumnsBackupKey] として書き出すようになった。枠自体は残す（次に
/// 「判断待ち」が出たときに、足し忘れと区別して置ける場所が要る）。
const pendingBackupDecisionKeys = <String>{};

/// デッキのカラム列の保存キー (#1101)。`preferences_provider.dart` の
/// `_deckColumnsKey` と一致させる。YAML 上のトップレベル節の名前も同じ。
///
/// ⚠⚠ **`settings:` の中には入れない。**カラム列は**アカウント参照を含む**唯一の
/// 設定で、取り込みに索引との照合が要る（決定済み事項 5-1）。`settings:` の汎用
/// 経路は型しか見ないので、そこへ混ぜると照合が抜ける。`accounts:` /
/// `account_settings:` と同じ階層に置く。
const deckColumnsBackupKey = 'deck_columns';

/// ロックしたカラムの id の保存キー (#1271 / #1317)。`preferences_provider.dart`
/// の `_deckLockedColumnsKey` と一致させる。YAML 上の節の名前も同じ。
///
/// ⚠⚠ **[deckColumnsBackupKey] と組でしか意味を持たない。**id は列の中でだけ
/// 通じる番号なので、以前は「取り込み先の列では別のカラムを指しうる」として
/// 外していた。ところが取り込みは**列を丸ごと置き換え、各カラムの id もそのまま
/// 書く**（`column.serialize()`）ので、**取り込んだ列の中では id が通じる**。
/// そこで、書き出すのは書き出した列に居る id だけ、取り込むのは取り込んだ列に
/// 実在する id だけにする（索引に無いアカウントのカラムを落としたぶん、ロックも
/// 落ちる）。列を取り込まなかったときはロックも取り込まない。
const deckLockedColumnsBackupKey = 'deck_locked_columns';

/// 取り込むカラムの上限 (#1101)。
///
/// ⚠ **これはアプリ内のカラム数上限ではない**（そちらは「実機で測ってから」で
/// 保留・#1086 / #1160）。**手編集されたファイルへの防御**で、[maxBackupAccounts]
/// と同じ役割。デッキは `Row` で全カラムを常に組み立てる（決定済み事項 5-3）ので、
/// 巨大な列を取り込むと**開いた瞬間に固まる**。
///
/// ⚠ **超えたら黙って切り詰めず、丸ごと取り込まない**（[maxBackupAccounts] と
/// 同じ判断。どれが落ちたか分からない列を作るより、理由を出すほうがよい）。
const maxBackupDeckColumns = 100;

/// アカウント別設定の保存キーに付ける引数の種別 (#1144)。
enum SettingKeyedBy {
  /// `<prefix><アカウントの storage key>`。
  account,

  /// `<prefix><ホスト名>`。同じサーバーのアカウントで共有する（絵文字パレット）。
  host,
}

/// アカウントごとの設定 1 件 (#1119)。実体の保存キーは [storageKeyFor] が組む。
class AccountScopedSetting {
  const AccountScopedSetting(
    this.prefix,
    this.type, {
    this.keyedBy = SettingKeyedBy.account,
  });

  /// `preferences_provider.dart` の `_…Prefix` と一致させる（末尾の `_` を含む）。
  final String prefix;

  final BackupValueType type;

  /// ⚠⚠ **prefix の後ろに何を付けるか (#1144)。**絵文字パレットは実キーが
  /// `emoji_palette_<host>` なのに `<prefix><アカウント>` で引いており、
  /// **パレットは 1 行もファイルに載らないのに「読み込みました」と出ていた**。
  /// prefix の文字列が一致していても、引数が違えば誰も読まないキーになる。
  final SettingKeyedBy keyedBy;

  /// [account]（正規形の storage key）のアカウントについての保存キー。
  String storageKeyFor(String account) => switch (keyedBy) {
    SettingKeyedBy.account => '$prefix$account',
    // ⚠ 画面は `account.key.host` で引く（`emoji_picker.dart`）。
    SettingKeyedBy.host => '$prefix${AccountKey.fromStorageKey(account).host}',
  };

  /// YAML 上のキー。⚠ **末尾の `_` を落としたもの**（`tab_order_` → `tab_order`）。
  /// アカウントの下にぶら下がるので、キー側にアカウントを書く必要がない。
  String get yamlKey => prefix.substring(0, prefix.length - 1);
}

/// 書き出すアカウント別設定 (#1119)。
///
/// ⚠ **索引（`accounts:`）に載っているアカウントのぶんだけ書く。**片方だけある
/// ファイルを作らないため。読み込み側も索引に無いアカウントのぶんは取り込まない。
///
/// ⚠ **足し忘れは `settings_backup_coverage_test` が落とす**（`_…Prefix` を拾って
/// [accountScopedKeys] との和集合で突き合わせる）。
const accountScopedSettings = <AccountScopedSetting>[
  AccountScopedSetting('theme_color_', BackupValueType.integer),
  AccountScopedSetting('tab_order_', BackupValueType.textList),
  AccountScopedSetting('tab_config_', BackupValueType.textList),
  AccountScopedSetting('hidden_timeline_types_', BackupValueType.textList),
  AccountScopedSetting('list_order_', BackupValueType.textList),
  AccountScopedSetting('hidden_list_ids_', BackupValueType.textList),
  AccountScopedSetting('pinned_hashtags_', BackupValueType.textList),
  AccountScopedSetting(
    'emoji_palette_',
    BackupValueType.textList,
    keyedBy: SettingKeyedBy.host,
  ),
  AccountScopedSetting(
    'emoji_reaction_palette_',
    BackupValueType.textList,
    keyedBy: SettingKeyedBy.host,
  ),
  // お知らせのプッシュ通知を明示的に切った印 (#1317)。ユーザーが意図して付けた
  // 印なので含める。キーはサービスの定数を引く（写しを置かない・#1332）。値は `true` だけ
  // （在る＝切った）。取り込み先では、接続し直したときの自動の購読を止める。
  AccountScopedSetting(
    AnnouncementSubscriptionService.prefsKeyOptOutPrefix,
    BackupValueType.boolean,
  ),
];

/// 読み込み結果。
class SettingsImportResult {
  const SettingsImportResult({
    required this.applied,
    required this.skipped,
    this.addedAccountKeys = const [],
  });

  /// 実際に書き込んだ設定のキー。
  final List<String> applied;

  /// ファイルにあったが取り込まなかったキーと理由。端末固有値・未知のキー・
  /// 型違いをここへ集め、画面で「何を無視したか」を出せるようにする。
  final Map<String, String> skipped;

  /// 索引へ新しく足したアカウントの storage key (#1001)。**トークンは入って
  /// いない**ので、これらは「未接続」として一覧に並ぶ（#967）。
  ///
  /// ⚠ **件数だけでなく key を返す。**呼び出し側が実行中の一覧へ反映する
  /// （[AccountManagerNotifier.addDisconnectedAccounts]）ために要る。件数だけだと
  /// 「追加しました」と言いながら次の起動まで画面に出ない。
  final List<String> addedAccountKeys;
}

/// 読み込めないファイルを渡されたときに投げる。
class SettingsBackupFormatException implements Exception {
  const SettingsBackupFormatException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// バックアップの `accounts:` に載せるアカウント索引を読む (#1001)。
///
/// 値は `AccountKey.toStorageKey()`（`mastodon://user@host`）の JSON 配列で、
/// **host + username だけを持つ非秘匿値**（`AccountStorage` の doc 参照。だから
/// SharedPreferences に置いている）。⚠ **secret は載せない。**平文 YAML に
/// トークンが並ぶと、ファイル 1 つの流出で全アカウントが乗っ取られる（#857 で
/// 確定した方針）。移行先ではトークンが無いので「未接続」として並び、ログイン
/// し直すと復帰する（#967）。
List<String> readAccountKeysForBackup(SharedPreferences prefs) {
  final encoded = prefs.getString(AccountStorage.accountListKey);
  if (encoded == null) return const [];
  try {
    final decoded = jsonDecode(encoded);
    if (decoded is! List) return const [];
    return decoded.whereType<String>().where(_isParsableAccountKey).toList();
  } catch (_) {
    // 索引の JSON 破損。書き出し側で拾っても直せないので黙って空にする
    // （AccountStorage.getAccountKeys も同じ扱い）。
    return const [];
  }
}

/// storage key を**正規形**に直す。読めなければ null (#1001)。
///
/// ⚠ **正規化せずに保存すると同じアカウントが 2 行に割れる**（Codex P2 /
/// PR #1002）。手で編集したバックアップに `mastodon://alice@example.com/` のような
/// 非正規形が入っていると、parse は通るのに `toStorageKey()` とは別文字列なので、
/// 接続し直した後に `saveAccount` が正規形を**別のアカウントとして**足す。次の
/// 起動で「トークンのある行」と「未接続の行」が同じアカウントに対して並ぶ。
/// ⚠ **host / username の欠けは parse では落ちない（Codex P2 / PR #1002）。**
/// `AccountKey.fromStorageKey` は `Uri.parse` に乗っているだけなので、
/// `mastodon://alice` は host=`alice` / username=`` として通り、正規形は
/// `mastodon://@alice` になる。そのまま索引へ入れると、**復帰できない未接続の行**
/// を作ったうえで「アカウントを追加しました」と報告してしまう。両方が揃って
/// いることを確かめる。
String? _canonicalAccountKey(String key) {
  try {
    final parsed = AccountKey.fromStorageKey(key);
    if (parsed.host.isEmpty || parsed.username.isEmpty) return null;

    return parsed.toStorageKey();
  } catch (_) {
    return null;
  }
}

bool _isParsableAccountKey(String key) => _canonicalAccountKey(key) != null;

void _writeAccounts(StringBuffer buffer, SharedPreferences prefs) {
  final keys = readAccountKeysForBackup(prefs);
  if (keys.isEmpty) return;

  buffer.writeln('accounts:');
  for (final key in keys) {
    buffer.writeln('  - ${_yamlString(key)}');
  }
}

/// アカウント別設定を `account_settings:` へ書く (#1119)。
///
/// ```yaml
/// account_settings:
///   "mastodon://alice@mstdn.example":
///     tab_order:
///       - home
///     theme_color: 4291681337
/// ```
///
/// ⚠ **索引に載っているアカウントのぶんだけ書く。**`accounts:` に無いアカウントの
/// 設定が載ったファイルを自分で作らない（読み込み側も取り込まない）。
///
/// ⚠ **未設定のキーは書かない**（[buildSettingsBackupYaml] と同じ理由）。既定値を
/// 焼き込むと、後で既定が変わったときに古い既定値が復活する。
void _writeAccountSettings(StringBuffer buffer, SharedPreferences prefs) {
  final accounts = readAccountKeysForBackup(prefs);
  if (accounts.isEmpty) return;

  final sections = <String, List<String>>{};
  for (final account in accounts) {
    final lines = <String>[];
    for (final setting in accountScopedSettings) {
      // ⚠ **prefs 側のキーは正規形。**索引には非正規形（大文字ホスト等）が
      // 入りうるが、画面は `account.key.toStorageKey()`＝正規形で読み書きする
      // （`account_settings_screen.dart`）。索引が既に正規形なら no-op。
      final key = setting.storageKeyFor(
        _canonicalAccountKey(account) ?? account,
      );
      switch (setting.type) {
        case BackupValueType.textList:
          final list = prefs.getStringList(key);
          if (list == null) continue;
          if (list.isEmpty) {
            lines.add('    ${setting.yamlKey}: []');
          } else {
            lines.add('    ${setting.yamlKey}:');
            for (final item in list) {
              lines.add('      - ${_yamlString(item)}');
            }
          }
        case BackupValueType.integer:
          final value = prefs.getInt(key);
          if (value == null) continue;
          lines.add('    ${setting.yamlKey}: $value');
        case BackupValueType.number:
          final value = prefs.getDouble(key);
          if (value == null) continue;
          lines.add('    ${setting.yamlKey}: $value');
        case BackupValueType.text:
          final value = prefs.getString(key);
          if (value == null) continue;
          lines.add('    ${setting.yamlKey}: ${_yamlString(value)}');
        case BackupValueType.boolean:
          final value = prefs.getBool(key);
          if (value == null) continue;
          lines.add('    ${setting.yamlKey}: $value');
      }
    }
    if (lines.isNotEmpty) sections[account] = lines;
  }
  if (sections.isEmpty) return;

  buffer.writeln('account_settings:');
  for (final entry in sections.entries) {
    buffer.writeln('  ${_yamlString(entry.key)}:');
    entry.value.forEach(buffer.writeln);
  }
}

/// デッキのカラム列を `deck_columns:` へ書く (#1101)。
///
/// ```yaml
/// deck_columns:
///   - "c1|misskey://alice@misskey.example|timeline:home"
/// ```
///
/// ⚠ **索引に載っているアカウントを指すカラムだけ書く**（[_writeAccountSettings]
/// と同じ。片方だけあるファイルを自分で作らない）。
///
/// ⚠ **行はそのまま写さず、読み直した形で書く。**`DeckColumn.deserialize` を
/// 通して、読めない行（旧版・手編集・未知の種別）をここで落とす。
///
/// 返り値は書き出したカラムの id（[_writeDeckLockedColumns] が使う）。
Set<String> _writeDeckColumns(StringBuffer buffer, SharedPreferences prefs) {
  final saved = prefs.getStringList(deckColumnsBackupKey);
  if (saved == null || saved.isEmpty) return const {};

  final known = readAccountKeysForBackup(
    prefs,
  ).map(_canonicalAccountKey).whereType<String>().toSet();

  final lines = <String>[];
  final ids = <String>{};
  for (final raw in saved) {
    final column = DeckColumn.deserialize(raw);
    if (column == null) continue;
    if (!known.contains(column.account.toStorageKey())) continue;
    lines.add(column.serialize());
    ids.add(column.id);
  }
  if (lines.isEmpty) return const {};

  buffer.writeln('$deckColumnsBackupKey:');
  for (final line in lines) {
    buffer.writeln('  - ${_yamlString(line)}');
  }
  return ids;
}

/// ロックしたカラムを `deck_locked_columns:` へ書く (#1317)。
///
/// ⚠ **書き出した列（[columnIds]）に居る id だけ書く。**列に居ない id を書くと、
/// 取り込み先で別のカラムを指しうる（[deckLockedColumnsBackupKey] の doc）。
void _writeDeckLockedColumns(
  StringBuffer buffer,
  SharedPreferences prefs,
  Set<String> columnIds,
) {
  final saved = prefs.getStringList(deckLockedColumnsBackupKey);
  if (saved == null) return;
  final ids = [
    for (final id in saved)
      if (columnIds.contains(id)) id,
  ];
  if (ids.isEmpty) return;

  buffer.writeln('$deckLockedColumnsBackupKey:');
  for (final id in ids) {
    buffer.writeln('  - ${_yamlString(id)}');
  }
}

/// 未設定（既定値のまま）のキーは**書かない**。既定値を焼き込むと、後で既定が
/// 変わったときに古い既定値が復活してしまう。
String buildSettingsBackupYaml(
  SharedPreferences prefs, {
  required String appVersion,
  required String exportedAt,
}) {
  final buffer = StringBuffer()
    ..writeln('# capsicum の設定バックアップ')
    ..writeln('# アカウントの一覧（サーバーとユーザー名）を含みます。')
    ..writeln('# パスワードとアクセストークンは含まれません。')
    ..writeln('version: $settingsBackupFormatVersion')
    ..writeln('app_version: ${_yamlString(appVersion)}')
    ..writeln('exported_at: ${_yamlString(exportedAt)}');

  _writeAccounts(buffer, prefs);
  _writeAccountSettings(buffer, prefs);
  final columnIds = _writeDeckColumns(buffer, prefs);
  _writeDeckLockedColumns(buffer, prefs, columnIds);

  // ⚠⚠ **本文を先に組んでから見出しを書く (#1119)。**以前は `settings:` を先に
  // 書き、1 件も書かなかったときだけ `replaceFirst('settings:\n', …)` で空マップに
  // 差し替えていた。**`account_settings:\n` がその部分文字列に一致する**ので、
  // アカウント別設定があって共通設定が全部既定のままだと
  // `account_settings: {}` に書き換わり、**自分で読めない YAML を書き出していた**。
  // 見出しと本文を組み立て順で結び付ける形にして、部分一致の余地を消す。
  final lines = <String>[];
  for (final setting in exportableSettings) {
    final value = _readValue(prefs, setting);
    if (value == null) continue;
    switch (setting.type) {
      case BackupValueType.textList:
        final list = value as List<String>;
        if (list.isEmpty) {
          lines.add('  ${setting.key}: []');
        } else {
          lines.add('  ${setting.key}:');
          for (final item in list) {
            lines.add('    - ${_yamlString(item)}');
          }
        }
      case BackupValueType.text:
        lines.add('  ${setting.key}: ${_yamlString(value as String)}');
      case BackupValueType.boolean:
      case BackupValueType.number:
      case BackupValueType.integer:
        lines.add('  ${setting.key}: $value');
    }
  }
  // 空マップは `settings:` だけになり YAML 上は null になる。読み込み側で
  // 「壊れたファイル」と区別できるよう明示的に空マップを書く。
  if (lines.isEmpty) {
    buffer.writeln('settings: {}');
  } else {
    buffer.writeln('settings:');
    lines.forEach(buffer.writeln);
  }
  return buffer.toString();
}

/// フロースタイルの入れ子が [maxSettingsBackupNestingDepth] を超えるか (#1025)。
///
/// パースせずに 1 パスで数える。**壊れたファイルを弾くための安価な門番**であって、
/// YAML の妥当性検査ではない。閉じ括弧の対応も見ない（超えたかどうかだけ分かれば
/// よく、不整合な括弧は後段の `loadYaml` が弾く）。
///
/// 引用符とコメントは飛ばす。⚠ **ここを省くと、本文に `[` を含む設定値
/// （投稿テンプレート等）が深さに数えられて、正しいファイルを誤って弾く。**
/// 逆に飛ばしすぎても、閾値 32 まで届く括弧列を持つ実ファイルは無いので安全側。
///
/// ⚠ **ブロックスタイルは数えない。**1 段ごとにインデントが伸びるため
/// [maxSettingsBackupBytes] が実質的な上限になっており、そこまで深くしても
/// 実時間は数十 ms に収まる（[maxSettingsBackupNestingDepth] の doc 参照）。
///
/// ## ⚠⚠ 引用符 1 個でガードが無効化されていた (#1035-A1)
///
/// 初版は `'` / `"` を**どこに現れても引用開始とみなして**閉じ引用符まで
/// 読み飛ばしていた。ところが **YAML の平文スカラーは 2 文字目以降に引用符を
/// 含められる** ——`bait: x"` も `a: don't` も**正当な YAML**。閉じが現れないと
/// **ファイル末尾まで飛び、以降の `[` を 1 つも数えない**。
///
/// 実測（yaml 3.1.3）: `bait: x"` + **250,000 段**のネスト = 500,058 バイト
/// （1MiB 以内）で、ガードは **false（素通り）**、`loadYaml` が
/// **100,690ms 同期的にメイン isolate を占有**したのち `StackOverflowError`。
/// ⚠ **#1025 が挙げた ANR / ウォッチドッグの状況がそのまま再現する。**
/// 同じ深さでも `bait: x"` を除くと正しく弾かれるので、**テストが見ていたのは
/// 素直なペイロードだけ**だった。
///
/// 塞ぎ方は 3 つ重ねてある:
///
/// 1. **引用符は「スカラーの先頭」でだけ引用開始とみなす**（[_atScalarStart]）。
///    平文スカラーの途中の `"` は引用ではない
/// 2. **引用は同じ行の中で閉じるものだけ**（[_skipQuoted]）。閉じが見つから
///    なければ弾く側へ倒す（`-1`）。閉じない引用符を持つファイルは
///    `loadYaml` でもどうせ失敗するので、**数十秒かけて失敗するより先に弾く**
///    ほうがよい
/// 3. **コメントは行頭か空白の後ろだけ**（[_atCommentStart]）
///
/// ## ⚠⚠ 1 だけでは、まだ 3 通りで抜けられた (v1.64 のリリース前レビュー)
///
/// 初版の [_atScalarStart] 相当は `-` `:` の**直後**と**すべての空白の後ろ**を
/// 「トークンの先頭」とみなしていた。どれも正当な YAML で、40 段のネストが
/// 素通りした（実測）:
///
/// - `c: [a-', [[[…]]], b-']` —— `-` の直後の `'` は平文スカラーの一部
/// - `a: x '` ↵ `c: [[[…]]]` ↵ `d: y '` —— 平文スカラーの途中の空白の後ろ。
///   単一引用は行をまたげるので、次の行の `'` まで読み飛ばしていた
/// - `c: [a-#, [[[…]]]]` —— `-` の直後の `#` はコメントではない
///
/// ⚠ **同じ行に限ったのは、ブロックスカラーの中身を引用と誤読させる迂回
/// （`a: |` ↵ `  '` ↵ `b: [[[…]]]` ↵ `c: |` ↵ `  '`）も塞ぐため。**書き出し側
/// （[_yamlString]）は改行を `\n` にエスケープした 1 行の二重引用しか書かない
/// ので、正しいファイルは同じ行で閉じる。
bool exceedsSettingsBackupNestingDepth(String yamlText) {
  var depth = 0;
  var i = 0;
  while (i < yamlText.length) {
    final c = yamlText[i];

    // ⚠ **YAML のコメントは「行頭」か「空白の後ろ」だけ。**`tag#1` / `a-#` の
    // `#` は平文スカラーの一部で、コメントではない。
    if (c == '#' && _atCommentStart(yamlText, i)) {
      while (i < yamlText.length && yamlText[i] != '\n') {
        i++;
      }
      continue;
    }

    if ((c == "'" || c == '"') && _atScalarStart(yamlText, i)) {
      final end = _skipQuoted(yamlText, i);
      if (end < 0) return true; // 閉じない引用符。弾く側へ倒す
      i = end;
      continue;
    }

    if (c == '[' || c == '{') {
      depth++;
      if (depth > maxSettingsBackupNestingDepth) return true;
    } else if (c == ']' || c == '}') {
      if (depth > 0) depth--;
    }
    i++;
  }
  return false;
}

/// [i] の引用符が「スカラーの先頭」か (#1035-A1 / v1.64 のリリース前レビュー)。
///
/// 引用スカラーが始まれるのは次の位置だけ。空白（スペース・タブ）は
/// 読み飛ばして手前の文字を見る:
///
/// - **行頭**（手前が空白だけ）
/// - **`[` `{` `,` の後ろ**（フローの要素の先頭）
/// - **`:` `-` の後ろに空白を挟んだ位置**（`a: 'x'` / `- 'x'`）。⚠ **直後は
///   違う** —— `a-'` / `a:'` の引用符は平文スカラーの一部
///
/// ⚠ **それ以外の空白の後ろは違う。**`a: x '` の `'` は平文スカラーの途中。
bool _atScalarStart(String text, int i) {
  var j = i - 1;
  while (j >= 0 && (text[j] == ' ' || text[j] == '\t')) {
    j--;
  }
  if (j < 0 || text[j] == '\n' || text[j] == '\r') return true;
  final prev = text[j];
  if (prev == '[' || prev == '{' || prev == ',') return true;
  if (prev == ':' || prev == '-') return j < i - 1; // 空白を挟んでいること
  return false;
}

/// [i] の `#` がコメントの開始か。YAML のコメントは**行頭か空白の後ろ**だけ。
bool _atCommentStart(String text, int i) {
  if (i == 0) return true;
  final prev = text[i - 1];
  return prev == ' ' || prev == '\t' || prev == '\n' || prev == '\r';
}

/// [start] から始まる引用スカラーの直後の位置。**閉じが無ければ `-1`。**
///
/// ⚠ **同じ行の中で閉じるものだけを引用とみなす**（[exceedsSettingsBackupNestingDepth]
/// の doc）。改行に当たったら閉じが無いのと同じに扱う。
int _skipQuoted(String text, int start) {
  final quote = text[start];
  var i = start + 1;
  if (quote == "'") {
    // 単一引用スカラー。`''` が閉じない形のエスケープ。
    while (i < text.length) {
      if (text[i] == '\n' || text[i] == '\r') return -1;
      if (text[i] != "'") {
        i++;
        continue;
      }
      if (i + 1 < text.length && text[i + 1] == "'") {
        i += 2;
        continue;
      }
      return i + 1;
    }
    return -1;
  }
  // 二重引用スカラー。`\` でエスケープ。
  while (i < text.length) {
    if (text[i] == '\n' || text[i] == '\r') return -1;
    if (text[i] == r'\') {
      // ⚠ `\` + 改行（行をまたぐ継続）も同じ行で閉じない扱い。2 文字飛ばしで
      // 改行を越えさせない。
      if (i + 1 < text.length && (text[i + 1] == '\n' || text[i + 1] == '\r')) {
        return -1;
      }
      i += 2;
      continue;
    }
    if (text[i] == '"') return i + 1;
    i++;
  }
  return -1;
}

/// YAML を読み込んで設定を書き戻す (#857)。
///
/// **知らないキー・型違い・端末固有キーは飛ばして続行する。**1 つの不整合で
/// 全体を捨てると、版をまたいだバックアップが丸ごと使えなくなる。
///
/// [accountStorage] は索引へ書き戻す key の残骸 secret を消すためだけに使う
/// （[AccountStorage.purgeStaleSecrets]）。省略時は実物を使う — **取り込み口が
/// 設定画面とログイン前の 2 つある**ので、呼び出し側に任せると片方だけ守られる
/// （#996 が繰り返し踏んだ「母数の取りこぼし」）。
Future<SettingsImportResult> applySettingsBackupYaml(
  SharedPreferences prefs,
  String yamlText, {
  AccountStorage? accountStorage,
}) async {
  // ⚠ **パースの前に深さを見る (#1025)。**ここを通してしまうと、例外を捕まえる
  // 前にメイン isolate が数十秒（実測で最大 65 秒）同期的に回る。Android は
  // ANR、iOS はウォッチドッグの射程。
  //
  // ⚠ **`readSettingsBackupFile` ではなくここに置く。**取り込み口は設定画面と
  // サーバー選択画面の 2 つあり、さらに将来ファイル以外から YAML が来ても
  // ここを通る。手前に置くと、その都度「両方に入れたか」を数え直すことになる。
  if (exceedsSettingsBackupNestingDepth(yamlText)) {
    throw const SettingsBackupFormatException('ファイルの構造が深すぎて読み込めませんでした');
  }

  final Object? parsed;
  try {
    parsed = loadYaml(yamlText);
  } on Exception catch (e) {
    throw SettingsBackupFormatException('ファイルを読み込めませんでした: $e');
  } on StackOverflowError {
    // ⚠ **`Error` なので `on Exception` を素通りする (#1012)。**深くネストした
    // YAML（`[[[[...]]]]`）で再帰下降パーサが刺さる。素通りすると呼び出し側の
    // 汎用 catch へ落ち、ユーザーの選択ミスが error レベルの観測になる。
    // ⚠ alias 爆弾は展開しない（`package:yaml` がノードを共有するため・実測済み）。
    throw const SettingsBackupFormatException('ファイルの構造が深すぎて読み込めませんでした');
  }
  if (parsed is! YamlMap) {
    throw const SettingsBackupFormatException('設定のバックアップファイルではありません');
  }
  final version = parsed['version'];
  if (version is! int) {
    throw const SettingsBackupFormatException('設定のバックアップファイルではありません');
  }
  if (version > settingsBackupFormatVersion) {
    throw SettingsBackupFormatException(
      'このファイルは新しい版の capsicum で書き出されています（版 $version）。'
      'capsicum を更新してから読み込んでください。',
    );
  }
  final settings = parsed['settings'];
  if (settings is! YamlMap) {
    throw const SettingsBackupFormatException('設定が入っていません');
  }

  final byKey = {for (final s in exportableSettings) s.key: s};
  final applied = <String>[];
  final skipped = <String, String>{};
  final addedAccountKeys = await _mergeAccounts(
    prefs,
    parsed['accounts'],
    skipped,
    accountStorage ?? AccountStorage(),
  );
  // ⚠ **アカウントのマージより後に呼ぶ (#1119)。**取り込み先の判定に「このファイル
  // で足したアカウント」も含める必要がある（移行では索引ごと空の端末に入る）。
  applied.addAll(
    await _mergeAccountSettings(prefs, parsed['account_settings'], skipped),
  );
  // ⚠ これもアカウントのマージより後 (#1101)。カラムが指すアカウントの照合に、
  // このファイルで足したぶんを含める必要がある。
  final columnIds = await _mergeDeckColumns(
    prefs,
    parsed[deckColumnsBackupKey],
    skipped,
  );
  if (columnIds != null) applied.add(deckColumnsBackupKey);
  // ⚠ カラムの取り込みより後 (#1317)。ロックの id は、取り込んだ列に実在する
  // ものだけを残す。
  applied.addAll(
    await _mergeDeckLockedColumns(
      prefs,
      parsed[deckLockedColumnsBackupKey],
      columnIds,
      skipped,
    ),
  );

  for (final entry in settings.nodes.entries) {
    final key = entry.key.toString();
    final value = entry.value.value;
    if (deviceLocalKeys.contains(key)) {
      skipped[key] = 'この端末固有の設定のため取り込みません';
      continue;
    }
    if (accountScopedKeys.contains(key)) {
      skipped[key] = 'アカウントごとの設定のため取り込みません';
      continue;
    }
    final setting = byKey[key];
    if (setting == null) {
      skipped[key] = '不明な設定です';
      continue;
    }
    final rejected = await _writeValue(prefs, setting, value);
    if (rejected != null) {
      skipped[key] = rejected;
      continue;
    }
    applied.add(key);
  }
  return SettingsImportResult(
    applied: applied,
    skipped: skipped,
    addedAccountKeys: addedAccountKeys,
  );
}

/// バックアップの `deck_columns:` を取り込む (#1101)。返り値は**書き込んだ列の
/// カラムの id**で、書き込まなかったら null（ロックの取り込みが使う・#1317）。
///
/// ⚠⚠ **索引にあるアカウントを指すカラムだけ取り込む**（`docs/deck-ui-plan.md`
/// 未決事項 5-1 の決着）。索引にあるアカウントは、トークンが無くても
/// **「未接続」として一覧に並ぶ**（#967 / #1001）ので、**カラムは残してよい** ——
/// ログインし直すとそのカラムが動き出す。**新しい概念（プレースホルダ）を
/// 発明しない**のが決着の要点。
///
/// ⚠ 索引にも無いアカウント（手編集・自分で削除した）を指すカラムは取り込まない。
/// 残しても `DeckColumnUnavailable` すら出せず、消す導線も無いカラムになる。
///
/// ⚠ **落ちたぶんは件数だけを 1 行にまとめる**（[_mergeAccountSettings] と同じ。
/// アカウント名を `skipped` のキーにすると、**ファイル由来の文字列**が画面へ出る）。
///
/// ⚠⚠ **1 行も残らなければ何も書かない。**手元の列を空にしてしまうと、
/// 「取り込んだら自分のデッキが消えた」になる。取り込めなかったことは理由で伝える。
Future<Set<String>?> _mergeDeckColumns(
  SharedPreferences prefs,
  Object? node,
  Map<String, String> skipped,
) async {
  if (node == null) return null;
  if (node is! YamlList) {
    skipped[deckColumnsBackupKey] = 'デッキの構成が読めませんでした';
    return null;
  }
  if (node.length > maxBackupDeckColumns) {
    skipped[deckColumnsBackupKey] = 'デッキのカラムが多すぎます（$maxBackupDeckColumns 件まで）';
    return null;
  }

  // ⚠ 索引は _mergeAccounts のマージ後を読む。突き合わせは正規形どうしで。
  final known = readAccountKeysForBackup(
    prefs,
  ).map(_canonicalAccountKey).whereType<String>().toSet();

  final lines = <String>[];
  final seenIds = <String>{};
  var unknownAccounts = 0;
  var rejected = 0;
  for (final raw in node) {
    if (raw is! String) {
      rejected++;
      continue;
    }
    final column = DeckColumn.deserialize(raw);
    if (column == null) {
      rejected++;
      continue;
    }
    if (!known.contains(column.account.toStorageKey())) {
      unknownAccounts++;
      continue;
    }
    // ⚠ id が重複した列を書かない。並べ替え・削除がどちらを指すか決まらなくなる
    // （`DeckColumnsNotifier.build` も読み込み時に同じ判定で捨てている）。
    if (!seenIds.add(column.id)) {
      rejected++;
      continue;
    }
    // ⚠ 行をそのまま写さず、読み直した形で書く（手編集の揺れを持ち込まない）。
    lines.add(column.serialize());
  }

  final reasons = <String>[
    if (unknownAccounts > 0) '$unknownAccounts 件はこの端末に無いアカウントのカラムでした',
    if (rejected > 0) '$rejected 件はカラムの形式が合いませんでした',
  ];
  if (lines.isEmpty) {
    if (reasons.isNotEmpty) skipped[deckColumnsBackupKey] = reasons.join(' / ');
    return null;
  }
  if (reasons.isNotEmpty) skipped[deckColumnsBackupKey] = reasons.join(' / ');
  // ⚠ setter の戻り値を捨てない（[_writeValue] と同じ理由）。書けていないのに
  // ロックだけ取り込むと、手元の列に無い id を書くことになる。
  if (!await prefs.setStringList(deckColumnsBackupKey, lines)) {
    skipped[deckColumnsBackupKey] = 'デッキの構成を保存できませんでした';
    return null;
  }
  return seenIds;
}

/// バックアップの `deck_locked_columns:` を取り込む (#1317)。返り値は書き込んだ
/// SharedPreferences キー。
///
/// [columnIds] は**このファイルから取り込んだ列**の id（[_mergeDeckColumns] の
/// 返り値）。null なら列を取り込んでいないので、ロックも取り込まない。
///
/// ⚠⚠ **列を取り込んだら、ロックは必ずファイルの内容で置き換える**（節が無ければ
/// 消す）。列は丸ごと置き換わったので、手元に残っているロックは前の列の id を
/// 指している。
Future<List<String>> _mergeDeckLockedColumns(
  SharedPreferences prefs,
  Object? node,
  Set<String>? columnIds,
  Map<String, String> skipped,
) async {
  if (columnIds == null) {
    if (node != null) {
      skipped[deckLockedColumnsBackupKey] = 'デッキの構成を取り込まなかったため、ロックも取り込みません';
    }
    return const [];
  }
  final ids = <String>[];
  if (node != null) {
    if (node is! YamlList) {
      skipped[deckLockedColumnsBackupKey] = 'ロックしたカラムが読めませんでした';
    } else {
      var dropped = 0;
      for (final raw in node) {
        if (raw is String && columnIds.contains(raw) && !ids.contains(raw)) {
          ids.add(raw);
        } else {
          dropped++;
        }
      }
      if (dropped > 0) {
        skipped[deckLockedColumnsBackupKey] = '$dropped 件は取り込んだカラムに無いロックでした';
      }
    }
  }
  if (ids.isEmpty) {
    await prefs.remove(deckLockedColumnsBackupKey);
    return const [];
  }
  if (!await prefs.setStringList(deckLockedColumnsBackupKey, ids)) {
    skipped[deckLockedColumnsBackupKey] = 'ロックしたカラムを保存できませんでした';
    return const [];
  }
  return [deckLockedColumnsBackupKey];
}

/// バックアップの `account_settings:` を取り込む (#1119)。返り値は書き込んだ
/// SharedPreferences キー（[SettingsImportResult.applied] へ積む）。
///
/// ⚠⚠ **索引にあるアカウントのぶんだけ取り込む。**索引に無いアカウントの設定を
/// 書くと、**画面から触れない設定が SharedPreferences に溜まる**（そのアカウントは
/// 一覧に出ないので、消す導線も無い）。手編集されたファイルが持ち込みうるので、
/// ここで止める。⚠ **アカウントを作る側には回さない** —— 索引を増やすのは
/// [_mergeAccounts] の仕事で、上限（[maxBackupAccounts]）も残骸 secret の掃除も
/// あちらが持っている。
///
/// ⚠ **落ちたぶんは件数だけを 1 行にまとめる。**アカウント別に理由を積むと、
/// `skipped` のキーが**ファイル由来の文字列**（＝任意の入力）になる。#1012 で
/// 「キー名の側から素通し」を塞いだのと同じ穴を開け直すことになるので、キーは
/// 定数 `account_settings` に固定する。
Future<List<String>> _mergeAccountSettings(
  SharedPreferences prefs,
  Object? node,
  Map<String, String> skipped,
) async {
  if (node == null) return const [];
  if (node is! YamlMap) {
    skipped['account_settings'] = 'アカウント別の設定が読めませんでした';
    return const [];
  }

  // ⚠ 索引は _mergeAccounts のマージ後の状態を読む（このファイルで足したぶんを
  // 含める）。突き合わせは正規形どうしで行う（#1011 と同じ理由）。
  final known = readAccountKeysForBackup(
    prefs,
  ).map(_canonicalAccountKey).whereType<String>().toSet();
  final byYamlKey = {for (final s in accountScopedSettings) s.yamlKey: s};

  final applied = <String>[];
  var unknownAccounts = 0;
  var rejected = 0;
  // ⚠ **書けなかったぶんを「形式が合わない」に混ぜない (#1144)。**setter
  // が false を返す（ストレージ逼迫等）と全件がここに来るのに、以前は
  // 「形式が合いませんでした」と出ていた。利用者はファイルを疑う。
  var writeFailures = 0;
  for (final entry in node.nodes.entries) {
    final rawAccount = entry.key.toString();
    final account = _canonicalAccountKey(rawAccount);
    if (account == null || !known.contains(account)) {
      unknownAccounts++;
      continue;
    }
    final values = entry.value;
    if (values is! YamlMap) {
      rejected++;
      continue;
    }
    for (final setting in values.nodes.entries) {
      final scoped = byYamlKey[setting.key.toString()];
      if (scoped == null) {
        rejected++;
        continue;
      }
      // ⚠⚠ **保存キーは正規形で組む。**以前は「索引に入っている生の key で
      // 組む」としていたが前提が逆だった —— 画面が読むのは
      // `account.key.toStorageKey()`＝**正規形**（`account_settings_screen.dart`
      // ほか。`Account.key` は `AccountKey.fromStorageKey(索引)` 由来）。生の key
      // で書くと、非正規形の端末から移行したとき**誰も読まないキーへ書いて
      // 「取り込みました」と報告する**。索引が既に正規形なら no-op。
      final storageKey = scoped.storageKeyFor(account);
      final outcome = await _writeAccountValue(
        prefs,
        scoped,
        storageKey,
        setting.value.value,
      );
      switch (outcome) {
        case _AccountWrite.written:
          break;
        case _AccountWrite.writeFailed:
          writeFailures++;
          continue;
        case _AccountWrite.typeMismatch:
          rejected++;
          continue;
      }
      // ⚠ ホストで引く設定は、同じサーバーのアカウントが同じキーへ書く。
      // 件数を水増ししない。
      if (!applied.contains(storageKey)) applied.add(storageKey);
    }
  }

  final reasons = <String>[
    if (unknownAccounts > 0) '$unknownAccounts 件はこの端末に無いアカウントの設定でした',
    if (rejected > 0) '$rejected 件は設定の形式が合いませんでした',
    if (writeFailures > 0) '$writeFailures 件は端末に保存できませんでした',
  ];
  if (reasons.isNotEmpty) skipped['account_settings'] = reasons.join(' / ');
  return applied;
}

/// [_writeAccountValue] の結果 (#1166)。
///
/// ⚠ **表示文言で数え分けない。**以前は理由を文字列で返し、呼ぶ側が
/// 「書けなかった」の文言と一致するかで数え分けていた。ここの理由は画面に
/// 出ない（出るのは件数だけ）ので、文言を持つ意味も無かった。
enum _AccountWrite { written, typeMismatch, writeFailed }

/// アカウント別設定 1 件を書く (#1119)。
///
/// ⚠ **setter の戻り値を捨てない**（[_writeValue] と同じ理由）。
Future<_AccountWrite> _writeAccountValue(
  SharedPreferences prefs,
  AccountScopedSetting setting,
  String storageKey,
  Object? value,
) async {
  const typeMismatch = _AccountWrite.typeMismatch;
  const writeFailed = _AccountWrite.writeFailed;
  switch (setting.type) {
    case BackupValueType.boolean:
      if (value is! bool) return typeMismatch;
      if (!await prefs.setBool(storageKey, value)) return writeFailed;
    case BackupValueType.integer:
      // ⚠ **`num` ではなく `int` を要求する。**`setInt` で書かれる値なので、
      // 小数を丸めて通すと「書いた値と読める値が違う」状態を作る。
      if (value is! int) return typeMismatch;
      if (!await prefs.setInt(storageKey, value)) return writeFailed;
    case BackupValueType.number:
      if (value is! num) return typeMismatch;
      final number = value.toDouble();
      if (!number.isFinite) return typeMismatch;
      if (!await prefs.setDouble(storageKey, number)) return writeFailed;
    case BackupValueType.text:
      if (value is! String) return typeMismatch;
      if (!await prefs.setString(storageKey, value)) return writeFailed;
    case BackupValueType.textList:
      if (value is! List) return typeMismatch;
      if (value.any((e) => e is! String)) return typeMismatch;
      final ok = await prefs.setStringList(storageKey, [
        for (final e in value) e as String,
      ]);
      if (!ok) return writeFailed;
  }
  return _AccountWrite.written;
}

/// バックアップの `accounts:` を索引へ**マージ**する (#1001)。返り値は新しく
/// 足したアカウントの storage key。
///
/// ⚠ **既存のアカウントを消さない。**移行先に既にアカウントが居ることがあり、
/// 置き換えると「読み込んだら手元のアカウントが消えた」になる。既にある key は
/// 何もしない（重複させない）。
///
/// ⚠ **secret は増やさない。**索引だけが増えるので、足したアカウントは
/// 「未接続」として並ぶ（#967）。ログインし直すとトークンが入って復帰する。
///
/// ⚠⚠ **ただし「触らない」では不変条件が成り立たない (#1012)。**
/// [AccountStorage.removeAccount] は secret の delete に失敗しても索引を消すの
/// で、削除前のバックアップを取り込むと**索引だけが復活して残骸トークンと再会
/// する**。次回起動の `restoreSessions` がそれで probe に成功し、削除したはずの
/// アカウントが完全ログイン状態で戻る。書き戻す key の残骸は
/// [AccountStorage.purgeStaleSecrets] で必ず消す。
///
/// 壊れた要素は黙って捨てず [skipped] に理由を積む。ファイル全体を捨てないのは
/// 設定側と同じ方針。
Future<List<String>> _mergeAccounts(
  SharedPreferences prefs,
  Object? node,
  Map<String, String> skipped,
  AccountStorage accountStorage,
) async {
  if (node == null) return const [];
  if (node is! YamlList) {
    skipped['accounts'] = 'アカウントの一覧が読めませんでした';
    return const [];
  }
  if (node.length > maxBackupAccounts) {
    skipped['accounts'] = 'アカウントの一覧が多すぎます（$maxBackupAccounts 件まで）。取り込みませんでした';
    return const [];
  }

  final existing = readAccountKeysForBackup(prefs);
  final merged = [...existing];
  // ⚠ **突き合わせは正規形どうしで (#1011)。**取り込む側は正規形なのに、索引側は
  // 生のまま（`readAccountKeysForBackup` は parse できるかを見るだけ）だったので、
  // 索引に非正規形が入っている端末では `contains` が外れて**同じアカウントが 2 行
  // に割れる**。ホストを大文字混じりで打って作ったアカウントで踏む。
  // ⚠ **索引そのものは直さない。**`secret_<key>` は生の key で引くので、ここで
  // 書き換えるとトークンとの対応が切れる。比較用の集合だけ正規形にする。
  final canonical = existing
      .map(_canonicalAccountKey)
      .whereType<String>()
      .toSet();
  final added = <String>[];
  var invalid = 0;
  for (final entry in node) {
    // ⚠ **正規形にしてから入れる。**非正規形のまま保存すると、接続し直した後に
    // 同じアカウントが 2 行（トークンあり / 未接続）に割れる。
    final key = entry is String ? _canonicalAccountKey(entry) : null;
    if (key == null) {
      invalid++;
      continue;
    }
    if (!canonical.add(key)) continue;
    merged.add(key);
    added.add(key);
  }
  final reasons = <String>[if (invalid > 0) '$invalid 件のアカウントを読み取れませんでした'];
  if (added.isEmpty) {
    if (reasons.isNotEmpty) skipped['accounts'] = reasons.join(' / ');
    return const [];
  }

  // ⚠ **索引を書く前に残骸を消す (#1012)。** 順序を逆にすると、purge が落ちた
  // 瞬間に「索引はあるが残骸トークンも生きている」状態が残る。
  //
  // ⚠⚠ **消しきれなかったアカウントは書き戻さない。** #621 の非 op delete は
  // まさにここで空振りするので、構わず索引を書くと**この修正が塞ごうとして
  // いる状態がそのまま完成する**。取り込めなかったことは理由つきで返し、
  // ユーザーには「ログインし直す」という手が残る（索引が無くても
  // 「アカウントを追加」から入れる）。
  final unresolved = (await accountStorage.purgeStaleSecrets(added)).toSet();
  if (unresolved.isNotEmpty) {
    added.removeWhere(unresolved.contains);
    merged.removeWhere(unresolved.contains);
    // ⚠ **「残っている」と言い切らない (#1020)。**secure storage を確認でき
    // なかったぶんもここへ来る（plugin 未登録＝register race）。断定すると、
    // 実際には残骸が無い端末で「古い認証情報が残っている」と嘘を伝える。
    reasons.add(
      '${unresolved.length} 件のアカウントは、この端末に古い認証情報が残っている'
      'か確認できなかったため取り込みませんでした',
    );
  }
  if (reasons.isNotEmpty) skipped['accounts'] = reasons.join(' / ');
  if (added.isEmpty) return const [];

  // ⚠ setString は失敗しても throw せず false を返す（AccountStorage と同じ罠）。
  // 失敗を成功として報告すると「読み込んだのに増えていない」が無言になる。
  final ok = await prefs.setString(
    AccountStorage.accountListKey,
    jsonEncode(merged),
  );
  if (!ok) {
    skipped['accounts'] = 'アカウントの一覧を保存できませんでした';
    return const [];
  }
  return added;
}

Object? _readValue(SharedPreferences prefs, BackupSetting setting) =>
    switch (setting.type) {
      BackupValueType.boolean => prefs.getBool(setting.key),
      BackupValueType.number => prefs.getDouble(setting.key),
      BackupValueType.integer => prefs.getInt(setting.key),
      BackupValueType.text => prefs.getString(setting.key),
      BackupValueType.textList => prefs.getStringList(setting.key),
    };

/// 書き込めたら null。書き込まなかったときは [SettingsImportResult.skipped] へ
/// 載せる理由を返す。
///
/// ⚠ **setter の戻り値を捨てない（v1.60 リリース前レビュー）。**`SharedPreferences`
/// の setter は失敗しても throw せず `false` を返す。捨てると `applied` に積まれ、
/// 画面には「N 件の設定を読み込みました」が出るのに再起動すると元のまま、という
/// 無言の部分失敗になる。同じ罠を [_mergeAccounts] は潰してあるのに、設定本体
/// だけが素通しだった。
Future<String?> _writeValue(
  SharedPreferences prefs,
  BackupSetting setting,
  Object? value,
) async {
  const typeMismatch = '値の形式が設定と合いません';
  const writeFailed = '設定を保存できませんでした';
  switch (setting.type) {
    case BackupValueType.boolean:
      if (value is! bool) return typeMismatch;
      if (!await prefs.setBool(setting.key, value)) return writeFailed;
    case BackupValueType.integer:
      // ⚠ `setInt` で書かれる値。小数を丸めて通すと「書いた値と読める値が違う」
      // 状態を作るので、`int` を要求する（[_writeAccountValue] と同じ判断）。
      if (value is! int) return typeMismatch;
      if (!await prefs.setInt(setting.key, value)) return writeFailed;
    case BackupValueType.number:
      // YAML の `1` は int になる。整数で書かれた倍率を弾かない。
      if (value is! num) return typeMismatch;
      final number = value.toDouble();
      // YAML の `.nan` / `.inf` は double として通る。NaN は大小比較が
      // どちらも false になり範囲チェックをすり抜けるので、先に落とす。
      if (!number.isFinite) return typeMismatch;
      final min = setting.min;
      final max = setting.max;
      if ((min != null && number < min) || (max != null && number > max)) {
        return '設定できる範囲（$min〜$max）を外れています';
      }
      if (!await prefs.setDouble(setting.key, number)) return writeFailed;
    case BackupValueType.text:
      if (value is! String) return typeMismatch;
      if (!await prefs.setString(setting.key, value)) return writeFailed;
    case BackupValueType.textList:
      if (value is! List) return typeMismatch;
      if (value.any((e) => e is! String)) return typeMismatch;
      final ok = await prefs.setStringList(setting.key, [
        for (final e in value) e as String,
      ]);
      if (!ok) return writeFailed;
  }
  return null;
}

/// YAML の二重引用符スカラーとして書く。
///
/// 設定値にはフォント名・テンプレート履歴など任意の文字列が入りうるので、
/// 素の値をそのまま置かない（`:` や `#` を含むと壊れる）。
String _yamlString(String value) {
  final escaped = value
      .replaceAll('\\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('\n', r'\n')
      .replaceAll('\r', r'\r')
      .replaceAll('\t', r'\t');
  return '"$escaped"';
}
