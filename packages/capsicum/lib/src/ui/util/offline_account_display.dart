/// 未接続アカウント (#967) の表示と導線を 1 箇所に集める (#1012)。
///
/// ⚠ **同じ文言と同じ URL が、ドロワーの切替リストとオフラインホームの
/// 2 箇所にベタ書きされていた。** 文言を直すときに片方だけ直ると、同じ状態を
/// 指す言い方が画面ごとに割れる。`post_scope_display.dart` と同じ「文字列
/// リテラルを散らさず中央集約した定数を参照する」方針（`docs/CLAUDE.md` の
/// 「用語統一」節）。
library;

import '../../model/account_key.dart';

/// 未接続アカウントの行に出す説明。タップで接続し直せることまで含める。
const disconnectedAccountSubtitle = '未接続（タップで接続し直す）';

/// ログイン情報を読み出せないアカウント (#1468) の行に出す説明。
const unreadableAccountSubtitle = 'ログイン情報を読み出せません（タップで接続し直す）';

/// 接続し直すためのログイン画面の行き先。
///
/// ⚠ **ホストを埋めて開く。**移行直後にホスト名を打ち直させない（#967 の
/// 「接続し直す」導線の要）。
///
/// ⚠ **文字列連結ではなく [Uri] で組む。**`AccountKey.host` の性質上ルートの
/// 差し替えにはならないが、クエリの組み立てを手書きしていると、あとで別の
/// パラメータを足したときにエンコードを忘れる。
String reconnectRouteFor(AccountKey key) =>
    Uri(path: '/server', queryParameters: {'host': key.host}).toString();

/// オフラインホーム (#792) の見出しと本文。
///
/// [body] が null なら本文を出さない（言うことが赤い枠にすべてある・#1403）。
typedef OfflineHomeCopy = ({String title, String heading, String? body});

/// オフラインホームの見出しと本文を、オフラインになった理由で出し分ける。
///
/// ⚠⚠ **キーリングが原因と分かっているときは、オフラインの説明を出さない
/// (#1393)。**以前は赤い枠だけが「ログイン情報を読み出せません」と言い、見出しと
/// 本文は「接続できません」「端末がオフラインか、サーバーが停止中の可能性」の
/// ままだった。原因が 2 つ並んで見え、利用者はネットワークやサーバーを疑う。
/// キーリングが読めないとトークンを読む前に止まるので、「再試行で戻る」側の
/// アカウントがオフラインなのは、そのときキーリングのせいと決まる。
///
/// - [allNeedLogin]: 全件が未接続（トークンが無い・#967）。キーリングより優先
///   する（待っても戻らないので、接続し直しへ促す）
/// - [keyringUnavailable] / [keyringLocked]: `SecureStorageHealth` の旗
/// - [secretUnreadable]: ログイン情報を読み出せないアカウントがある (#1468)
///
/// ⚠ 原因と次の一手の詳しい説明は、下に出る赤い枠（`_SecretServiceNotice`）が
/// 持つ。ここで同じ文を繰り返さない。
///
/// ⚠⚠ **見出しも繰り返さない (#1403)。**以前はキーリングが原因のとき、
/// `title`・`heading`・赤い枠の見出しの 3 か所が同じ文字列だった。役割を分ける:
/// - `title`（AppBar）: 原因
/// - `heading`: 次の一手（全件が未接続のときの「接続し直してください」と同じ形）
/// - `body`: 赤い枠に無いことだけ。無ければ null
/// - 赤い枠: 原因がキーリングのときは見出しの行を出さない（`title` と重なる）
OfflineHomeCopy offlineHomeCopy({
  required bool allNeedLogin,
  required bool anyRetrying,
  required bool keyringUnavailable,
  required bool keyringLocked,
  bool secretUnreadable = false,
}) {
  if (allNeedLogin) {
    return (
      title: '未接続のアカウント',
      heading: '接続し直してください',
      // 待っても戻らないことを明示する。「自動で再試行」と書くと
      // 何もせず待たせることになる (#967)。
      body:
          'ログイン情報が見つかりません。端末の復元・データ削除・'
          '設定のインポートのあとに起こります。アカウントの一覧は'
          '残っているので、接続し直せば元に戻ります。',
    );
  }
  if (keyringUnavailable && keyringLocked) {
    return (
      title: 'キーリングがロックされています',
      // ⚠ 自動の再試行はロックされたキーリングを読まない (#1386)。
      // 「自動で戻ります」と書くと、解除するまで待たせることになる。
      heading: 'キーリングを解除してください',
      // アカウントが残っていること・解除すれば戻ること・「今すぐ再試行」で
      // 解除の画面を出せることは、赤い枠がすべて言う (#1403)。
      body: null,
    );
  }
  if (keyringUnavailable) {
    return (
      title: 'ログイン情報を読み出せません',
      heading: anyRetrying ? '読み出し中…' : '自動で再試行します',
      // 「アカウント情報は消えていません」は赤い枠が言う (#1403)。
      body: 'ログイン情報を読み出せれば、タイムラインへ戻ります。',
    );
  }
  if (secretUnreadable) {
    return (
      title: 'ログイン情報を読み出せません',
      heading: anyRetrying ? '読み出し中…' : '自動で再試行します',
      body:
          'アカウントは消えていません。しばらく待っても戻らないときは、'
          '下のアカウントをタップして接続し直してください。',
    );
  }
  return (
    title: '接続できません',
    // ⚠ AppBar と同じ「接続できません」にしない（#1403 と同じ重なり）。
    // ⚠ **「自動で再試行」は #938 で実装と一致した。**再び上限を入れるなら
    // ここも戻すこと。
    heading: anyRetrying ? '接続中…' : '自動で再試行します',
    // 原因を「サーバー側」と断定しない (#917)。この画面は機内モード等で
    // 端末がオフラインなときにも出る（到達不能の理由はここでは区別できない）。
    // 「自動で再試行」は見出しが言うので、本文では繰り返さない。
    body:
        '端末がオフラインか、ログイン中のサーバーが停止 / 再構築中の'
        '可能性があります。アカウントは保持しているので、接続が回復すれば'
        'タイムラインへ戻ります。',
  );
}

/// オフラインホームの、再試行で戻るアカウントの行に出す説明 (#1393)。
///
/// ⚠ キーリングが原因のときに「接続を待っています」と言わない（見出しと同じ
/// 理由）。ロック中は自動の再試行が読まないので、解除を待っていると言う。
String offlineAccountSubtitle({
  required bool retrying,
  required bool keyringUnavailable,
  required bool keyringLocked,
}) {
  if (keyringUnavailable && keyringLocked) return 'キーリングの解除を待っています';
  if (retrying) return '再試行中…';
  return keyringUnavailable ? 'ログイン情報の読み出しを待っています' : '接続を待っています';
}
