/// 通常の HTTP リクエストの接続タイムアウト。
const kNetworkConnectTimeout = Duration(seconds: 5);

/// 通常の HTTP リクエストの受信タイムアウト。
const kNetworkReceiveTimeout = Duration(seconds: 5);

/// capsicum-relay（国外ホスト）向けの接続タイムアウト。
/// 標準より長めに取っているのはコールドスタート・TLS ハンドシェイクの分。
const kPushRelayConnectTimeout = Duration(seconds: 10);

/// capsicum-relay 向けの受信タイムアウト。
const kPushRelayReceiveTimeout = Duration(seconds: 10);

/// 利用権の発行（`POST /entitlements`）だけの受信タイムアウト。
///
/// ⚠⚠ **relay がストアへ問い合わせる上限より長く取る。**relay は応答の前に
/// ストアを引き（Apple は本番 → サンドボックスの順で、それぞれ最大 15 秒）、
/// その間は前景の枠（既定で 1 本）を握っている。既定の 10 秒で諦めると、
/// **送り直した自分の要求が、まだ走っている自分の 1 本目に枠を取られて断られる**
/// （2 回目の差分レビュー・2026-10-06）。待てば 1 本目が答えを持って帰る。
const kRelayEntitlementIssueReceiveTimeout = Duration(seconds: 35);

/// APNs / FCM のデバイストークン到着待ち（初回 subscribe 直後）。
const kDeviceTokenWait = Duration(seconds: 10);

/// secure storage（Keychain / libsecret / EncryptedSharedPreferences）1 回ぶんの
/// 読み取りに待つ上限 (#1085)。
///
/// ⚠⚠ **上限が無いと「返ってこない」を検出できない。**Linux の
/// flutter_secure_storage は libsecret → D-Bus `org.freedesktop.secrets` に
/// 落ちるので、**gnome-keyring が死んでいると応答が返らない**。呼び出し側は
/// どこも `try`/`catch` で囲んであるが、**ハングは例外ではないので catch され
/// ない**。実際に「真っ黒なウインドウのまま無反応」というユーザー報告になった。
///
/// 5 秒は「正常なら数ミリ秒で返る」ことに対して桁で余裕を取った値。長くすると
/// 起動が単に遅くなるだけで、得られるものが無い。
const kSecureStorageReadTimeout = Duration(seconds: 5);

/// secure storage の**書き込み / 削除**の上限 (#1117-C)。
///
/// ⚠⚠ **読み取りだけ守っても足りない。**`flutter_secure_storage_linux` は write /
/// delete も**メソッドチャネルのハンドラ内で同期に**呼ぶので、キーリングが応答
/// しなければ読み取りと同じようにプラットフォームスレッドが止まる。案内カードが
/// 出ている画面から「削除」「再ログイン」を押した人がそこに落ちる。
///
/// ⚠ **読み取りより短くしない。**書き込みは item の作成を伴い、正常時でも読み取り
/// より時間がかかりうる。判断材料が無いので同じ 5 秒に揃える。
const kSecureStorageWriteTimeout = kSecureStorageReadTimeout;

/// サーバーメタデータの鮮度 TTL。バージョン表示 (#774) とモロヘイヤ機能フラグ
/// (#775) は起動時に一度きり probe した値を保持するため、この期間を超えたら
/// 取り直す。ServerMetadataCache の成功キャッシュと AccountManagerNotifier の
/// モロヘイヤ自動再検出で同一の鮮度を共用する (#828)。
const kServerMetadataFreshnessTtl = Duration(hours: 1);

/// 現在アカウントのプロフィール (`User`) の鮮度 TTL (#1185)。Mastodon の
/// `source.privacy`（既定の公開範囲）は起動時の `getMyself()` が読んだ値を保持
/// するため、この期間を超えたら取り直す。
///
/// ⚠⚠ **[kServerMetadataFreshnessTtl]（1 時間）は当てられない。**サーバーの
/// ソフトウェア版は月単位でしか動かないが、**既定の公開範囲は利用者がいつでも
/// 変えられる**。しかも実害の形は「WebUI で変えて capsicum に戻る」＝復帰の
/// 直前に変わるので、1 時間では取りこぼす。
///
/// ⚠ **0 にはできない。**デスクトップは**ウィンドウのフォーカスを取り戻すたび**
/// に `AppLifecycleState.resumed` が来る（`inactive` が「前面に無いが可視」の
/// 意味）ため、TTL を外すと alt-tab のたびに 1 往復する。
const kUserProfileFreshnessTtl = Duration(minutes: 1);

/// アプリ全体で使用する定数。
class AppConstants {
  static const appName = 'capsicum';
  static const callbackUrlScheme = 'capsicum';

  /// macOS / Linux / Windows 用: OAuth callback を受ける localhost ポート
  /// (#382 / #489 / #423)。デスクトップ 3 OS でシステムブラウザ + 自前 HTTP
  /// サーバ (`flutter_web_auth_2` の server impl) 経路に統一する。動機は:
  /// - Linux: `desktop_webview_window` の GLX 系 native crash (#489 / #496)
  /// - Windows: MSIX に `flutter_web_auth_2` の native plugin が含まれない (#423)
  /// - macOS: 外部パスワードマネージャ (Bitwarden / 1Password) 連携 + macOS
  ///   Keychain 依存の沼 (#327) 軽減 (#382)
  ///
  /// Mastodon は createApplication 時に redirect_uri を完全一致登録するため、
  /// ポートは固定する必要がある。macOS Mac App Store ビルドは Sandbox 下で
  /// `HttpServer.bind` が成立するために Release.entitlements に
  /// `com.apple.security.network.server` が必要。
  static const localhostOAuthPort = 7099;
  static const localhostOAuthCallbackUrl =
      'http://localhost:$localhostOAuthPort/oauth/callback';

  /// カスタムスキーム経由の OAuth redirect URI。
  /// iOS (ASWebAuthenticationSession) で使う。
  /// macOS / Linux / Windows / Android は localhost callback
  /// (`localhostOAuthCallbackUrl`) を使うため、どちらを採用するかは
  /// 呼び出し側 (login_screen) で判定する。
  static const customSchemeOAuthCallbackUrl = '$callbackUrlScheme://oauth';

  /// Android のループバック OAuth (#276) で、ブラウザの callback ページから
  /// アプリを前面へ戻すための専用カスタムスキーム URL。capsicum の
  /// `localhost` HTTP サーバが認可コードを受領した後、callback ページが
  /// この URL へ遷移して MainActivity を前面に復帰させる（background activity
  /// start 制限を受けない＝フォアグラウンドのブラウザが起動する経路）。
  /// AndroidManifest の MainActivity intent-filter と一致させること。
  static const androidOAuthReturnUrl = 'capsicumauth://complete';

  static final websiteUrl = Uri.parse('https://capsicum.shrieker.net');
  static final presetServersUrl = Uri.parse(
    'https://capsicum.shrieker.net/preset-servers/',
  );
  static final contactUrl = Uri.parse('https://contact.capsicum.shrieker.net');

  /// [contactUrl] を開く、ドロワーとメニューの項目名 (#1478)。登録なしで使える。
  static const feedbackLabel = '要望・不具合を送る';
  static final communityUrl = Uri.parse('https://pf.korako.me/c/capsicum');
  static final termsUrl = Uri.parse('https://capsicum.shrieker.net/terms');
  static final privacyPolicyUrl = Uri.parse(
    'https://capsicum.shrieker.net/privacy-policy',
  );

  /// 特定商取引法に基づく表記 (#428 C-1/C-3 確定: 法人名義 有限会社ビーショック)。
  /// capsicum-site の法人名義ページを参照する。最終的な URL の整備 (ページ
  /// 配置 / 法定住所表示 / 連絡先メール) は pooza が capsicum-site 側で行う。
  static final tokushohoUrl = Uri.parse(
    'https://capsicum.shrieker.net/tokushoho',
  );

  /// Web での支援先 (#893)。ストア IAP が存在しない Linux 版で使う。
  ///
  /// **ストア版（App Store / Google Play / Microsoft Store）では出さない。**
  /// 各ストアがアプリ内から外部決済・寄付へ誘導することを制限しており、IAP と
  /// 並べるとリジェクト要因になりうるため。出し分けは
  /// `supporterPurchaseHasBackend`（＝課金 backend の有無）で行う。
  static final patreonUrl = Uri.parse(
    'https://www.patreon.com/c/u93719112/about',
  );
  static final liberapayUrl = Uri.parse('https://liberapay.com/pooza/');

  /// サポーター（投げ銭）UI のアイコン (#428)。ハートではなく capsicum の
  /// とうがらしを使う。設定エントリ・投げ銭画面・サポーターバッジで共用する。
  static const supporterIconAsset = 'assets/images/capsicum_icon.webp';

  // 外部サービス
  static const notestockBaseUrl = 'https://notestock.osa-p.net';
  static final notestockUrl = Uri.parse(notestockBaseUrl);

  // Twemoji CDN
  static const twemojiBaseUrl =
      'https://cdn.jsdelivr.net/gh/twitter/twemoji@latest/assets/72x72';

  /// Unicode 絵文字文字列から Twemoji CDN の PNG URL を構築する（#903）。
  ///
  /// variation selector は presentation 指定であってグリフを変えないため、
  /// text presentation（U+FE0E）・emoji presentation（U+FE0F）の両方を
  /// codepoint 列から除去する。片方だけ除去すると `.../XXXX-fe0e.png` の
  /// ような存在しないファイル名になり 404 → 生グリフへ fallback してしまう。
  static String twemojiUrl(String emoji) {
    final codepoints = emoji.runes
        .where((r) => r != 0xFE0F && r != 0xFE0E) // strip variation selectors
        .map((r) => r.toRadixString(16))
        .join('-');
    return '$twemojiBaseUrl/$codepoints.png';
  }

  /// リアクションチップ等で絵文字画像を出せないとき、生テキスト（ショートコード
  /// や生グリフ）へ落とす際の文字倍率 (#924)。以前は post_tile=0.7 /
  /// announcement_tile=0.8 / chat_reaction_bar=1.0 と 3 種に散らばっていたので
  /// 1 箇所へ統一した（#852 の横展開で生じた揺れ）。チップに収まるよう本文より
  /// 小さめにしている。
  ///
  /// ⚠ **当て先は「画像を出そうとして出せなかった」経路だけ**（`Image.network`
  /// の `errorBuilder` と、ショートコードの URL を解決できなかったとき）。
  /// Unicode 絵文字をそのまま `Text` で描く経路は fallback ではなく通常表示
  /// なので、隣に並ぶ画像（`height: emojiSize`）と揃うよう等倍で描く。
  /// v1.56 のリリース前レビューで、この統一を通常表示にも当ててしまい
  /// メッセージのリアクションが 3 割縮んでいたのを検出した。
  static const emojiFallbackTextScale = 0.7;
}

/// サーバーが受け付ける入力長の上限 (#1012)。
///
/// ⚠ **client 側で止めないと「失敗しました」の 1 行しか出ない。**超過すると
/// Mastodon / Misskey とも 400 / 422 で断るが、本文は画面に出していないので
/// ユーザーには理由が分からず、書いた文章もそのまま失われる。
///
/// ⚠ **Mastodon と Misskey の小さいほうに合わせる。**ただし**切り詰めない欄では
/// 通用しない** — 上限に余裕がある側の入力を黙って削るか、余裕の無い側で超過を
/// 通してサーバーに断らせるかの二択になる。その欄はサーバーごとの実値を採る
/// （[InputLimits.attachmentDescriptionFor]）。
///
/// ⚠⚠ **値は稼働中のサーバー実装で確かめること。**#1012 で入れた初版は
/// `reportComment` に**画像 ALT の定数を取り違えて**書いており、どちらの
/// サーバーの制約でもない値で 488 文字ぶん余計に切っていた（v1.60 の
/// リリース前レビューで検出）。フォークは `~/repos/mastodon` /
/// `~/repos/misskey` にあり、これが本番で動いているものそのもの。
class InputLimits {
  /// 通報の理由。Misskey `users/report-abuse` の `comment` は **2048**
  /// (`report-abuse.ts`)、Mastodon の `Report::COMMENT_SIZE_LIMIT` は
  /// **1000** (`app/models/report.rb`)。小さいほうを採る。
  static const reportComment = 1000;

  /// メディアの説明（ALT）。Misskey は `DB_MAX_IMAGE_COMMENT_LENGTH` = **512**
  /// (`const.ts`)、Mastodon は `MAX_DESCRIPTION_LENGTH` = **10000**。
  ///
  /// ⚠ **既存の ALT を切り詰める用途に使わない。**Mastodon 側は 1 万字まで
  /// 許すので、Web UI で書いた 512 超の ALT が普通に存在する。編集ダイアログで
  /// `maxLength` を素で当てると**最初の 1 打鍵で切り詰められ、本人の ALT が
  /// 消える**。入力欄では [MaxLengthEnforcement.none] で「数えるが切らない」
  /// 形にし、超過している間は確定ボタンを塞ぐ（#121 の導線が出た瞬間に踏む）。
  ///
  /// ⚠⚠ **小さいほうに寄せるのは、切らないことと両立しない（Codex P2 /
  /// PR #1023）。**初版は「アダプタごとに出し分けるとダイアログが backend を
  /// 知る必要が出る」として 512 に寄せたが、切らない方針にした結果
  /// **Misskey で 512 超を入力して保存でき、400 で落ちる**形になっていた。
  /// 上限そのものをサーバーに合わせる（呼び出し側は `currentAdapterProvider`
  /// を既に読んでいる）。
  static int attachmentDescriptionFor({required bool isMastodon}) =>
      isMastodon ? 10000 : 512;
}

/// 投稿アクションの失敗報告で使う phase タグ (#976)。
///
/// ⚠ **既定値をファイルごとに直書きしない。**#924 で phase を引数化したものの、
/// `post_actions` / `post_tile` / `notification_tile` / `post_touch_action_row`
/// の 4 ファイルが同じリテラルを既定値として抱えたままだった。タグ名を直すと
/// Sentry 上で新旧が混在するので、綴りは 1 箇所で持つ。
///
/// ⚠⚠ **`phase` は「操作の種類」を表す軸で、導線は名乗らない。**同じ操作が
/// アクションシート・タッチ操作行・通知タイルの 3 導線から実行されるため、
/// 導線名（`touch_action` 等）を値にすると**同じ失敗が別系列に散って母数が
/// 取れなくなる**。規約の正本は `describePostActionError` の doc。
///
/// ⚠ **[post] も含めてここで持つ (#1027-D)。**リアクションの 2 つだけを
/// 定数化して `'post_action'` は 7 箇所へ直書きのままだった（`post_tile` ×3 /
/// `cross_account_boost` / `post_actions` ×3）。**部分的な集約はいちばん
/// 悪い** — 「定数がある」と見えるので、次に足す人は直書き側を真似する。
class ReactionPhase {
  /// 投稿アクション（お気に入り / ブースト / ブックマーク / ピン留め /
  /// 取り消し / タグ変更 / 別垢ブースト等）。
  static const post = 'post_action';
  static const add = 'reaction_add';
  static const remove = 'reaction_remove';
}

/// スタンプ素材（画像オーバーレイ）の受け入れ上限 (#953-2)。
///
/// ⚠ **`k` 付きトップレベル定数はこのファイルへ集める (#976)。**これらだけ
/// `service/sticker_source.dart` に置かれていて、置き場の規約から外れていた。
class StickerLimits {
  /// 受け入れるレスポンスボディの上限バイト数。
  ///
  /// 素材の供給元はサーバー由来の任意 URL（`CustomEmoji.url`）で、**サイズを
  /// こちらで保証できない**。プリセット 3 サーバーの実データで最大が 1MB 弱
  /// （アニメーション webp）なので、桁 1 つぶんの余裕を見て 8MB。カスタム絵文字
  /// は一覧に並べて使うものなので、これを超える素材は運用上そもそも成立しない。
  static const maxBytes = 8 * 1024 * 1024;

  /// デコードする最大高さ（px）。
  ///
  /// スタンプは元画像の高さに対する比率（既定 0.2）で描かれるので、素材が元画像
  /// より高精細でも使い道がない。書き出し先はプリセット上限の 4K 級を想定し、
  /// その 1/2 を上限にしておけば拡大しても粗が出ない。
  static const maxDecodeHeight = 2048;
}

/// 端末の画像をレイヤとして重ねるときの受け入れ上限 (#1178)。
///
/// ⚠⚠ **[StickerLimits] と数字が同じでも理由が違う。**スタンプの供給元は
/// **サーバー由来の任意 URL** で、上限は「信用できない相手から受け取る量」の話。
/// こちらの供給元は**利用者が自分で選んだ端末内のファイル**なので、守っているのは
/// **こちらのメモリ**だけ。したがって「拒む」判断の重みも違い、**弾かれた利用者は
/// 自分の写真を重ねられない**ことになる。
class PictureLayerLimits {
  /// 読み込みを受け入れるファイルサイズの上限バイト数。
  ///
  /// ⚠ **デコードを縮めても、ファイルを読む段の `readAsBytes` は原寸ぶん積む。**
  /// この一時的な山が実害になるのは実測済みで、Sentry に
  /// `WatchdogTermination: The OS watchdog terminated your app, possibly because
  /// it overused RAM.` が出ている（iOS）。
  ///
  /// 32MB にしたのは、**端末の写真はここに入りきる**（HEIC 2〜4MB / JPEG 5〜10MB /
  /// スクリーンショットの PNG 5MB 前後）一方で、桁の違う実体（一眼の現像結果・
  /// 巨大な PNG）は弾けるため。⚠ **上限に当たったら黙って落とさず利用者に伝える**
  /// —— 自分で選んだ画像が理由なく載らないのは「壊れている」と読まれる。
  static const maxBytes = 32 * 1024 * 1024;

  /// デコードして保持する最大高さ（px）。
  ///
  /// ⚠ **スタンプ（既定 0.2）と違い、画像レイヤは元画像の高さの
  /// `kOverlayMaxPictureSizeFrac`（0.8）まで引き伸ばせる。**書き出し先をプリセット
  /// 上限の 4K 級（高さ 2160px 相当）とすると、レイヤが占める高さの最大は
  /// 2160 × 0.8 ≒ 1728px。2048 はそれを上回るので、**最大まで拡大しても
  /// 引き伸ばしにならない**。
  ///
  /// ⚠⚠ **原寸で持たない理由は解放の都合ではなくメモリ。**4032×3024 の写真を
  /// 原寸で展開すると 1 枚で約 48MB のピクセルバッファになり、レイヤを数枚重ねた
  /// だけで端末が落ちる。**縮めた実体をそのまま控えのファイルにも使う**ので、
  /// 下書きに残る複製もこの寸法になる。
  static const maxDecodeHeight = 2048;
}

/// Windows MSIX 配布で使う識別子（#423 / #554）。
///
/// **これらは `pubspec.yaml` の `msix_config` と完全一致が必須**で、ずれると
/// 通知タップ時のアプリ前面化 / payload 受け取りが死ぬ。コード側の single
/// source of truth をここに置き、pubspec 側は文字列のまま手で同期する
/// （pubspec は YAML のため Dart 定数を参照できない）。変更時は必ず両方を
/// 更新すること:
///
/// - [appUserModelId] ↔ `msix_config.identity_name`
/// - [toastActivatorClsid] ↔ `msix_config.toast_activator.clsid`
class WindowsIdentifiers {
  /// アクションセンタ上での通知グルーピングに使う AppUserModelID。
  /// `msix_config.identity_name` と一致させる。
  static const appUserModelId = '9AFBB08E.capsicum';

  /// 通知アクティベータ COM の CLSID。
  /// `msix_config.toast_activator.clsid` と完全一致が必須。
  static const toastActivatorClsid = 'c97e7770-db27-4202-96cc-739a44734e65';
}
