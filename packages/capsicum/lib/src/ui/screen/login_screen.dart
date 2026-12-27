import 'dart:async';
import 'dart:io';

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:go_router/go_router.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:window_to_front/window_to_front.dart';

import '../../constants.dart';
import '../../model/account.dart';
import '../../model/account_key.dart';
import '../../platform/loopback_oauth_bind.dart';
import '../../platform/oauth_keep_alive.dart';
import '../../platform/platform_info.dart';
import '../../provider/account_manager_provider.dart';
import '../../service/account_storage.dart';
import '../../service/secret_service_probe.dart';
import '../../url_helper.dart';
import '../../util/exception_scrub.dart';
import '../../util/login_error.dart';
import '../../util/web_auth_presenter.dart';
import '../util/launch_url_toast.dart';
import '../util/mastodon_instance_preview.dart';
import '../widget/bottom_safe_area.dart';
import '../widget/content_parser.dart';
import 'login_attempts.dart';

/// OAuth コールバック受信後にシステムブラウザへ表示する完了ページ (#654)。
const _oauthCallbackHtml =
    '<!doctype html><html lang="ja"><head><meta charset="utf-8">'
    '<meta name="viewport" content="width=device-width, initial-scale=1">'
    '<title>capsicum</title></head>'
    '<body style="font-family:-apple-system,sans-serif;text-align:center;'
    'padding:48px"><h2>ログイン処理が完了しました</h2>'
    '<p>このタブを閉じて capsicum に戻ってください。</p></body></html>';

/// Android のループバック OAuth (#276) 用 callback ページ。code 受領後、
/// `capsicumauth://complete`（= AppConstants.androidOAuthReturnUrl）へ遷移して
/// MainActivity を前面へ復帰させる。自動遷移が Chrome のジェスチャ制約で
/// 弾かれる端末向けに、タップ用の「capsicum に戻る」ボタンも併置する。
const _oauthCallbackHtmlAndroid =
    '<!doctype html><html lang="ja"><head><meta charset="utf-8">'
    '<meta name="viewport" content="width=device-width, initial-scale=1">'
    '<title>capsicum</title>'
    '<script>location.replace("${AppConstants.androidOAuthReturnUrl}");'
    '</script></head>'
    '<body style="font-family:sans-serif;text-align:center;padding:48px">'
    '<h2>ログイン処理が完了しました</h2>'
    '<p>capsicum に戻ります…</p>'
    '<p><a href="${AppConstants.androidOAuthReturnUrl}" style="display:inline-block;'
    'margin-top:16px;padding:12px 24px;background:#d2691e;color:#fff;'
    'border-radius:8px;text-decoration:none">capsicum に戻る</a></p>'
    '</body></html>';

/// ブラウザが復元した前回の callback タブ (#1140) に返すページ。⚠ 今回の
/// ログインは**まだ待っている**ので、承認画面へ戻れば続けられる。
const _oauthStaleCallbackHtml =
    '<!doctype html><html lang="ja"><head><meta charset="utf-8">'
    '<meta name="viewport" content="width=device-width, initial-scale=1">'
    '<title>capsicum</title></head>'
    '<body style="font-family:-apple-system,sans-serif;text-align:center;'
    'padding:48px"><h2>以前のログインのページです</h2>'
    '<p>このタブは閉じてください。ログインは承認画面のタブで続けられます。</p>'
    '</body></html>';

/// 自前 localhost OAuth フロー (#654) で、ユーザーが完了しなかった
/// （ブラウザを閉じた / タイムアウトした）ことを表す。既存の cancel 判定
/// (`e.toString().contains('CANCELED')`) に合流させるため、toString に
/// CANCELED を含める。
class _OAuthCancelledException implements Exception {
  const _OAuthCancelledException();

  @override
  String toString() => 'OAuth flow cancelled (CANCELED)';
}

/// この試行がより新しい試行に追い越された (#1144)。⚠ **失敗ではない** ——
/// 最後に押したものが生きていればよいので、何も表示せず黙って降りる。
class _AttemptSupersededException implements Exception {
  const _AttemptSupersededException();
}

class LoginScreen extends ConsumerStatefulWidget {
  final String host;
  final BackendType backendType;
  final String? softwareVersion;

  const LoginScreen({
    super.key,
    required this.host,
    required this.backendType,
    this.softwareVersion,
  });

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  /// localhost callback (server impl) 経由で OAuth 認可コードを受けるか
  /// どうか。Linux は `desktop_webview_window` の GLX 系 native crash
  /// (#489 / #496) を、Windows は MSIX に `flutter_web_auth_2` の native
  /// plugin が含まれない制約 (#423) を、いずれも localhost callback で
  /// 回避する。地域名でなく機能ベース命名を採用 (#507)。
  // Linux / Windows / macOS でこの経路に入れる (#382)。3 OS とも
  // FlutterWebAuth2 を使わず `_authenticateViaLocalhostServer` で自前の
  // HTTP サーバを立てて受ける。システムブラウザを使うので Bitwarden /
  // 1Password 拡張が効く (#382)。localhost で受ける理由は OS で分かれる:
  // - Linux: desktop_webview_window の GLX 系 native crash 回避 (#489 /
  //   #496)
  // - Windows: MSIX に flutter_web_auth_2 の native plugin が含まれない
  //   (#423)
  // - macOS: flutter_web_auth_2 4.x の macOS 実装は ASWebAuthentication
  //   Session のみで localhost callback の server impl が無い (#654)。
  //   （旧実装は #642 で ASWebAuthenticationSession を意図的に CANCELED に
  //   して OOB の手動コード入力に落としていたが、#654 で通常フローへ復帰。）
  // ⚠ Linux / Windows はかつて fwa2 の server impl で受けていたが、あちらは
  //   **最初に来たリクエストを無条件に結果として返して閉じる**ので、ブラウザが
  //   復元した前回の callback タブに先を越されてログインできなかった (#1140)。
  // Mac App Store ビルドは Sandbox 下で loopback の listen / bind が成立する
  // ために Release.entitlements に com.apple.security.network.server が必要。
  /// Android もデスクトップと同じく localhost ループバックで OAuth callback を
  /// 受ける (#276)。Android の Custom Tab はカスタムスキーム / 検証済み App Link
  /// いずれの redirect もアプリに引き渡さず bounce するため（flutter_web_auth_2
  /// #187 と同型）、ブラウザの引き渡しに依存しない loopback 方式に切替える。
  /// アプリ内 HTTP サーバへブラウザが直接 HTTP 接続するので確実にコードを取れる。
  /// iOS は ASWebAuthenticationSession でカスタムスキームが確実に戻るため現状維持。
  bool get _useLocalhostCallback => usesLoopbackOAuthCallback;

  /// OAuth redirect URI。デスクトップ / Android は
  /// `localhostOAuthCallbackUrl` (http://localhost:7099/oauth/callback)、
  /// iOS は `capsicum://oauth` カスタムスキーム。
  String get _redirectUri => _useLocalhostCallback
      ? AppConstants.localhostOAuthCallbackUrl
      : AppConstants.customSchemeOAuthCallbackUrl;

  bool _isLoggingIn = false;

  /// この State が走らせている試行の番号 (#1112 / #1144)。⚠ `isRetry` の続行では
  /// 上書きしない（同じ試行の続き）。
  int? _attemptSequence;
  bool _loginCompleted = false;
  String? _error;

  /// この試行で `force_login` を付けるか (#1109)。⚠ **往復の前に決めて持っておく**。
  ///
  /// OOB 手貼りのダイアログ（往復の**後**）でも同じ値を使うが、あちらで
  /// `ref` を読むのは #955 の不変条件（この画面で往復後に ref を使わない）に
  /// 反するため、`_login` の入口で 1 回決めてここへ置く。
  ///
  /// ⚠ **既定は true。**画面が作り直されて `_login` を通っていない状態で OOB へ
  /// 落ちたときは、安全側（＝アカウントを取り違えない側）に倒す。
  bool _forceLogin = true;

  /// ループバック OAuth (#276) の最中に bind した localhost HTTP サーバ。
  /// 認可完了 / タイムアウトで finally が閉じるが、ユーザーが完了前に画面を
  /// 離れる（pop で dispose）と完了 future が 5 分 timeout まで生き残り、
  /// ポート 7099 を掴みっぱなしにして次のログイン試行を塞ぐ。dispose で必ず
  /// 閉じてポートを解放する。
  HttpServer? _oauthServer;

  /// この画面が上げた認可待ちの keep-alive (#1108)。⚠ `dispose` で自分の世代
  /// だけを下ろすために持つ（他の試行のものを止めないため）。
  OAuthKeepAliveSession? _keepAlive;

  // Server info
  String? _serverName;
  String? _serverDescription;
  String? _serverThumbnail;
  // 選んだサムネイルがバナー(横長)かアイコン(正方形)かで表示 fit を切り替える。
  // バナーは cover で枠を埋め、アイコンは contain で天地を切らない (#658)。
  BoxFit _serverThumbnailFit = BoxFit.cover;

  bool get _isMastodon => widget.backendType == BackendType.mastodon;

  /// Akkoma のサーバーで、このサーバーのアカウントを既に持っているか (#1464)。
  ///
  /// ⚠ 種別はセッションの復元で読んだもの（[knownSoftwareName]）。⚠ `ref` を読む
  /// ので、ブラウザとの往復の前（`_login` で `startLogin` するより前）と `build`
  /// でだけ呼ぶ（#955）。
  bool get _akkomaHostWithAccount =>
      isAkkomaFamily(knownSoftwareName(widget.host)) && _hasAccountOnHost;

  bool get _hasAccountOnHost =>
      _isMastodon &&
      ref
          .read(accountManagerProvider)
          .accounts
          .any((a) => a.key.host == widget.host);

  // 認可完了後の保存に使う provider は initState で掴んでおく (#930)。
  //
  // `ConsumerState.ref` の getter は `context`（＝ `_element!`）を経由するため、
  // **State が dispose 済みだと null check で落ちる**。OAuth / MiAuth は外部
  // ブラウザへ出る往復があり、その間に画面が破棄される（Android がアクティビティ
  // を再生成する等）と、認可自体は成功しているのに `_finishLogin` の入口で
  // 落ちてアカウントが保存されない。#426 では `addAccount` の await 後だけを
  // 守ったため、その手前の `ref.read` 2 箇所が素通しのまま残っていた。
  //
  // これらは app 全体の ProviderScope が持つ長寿命オブジェクトで、この画面が
  // 消えても有効なので、掴んでおけば widget の生死に依存せず保存を完走できる。
  //
  // #930 は `_finishLogin`（保存経路）だけを守ったが、**往復の後に ref を触る形は
  // 自己回復経路にも 2 箇所あった**（`?error=` の error_retry / cancel の
  // silent_retry）。どちらも `try` の中なので StateError が catch に握られ、
  // 「クレデンシャルを消さないまま `_login(isRetry: true)` へ進む」＝#620 / #824 の
  // 自己回復が黙って無効化される形だった。**この画面で往復後に ref を使わない**
  // という不変条件にして塞いである (#955)。
  late final AccountStorage _accountStorage;
  late final AccountManagerNotifier _accountManager;

  @override
  void initState() {
    super.initState();
    _accountStorage = ref.read(accountStorageProvider);
    _accountManager = ref.read(accountManagerProvider.notifier);
    _fetchServerInfo();
  }

  @override
  void dispose() {
    // 完了前に画面を離れた場合に localhost OAuth サーバを閉じてポート 7099 を
    // 解放する（掴みっぱなしだと次のログイン試行が「ポート占有」で塞がれる・#276）。
    unawaited(_oauthServer?.close(force: true));
    _oauthServer = null;
    // ⚠ **サーバと同じ理由でここでも下ろす (#1108)。**画面を離れても認可待ちの
    // future は 5 分の timeout まで生き残るので、`finally` に任せると通知が
    // 出しっぱなしになる。⚠ 二重停止は無害（`stopService` は冪等）。
    // ⚠⚠ **世代を渡す** —— 渡さないと、この画面の後片づけが**次のログイン画面**の
    // keep-alive を止める。
    unawaited(OAuthKeepAlive.stop(_keepAlive));
    super.dispose();
  }

  Future<void> _fetchServerInfo() async {
    try {
      final dio = Dio();
      if (_isMastodon) {
        MastodonInstancePreview? preview;
        try {
          final res = await dio.get('https://${widget.host}/api/v2/instance');
          if (res.statusCode == 200) {
            preview = mastodonInstancePreviewFromV2(
              res.data as Map<String, dynamic>,
            );
          }
        } on DioException {
          // v2 が無いサーバー（Akkoma などの Pleroma 系・#1287）は v1 から読む。
          final res = await dio.get('https://${widget.host}/api/v1/instance');
          if (res.statusCode == 200) {
            preview = mastodonInstancePreviewFromV1(
              res.data as Map<String, dynamic>,
            );
          }
        }
        if (preview != null && mounted) {
          final p = preview;
          setState(() {
            _serverName = p.name;
            _serverDescription = _stripHtml(p.description);
            final picked = _pickImageUrl(p.imageCandidates);
            _serverThumbnail = picked?.url;
            _serverThumbnailFit = (picked?.wide ?? true)
                ? BoxFit.cover
                : BoxFit.contain;
          });
        }
      } else {
        final res = await dio.post('https://${widget.host}/api/meta', data: {});
        if (res.statusCode == 200) {
          final data = res.data as Map<String, dynamic>;
          if (mounted) {
            setState(() {
              _serverName = data['name'] as String?;
              _serverDescription = _stripHtml(
                data['description'] as String? ?? '',
              );
              // 背景 → バナー → app192Icon → favicon の順で無画像サーバーを
              // 減らす。相対パスは host を前置 (#658)。
              // mascotImageUrl は除外する: ほぼ全 Misskey でデフォルト値
              // `/assets/ai.png` を返すが、その実体はサーバールートに無く 404
              // するため、有効な iconUrl があっても空表示になってしまう
              // (#658 のリグレッション)。AI-chan マスコットはサーバーのロゴ
              // でもないので、候補から外すのが正しい。
              final picked = _pickImageUrl([
                (data['backgroundImageUrl'] as String?, true),
                (data['bannerUrl'] as String?, true),
                (data['app192IconUrl'] as String?, false),
                (data['iconUrl'] as String?, false),
              ]);
              _serverThumbnail = picked?.url;
              _serverThumbnailFit = (picked?.wide ?? true)
                  ? BoxFit.cover
                  : BoxFit.contain;
            });
          }
        }
      }
    } catch (_) {
      // Server info is optional; ignore errors.
    }
  }

  String _stripHtml(String html) => stripHtml(html).trim();

  /// 候補を先頭から走査し、最初の非空 URL を絶対化して返す (#658)。各候補は
  /// `(url, wide)` で、`wide` はバナー(横長)系なら true・アイコン(正方形)系
  /// なら false。戻り値の `wide` で表示 fit を切り替える。
  ({String url, bool wide})? _pickImageUrl(List<(String?, bool)> candidates) {
    for (final (raw, wide) in candidates) {
      final normalized = _absoluteUrl(raw);
      if (normalized != null) return (url: normalized, wide: wide);
    }
    return null;
  }

  /// 相対パス (`/assets/ai.png` 等) を `https://host` 前置で絶対化。
  /// null / 空文字は null に倒す。
  String? _absoluteUrl(String? url) {
    if (url == null || url.isEmpty) return null;
    if (url.startsWith('/')) return 'https://${widget.host}$url';
    return url;
  }

  void _logLoginStep(String step, {Map<String, Object?>? data}) {
    // 重なったときに「前の試行がどこまで進んでいたか」を送るため (#1144)。
    final sequence = _attemptSequence;
    if (sequence != null) LoginAttempts.markStep(sequence, step);
    Sentry.addBreadcrumb(
      Breadcrumb(
        category: 'login',
        message: step,
        level: SentryLevel.info,
        data: {
          'host': widget.host,
          'backend': widget.backendType.name,
          ...?data,
        },
      ),
    );
  }

  /// loopback OAuth のコールバックを自前 localhost HTTP サーバで受ける
  /// (#276 / #654 / #1140)。デスクトップ 3 OS と Android の共通経路。
  ///
  /// [authorizationUrl] をシステムブラウザ (url_launcher) で開き、
  /// `http://localhost:7099/oauth/callback?code=...` へのリダイレクトを自前の
  /// [HttpServer] で受けて認可コードを取り出す。システムブラウザを使うので
  /// Bitwarden / 1Password 等の拡張が効く (#382)。
  ///
  /// macOS の loopback の listen には Release.entitlements の
  /// `com.apple.security.network.server` が必要。ポート占有は
  /// [bindLoopbackOAuthServer] のリトライ → [LoopbackPortOccupiedException] で
  /// 呼び出し側が友好エラーに昇格させる。
  ///
  /// ⚠⚠ **今回の試行の callback だけを受け取る**（[isExpectedOAuthCallback]）。
  /// [expectedState]（Mastodon）は認可/エラー応答に state がエコーされるので、
  /// 同一端末の別アプリ/ページからのコード注入・DoS レースを受け流せる (#790)。
  /// [expectedSession]（Misskey MiAuth）は callback の `?session=` で照合する。
  /// どちらも、**ブラウザが復元した前回の callback タブ**に先を越されないための
  /// もの (#1140)。違うものは閉じずに捨てて、本物を待ち続ける。
  Future<String> _authenticateViaLocalhostServer(
    Uri authorizationUrl, {
    String? expectedState,
    String? expectedSession,
  }) async {
    // 前回のログイン試行のサーバが残っていると同一ポートに再 bind できず
    // EADDRINUSE (errno98) になる (#813)。bind 前に必ず閉じてポートを解放する。
    final previous = _oauthServer;
    if (previous != null) {
      _oauthServer = null;
      await previous.close(force: true);
    }
    // 127.0.0.1 で listen する。redirect_uri は `localhost` だが、macOS の
    // getaddrinfo は ::1 と 127.0.0.1 の両方を返し、ブラウザは Happy Eyeballs
    // で IPv4 にフォールバックするため loopbackIPv4 で受けられる。固定ポートは
    // 登録済み redirect_uri (http://localhost:7099/oauth/callback) と一致させる
    // 必要があり、Doorkeeper は port まで厳密一致するためエフェメラル化できない。
    // 直前クローズの解放遅延など一時的な EADDRINUSE はリトライで吸収し、使い切れば
    // LoopbackPortOccupiedException を投げて呼び出し側で友好エラーに昇格させる。
    // ⚠⚠ **掴む直前に「まだ最新か」を確かめる (#1144)。**入口の takeOver が
    // 畳めるのは、その瞬間に存在する資源だけ。ここまでに adapter の生成や
    // `POST /api/v1/apps` を挟むので、その間に後の試行が始まっていると
    // **両方が 7099 へ来て**「他プロセスに占有されています」になる（#1112 の窓）。
    _throwIfAttemptSuperseded();
    final server = await bindLoopbackOAuthServer(
      AppConstants.localhostOAuthPort,
    );
    // bind はリトライで待つことがあるので、掴んだ後にももう一度聞く。
    if (_isAttemptSuperseded) {
      await server.close(force: true);
      throw const _AttemptSupersededException();
    }
    _oauthServer = server;
    _logLoginStep('oauth_server.listening');
    // ⚠⚠ **ブラウザを開く前に上げる (#1108)。**foreground service はバック
    // グラウンドからは起動できないので、ブラウザを開いた後では遅い。これが
    // 無いと、認可を待つあいだに凍結されて **callback ページを返せず**、
    // ブラウザが固まったまま戻ってこない（裏に回って 70 秒で凍結される）。
    final keepAlive = await OAuthKeepAlive.start();
    _keepAlive = keepAlive;
    _logLoginStep('oauth_keepalive.start', data: {'kept': keepAlive.active});
    // ⚠ keep-alive の起動を待つ間にも追い越されうる（v1.66 リリース前レビュー）。
    // 後の試行の後片づけは、この起動より前の値しか止められないので、ここで自分で
    // 畳んで降りる。進むと、閉じたサーバーのまま 2 枚目の認可タブを開き、
    // 前景通知が 5 分残る。
    if (_isAttemptSuperseded) {
      await OAuthKeepAlive.stop(keepAlive);
      await server.close(force: true);
      if (identical(_oauthServer, server)) _oauthServer = null;
      throw const _AttemptSupersededException();
    }
    try {
      final launched = await launchUrlSafely(
        authorizationUrl,
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        throw StateError('failed to launch system browser for OAuth');
      }

      // redirect_uri のパス (例: /oauth/callback)。コールバック判定はクエリ名
      // ではなくこのパスで行う。Mastodon は `?code=` / `?error=`、Misskey
      // MiAuth は `?session=` を付けて戻るため、`code`/`error` 限定だと Misskey
      // の session を取り逃して 5 分ハングしていた (内部ベータ 1.31.0+88 で実証)。
      final callbackPath = Uri.parse(
        AppConstants.localhostOAuthCallbackUrl,
      ).path;
      final completer = Completer<Uri>();
      final subscription = server.listen((request) async {
        // dispose() が受信処理の最中に server.close(force:true) すると
        // response の write/close が StateError/HttpException を投げ、未捕捉
        // async エラー（zone→Sentry ノイズ）になる。サーバ終了中の失敗は
        // 無害なので握りつぶす。
        try {
          final uri = request.uri;
          // 今回の試行の callback だけを受け取る (#790 / #1140)。favicon 等の
          // ノイズや、復元された前回の callback タブは 404 で受け流して、本物の
          // callback を待ち続ける。
          final accept = isExpectedOAuthCallback(
            uri,
            callbackPath: callbackPath,
            expectedState: expectedState,
            expectedSession: expectedSession,
          );
          // 前回の callback タブには「古い」と伝える（白紙だと、承認が済んで
          // いないのに何が起きたか分からない）。
          final isStaleCallback =
              !accept &&
              uri.path == callbackPath &&
              uri.queryParameters.isNotEmpty;
          if (isStaleCallback) _logLoginStep('oauth_server.stale_callback');
          request.response
            ..statusCode = accept ? HttpStatus.ok : HttpStatus.notFound
            ..headers.contentType = ContentType.html
            ..write(
              accept
                  ? (oauthCallbackNeedsAppReturn
                        ? _oauthCallbackHtmlAndroid
                        : _oauthCallbackHtml)
                  : (isStaleCallback
                        ? _oauthStaleCallbackHtml
                        : '<!doctype html>'),
            );
          await request.response.close();
          if (accept && !completer.isCompleted) {
            completer.complete(uri);
          }
        } catch (_) {
          // サーバ終了中のレスポンス書き込み失敗等。認可コードは completer
          // で受領済みか、未受領なら timeout/cancel 経路に合流するため無視。
        }
      });

      try {
        final callbackUri = await completer.future.timeout(
          const Duration(minutes: 5),
        );
        _logLoginStep('oauth_server.callback_received');
        // fwa2 の server impl が前面化していたので、自前へ寄せても落とさない
        // (#1140)。前面化の失敗でログインは止めない。
        if (oauthCallbackRaisesAppWindow) {
          try {
            await WindowToFront.activate();
          } catch (_) {}
        }
        // completeLogin は code クエリだけ参照するので、redirect_uri と同じ
        // localhost URL に受信クエリを載せ替えて返す。
        return Uri.parse(
          AppConstants.localhostOAuthCallbackUrl,
        ).replace(queryParameters: callbackUri.queryParameters).toString();
      } on TimeoutException {
        // 5 分以内に戻らなかった（ブラウザを閉じた等）。既存の cancel
        // ハンドリングに合流させる。
        _logLoginStep('oauth_server.timeout');
        throw const _OAuthCancelledException();
      } finally {
        await subscription.cancel();
      }
    } finally {
      // ⚠ 認可完了・中断・タイムアウトのどれでもここを通る (#1108)。
      //
      // ⚠⚠ **keep-alive はここで下ろさない (#1117-A)。**callback を受けた時点では
      // まだ**トークン交換・`addAccount`・モロヘイヤ検出**が残っており、通信が
      // 複数回ある。ブラウザが `capsicumauth://` でアプリを前面へ戻すまでは
      // キャッシュ状態なので、ここで下ろすと**戻らなかった場合に途中で凍結され
      // うる**（＝トークンだけ取って保存できていない状態）。下ろすのは
      // [_login] の `finally`（`_finishLogin` の後）に移した。
      //
      // ⚠ サーバは**ここで閉じる**（callback は受け終わっており、ポート 7099 を
      // 掴み続ける理由が無い）。⚠⚠ **自分の世代だけ** —— 2 本目の試行が始まって
      // いたら `identical` で弾く。
      await server.close(force: true);
      if (identical(_oauthServer, server)) _oauthServer = null;
    }
  }

  /// この State の試行が、より新しい試行に追い越されているか (#1144)。
  bool get _isAttemptSuperseded {
    final sequence = _attemptSequence;
    return sequence != null && !LoginAttempts.isCurrent(sequence);
  }

  void _throwIfAttemptSuperseded() {
    if (_isAttemptSuperseded) throw const _AttemptSupersededException();
  }

  /// 試行の登録簿へ入り、前の試行が走っていれば畳む (#1112 / #1144)。
  ///
  /// ⚠ 追い越されたら [_AttemptSupersededException] を投げる（呼び出し側の
  /// `catch` が黙って降りる）。
  Future<void> _takeOverLoginAttempt(int sequence) async {
    final result = await LoginAttempts.takeOver(
      sequence,
      owner: this,
      teardown: () async {
        // ⚠ **setState を呼ばない。**この後片づけは、次の試行から（＝別の
        // State から）呼ばれることがある。
        final server = _oauthServer;
        _oauthServer = null;
        await server?.close(force: true);
        await OAuthKeepAlive.stop(_keepAlive);
      },
    );
    final overlap = result.overlap;
    if (overlap != null) _reportAttemptOverlap(sequence, overlap);
    if (result.superseded) throw const _AttemptSupersededException();
  }

  /// ⚠⚠ **これが #1112 の観測点。**「1 回の操作で 2 回走った」現象は 1 度しか
  /// 観測できておらず、logcat も残っていない。次の再発を logcat 無しで診断
  /// できるよう、重なり自体を 1 件上げる。
  ///
  /// ⚠ **定数を送らない (#1144)。**以前の `login.was_logging_in` / `mounted` は
  /// 直前に立てた値を読むので常に true だった。送るのは #1112 の問い（同じ
  /// State か・前の試行はどこまで進んでいたか・どれだけ前に始まったか）に答える
  /// 値。⚠ **すぐ重なったもの（本命）とブラウザから戻った押し直し（良性）を
  /// fingerprint で分ける**（後者で母数が埋まらないように）。
  void _reportAttemptOverlap(int sequence, LoginOverlap overlap) {
    final kind = overlap.isRapid ? 'rapid' : 'reentry';
    final ageMs = overlap.previousAge.inMilliseconds;
    _logLoginStep(
      'login.attempt_overlap',
      data: {
        'sequence': sequence,
        'previous': overlap.previousSequence,
        'sameState': overlap.sameOwner,
        'previousAgeMs': ageMs,
        'previousStep': overlap.previousStep,
        'kind': kind,
      },
    );
    try {
      Sentry.captureMessage(
        'login.attempt_overlap',
        level: overlap.isRapid ? SentryLevel.warning : SentryLevel.info,
        withScope: (scope) {
          scope.setTag('service', 'login');
          scope.setTag('login.host', widget.host);
          scope.setTag('login.backend', widget.backendType.name);
          scope.setTag('login.sequence', sequence.toString());
          scope.setTag(
            'login.previous_sequence',
            overlap.previousSequence.toString(),
          );
          // 画面が作り直されたのか（＝State が別物なのか）を切り分ける。
          scope.setTag('login.same_state', overlap.sameOwner.toString());
          scope.setTag('login.previous_step', overlap.previousStep ?? 'none');
          scope.setTag('login.overlap_kind', kind);
          scope.setContexts('login_overlap', {'previous_age_ms': ageMs});
          scope.fingerprint = ['login.attempt_overlap', kind];
        },
      );
    } catch (_) {
      // 計装の失敗でログインを止めない（#822 / #828 と同じ方針）。
    }
  }

  Future<void> _login({bool isRetry = false}) async {
    if (_loginCompleted) return;
    // 進行中の多重起動を弾く。二重タップ等で _authenticateViaLocalhostServer が
    // 同一ポート 7099 に二重 bind すると EADDRINUSE (errno98) を招く (#813)。
    // retry 経路 (isRetry:true) は進行中の同一フローからの続行なので通す。
    if (_isLoggingIn && !isRetry) return;
    setState(() {
      _isLoggingIn = true;
      _error = null;
    });

    // ⚠ **プロセス全体の試行登録簿 (#1112)。**`isRetry` は同一フローの続行なので
    // 番号を取らない（#620 silent recovery が 1 操作を 2 試行に数えないため）。
    final sequence = isRetry ? null : LoginAttempts.nextSequence();
    if (sequence != null) _attemptSequence = sequence;

    DecentralizedBackendAdapter? adapter;
    Map<String, String> oauthExtra = {};
    var reachedAuthenticate = false;
    var authenticateReturned = false;
    var fallbackAttempted = false;
    var usedCachedCreds = false;

    // ⚠ **試行の通し番号を必ず載せる (#1112)。**「1 回の操作で 2 回走った」は
    // breadcrumb を並べても判別できなかった（同じ形の行が 2 組並ぶだけ）。
    // 番号があれば、次の再発時に logcat 無しで同定できる。
    _logLoginStep(
      'login.start',
      data: {'isRetry': isRetry, 'sequence': ?sequence},
    );

    try {
      // ⚠ **`try` の中で呼ぶ (#1144)。**外にあると、後片づけが投げたとき
      // `finally` を通らず `_isLoggingIn` が true のまま残り、多重起動ガードで
      // **ボタンが二度と効かなくなる**。
      if (sequence != null) await _takeOverLoginAttempt(sequence);
      // ⚠⚠ **利用者が押した試行では、キーリングが「応答しない」と覚えた結果を
      // 捨てる (#1394)。**キーリングがまだ無い端末では、下の保存でキーリングの
      // 作成の画面が出る。作成を待つあいだに上限で打ち切られると
      // `SecretServiceProbe` が「応答しない」と覚え、以降は触る前に諦める。
      // それを捨てるのはオフラインの再試行の 1 周だけだったので、**キーリングを
      // 作ったあとも起動し直すまで保存を試さなかった。**押した操作は「今すぐ
      // 再試行」(#1085 / #1115) と同じ扱いにする（確かめ直しは純 Dart の D-Bus
      // なので、まだ固まっていても待つのは上限の 800ms だけ）。
      if (sequence != null) SecretServiceProbe.forgetUnresponsive();
      adapter = await widget.backendType.createAdapter(widget.host);
      final loginSupport = adapter as LoginSupport;

      // Reuse cached client credentials to avoid calling POST /api/v1/apps
      // (rate-limit prone). Check: 1) existing accounts, 2) host-level storage.
      // isRetry=true は #620 silent recovery で cache を破棄した直後の経路。
      // ここで再び cache を読むと無限ループになるので skip して fresh
      // registration を強制する。
      // ⚠ Akkoma で、このサーバーのアカウントを既に持っているときは使い回さない
      // (#1464)。Akkoma の `/oauth/authorize` は、ブラウザのセッションに利用者が
      // 残っていて、**同じ client_id** の既存のトークンがあると、欄も許可画面も
      // 出さずに黙って再発行する（`maybe_reuse_token`）。⚠ akkoma-fe の
      // ログアウトはセッションのトークンしか消さず、利用者は残る。新しい
      // client_id なら既存のトークンが無いので、ブラウザでログアウトしてあれば
      // ログインの欄が出る。
      // ⚠ 種別をまだ読めていないとき（復元の probe が終わる前）も使い回さない
      // (#1473)。Mastodon だったとしても、登録が 1 回増えるだけで済む。
      final reuseBlocked =
          _hasAccountOnHost &&
          (knownSoftwareName(widget.host) == null || _akkomaHostWithAccount);
      if (reuseBlocked) {
        _logLoginStep('client_creds.skip_akkoma_second_account');
      }
      if (adapter is MastodonAdapter && !isRetry && !reuseBlocked) {
        final accounts = ref.read(accountManagerProvider).accounts;
        final existing = accounts
            .where((a) => a.key.host == widget.host && a.clientSecret != null)
            .firstOrNull;
        // Android (#276): 既存アカウントの cached client は旧 `capsicum://oauth`
        // で登録された可能性があり、localhost redirect へ移行した今これを再利用
        // すると Mastodon が /oauth/authorize を invalid_redirect_uri で蹴る。
        // その場合 localhost へ redirect されず（redirect が無いので `?error=`
        // 自己回復も発火せず）loopback が 5 分ハングする。account-scoped client は
        // 登録時の redirect_uri を保持しないため Android では使わず、redirect_uri
        // で scope された host 保存（getHostClientCredentials）か fresh 登録に
        // 委ねる。移行後の初回ログインで localhost client が host 保存されるので、
        // 再登録は host あたり 1 回で済む。
        if (existing != null && canReuseAccountScopedOAuthClient) {
          adapter.setCachedClientCredentials(existing.clientSecret);
          usedCachedCreds = true;
        } else {
          final storage = ref.read(accountStorageProvider);
          final hostCreds = await storage.getHostClientCredentials(
            widget.host,
            _redirectUri,
          );
          if (hostCreds != null) {
            adapter.setCachedClientCredentials(hostCreds);
            usedCachedCreds = true;
          }
        }
      }

      final application = ApplicationInfo(
        name: AppConstants.appName,
        redirectUri: Uri.parse(_redirectUri),
        scopes: const ['read', 'write', 'follow', 'push'],
        website: AppConstants.websiteUrl,
      );

      // ⚠⚠ **`force_login` は常に付ける。**#1109 で「このサーバーに既にアカウントを
      // 持っているときだけ」に絞ったが、**v1.65 のリリース前レビューで前提と実装の
      // 両方が崩れた**ので無条件へ戻した（#1143）。
      //
      // **1. 省いても速くならない。**#1109 の根拠は「`force_login=true` が ID /
      // パスワード入力や 2FA の往復を毎回強制し、認可待ちの 3 分（#1108）を削る」
      // だったが、フォークで `force_login` を参照しているのは
      // `Oauth::AuthorizationsController#can_authorize_response?` の 1 か所だけで、
      // **Doorkeeper の自動承認を止める＝同意画面を必ず出す**効果しか無い。認証を
      // 担う `resource_owner_authenticator` は `current_user || redirect_to(...)` で
      // **`force_login` を見ていない**。⚠ 実機で観測された「毎回パスワード入力」が
      // 何だったかは**再現しないと分からない**ので、原因の特定は別途。
      //
      // **2. 「アカウントの有無」では危険な経路を覆えない。**Mastodon 側は
      // `reuse_access_token` 有効・期限無しなので、サーバーに @a のトークンが
      // 生きていると、**@a を消して後日 @b を足すと** 手元のどのリストにも
      // entry が無く（＝判定は false）、`matching_token?` が成立する →
      // **同意画面を出さずに @a が戻ってくる**。判定を `offlineAccounts` まで
      // 広げてもこの経路は残る。
      // ⚠ #1401 からアカウントの削除でトークンを取り消すので、削除の経路では
      // 起きにくくなった。⚠ **それでも外さない** —— 取り消しはベストエフォート
      // （オフラインなら失敗する）で、入れ直し・データの消去で手元から消えた
      // トークンはサーバーに残る。
      //
      // ⚠ **コストは同意 1 タップ**で、ログインは稀な操作。誤って別のアカウントへ
      // 繋がる損失と釣り合わない。
      _forceLogin = true;
      _logLoginStep('startLogin.begin', data: {'forceLogin': _forceLogin});
      final startResult = await loginSupport.startLogin(
        application,
        forceLogin: _forceLogin,
      );
      _logLoginStep(
        'startLogin.end',
        data: {'result': startResult.runtimeType.toString()},
      );

      if (startResult is LoginNeedsOAuth) {
        oauthExtra = startResult.extra;

        // 新規登録した OAuth アプリを「登録成功直後」に host 保存する (#824)。
        // 従来は _finishLogin（トークン交換完了後）まで保存せず、以降の OAuth を
        // cancel / timeout / `?error=` で中断すると登録済みアプリが捨てられ、次回
        // また `POST /api/v1/apps` で 1 枠消費していた（5/30min の登録上限を正規
        // クライアントの失敗連続で食い潰す＝「正しい資格情報でもログイン不能」）。
        // ここで保存すれば以降は cached creds を使い回し、被害が host あたり実質
        // 1 回に収まる。cached creds 再利用時 (usedCachedCreds) は既に保存済みの
        // ため二重書きしない。保存失敗はログインを止めず best-effort。
        if (_isMastodon && !usedCachedCreds) {
          final clientId = startResult.extra['client_id'];
          final clientSecret = startResult.extra['client_secret'];
          if (clientId != null && clientSecret != null) {
            try {
              await ref
                  .read(accountStorageProvider)
                  .saveHostClientCredentials(
                    widget.host,
                    clientId,
                    clientSecret,
                    _redirectUri,
                  );
            } catch (e) {
              _logLoginStep(
                'host_creds.bank_failed',
                data: {'type': e.runtimeType.toString()},
              );
            }
          }
        }

        // Open browser and wait for callback redirect.
        assert(() {
          debugPrint('capsicum: OAuth URL: ${startResult.authorizationUrl}');
          return true;
        }());
        _logLoginStep('authenticate.begin');
        reachedAuthenticate = true;
        // ⚠ **認可へ進む前にも「まだ最新か」を確かめる**（Codex P2 / PR #1164）。
        // iOS は [_authenticateViaLocalhostServer] を通らないので、そこの確認が
        // 効かない。
        _throwIfAttemptSuperseded();
        final String resultUrl;
        if (_useLocalhostCallback) {
          // デスクトップ 3 OS と Android は、システムブラウザ + 自前 localhost
          // HTTP サーバで code を受ける loopback 方式に統一する（ブラウザの
          // 引き渡しに依存しない）。Android はコード受領後、callback ページが
          // androidOAuthReturnUrl へ遷移してアプリを前面へ復帰させる
          // （_authenticateViaLocalhostServer 内で処理）。ポート占有は bind の
          // リトライ → 友好エラーで自己完結するので、事前の bind プローブは
          // 掛けない（自己 TOCTOU を招く・#813）。
          resultUrl = await _authenticateViaLocalhostServer(
            startResult.authorizationUrl,
            // Mastodon は startLogin で state を、Misskey MiAuth は session を
            // 発行する（無いほうは null で照合しない）。
            expectedState: startResult.extra['state'],
            expectedSession: startResult.extra['session'],
          );
        } else {
          // iOS: ASWebAuthenticationSession でカスタムスキームが確実に戻る。
          // ⚠ **閉じかけのシートが片づくのを待って開く (#1260)。**キャンセル直後の
          // 自動のやり直し（下の silent retry）は、同じ瞬間にここへ来る。
          resultUrl = await openWebAuthWhenPresenterReady(
            () => FlutterWebAuth2.authenticate(
              url: startResult.authorizationUrl.toString(),
              callbackUrlScheme: AppConstants.callbackUrlScheme,
              options: const FlutterWebAuth2Options(preferEphemeral: true),
            ),
            beforeRetry: (attempt) {
              _logLoginStep(
                'authenticate.presenter_busy_retry',
                data: {'attempt': attempt},
              );
              _throwIfAttemptSuperseded();
            },
          );
        }
        authenticateReturned = true;
        _logLoginStep('authenticate.end');

        final callbackUri = Uri.parse(resultUrl);

        // 認可サーバが `code` ではなく `?error=` でリダイレクトしてきたケース
        // (内部ベータ 1.31.0+88 で Mastodon が観測)。キャッシュ済みクライアント
        // 資格情報が古いスコープ等で登録されていると、再ログイン時に
        // `invalid_scope` 等で即リダイレクトされ、従来は generic な
        // 「No code in callback」で失敗していた。cache 由来かつ初回に限り、
        // cache を破棄して POST /api/v1/apps からやり直す (#620 と同型の自己回復)。
        // Misskey MiAuth は `?session=` で戻り error も code も無いため対象外。
        //
        // ただし delete+再登録は **cache が stale なとき**にだけ意味がある (#824)。
        // `access_denied`（ユーザーが拒否）や `temporarily_unavailable`・レート制限
        // 由来の error では cache は正常なのに 1 枠を無駄に消費し、登録上限の枯渇を
        // 早める。stale を示す error コードに限って自己回復する。
        if (callbackUri.queryParameters.containsKey('error') &&
            !callbackUri.queryParameters.containsKey('code')) {
          final oauthError = callbackUri.queryParameters['error'];
          _logLoginStep(
            'authenticate.error_redirect',
            data: {'error': oauthError, 'usedCachedCreds': usedCachedCreds},
          );
          // cache 済みクライアントが「古いスコープ / 無効なクライアント / 未登録
          // redirect_uri」で登録されていることを示す error のみ再登録に値する。
          const staleCredsErrors = {
            'invalid_scope',
            'invalid_client',
            'invalid_redirect_uri',
          };
          if (usedCachedCreds &&
              _isMastodon &&
              !isRetry &&
              staleCredsErrors.contains(oauthError)) {
            _logLoginStep('login.error_retry.begin');
            try {
              // 外部ブラウザ往復の**後**なので `ref` は使わない。往復中に State が
              // 破棄されていると `ref.read` が StateError を投げ、直下の catch に
              // 握られてクレデンシャル破棄がスキップされる（＝#620 / #824 の自己
              // 回復が働かない）。initState で掴んだ長寿命の参照を使う (#955)。
              await _accountStorage.deleteHostClientCredentials(widget.host);
            } catch (clearErr) {
              _logLoginStep(
                'login.error_retry.clear_failed',
                data: {'type': clearErr.runtimeType.toString()},
              );
            }
            if (!mounted) {
              _logLoginStep('login.error_retry.abandoned');
              return;
            }
            await _login(isRetry: true);
            _logLoginStep(
              'login.error_retry.end',
              data: {'completed': _loginCompleted},
            );
            return;
          }
          if (mounted) {
            setState(
              () => _error =
                  'サーバーが認証を拒否しました（$oauthError）。'
                  'しばらく時間をおいて再度お試しください。',
            );
          }
          return;
        }

        _logLoginStep(
          'completeLogin.begin',
          data: {
            'hasCode': callbackUri.queryParameters.containsKey('code'),
            'scheme': callbackUri.scheme,
          },
        );
        final completeResult = await loginSupport.completeLogin(
          callbackUri,
          startResult.extra,
        );
        _logLoginStep(
          'completeLogin.end',
          data: {'result': completeResult.runtimeType.toString()},
        );

        if (completeResult is LoginSuccess) {
          await _finishLogin(adapter, completeResult);
        } else if (completeResult is LoginFailure) {
          debugPrint('Login failed: ${completeResult.error}');
          // 承認待ち・メール未確認 (#1320)。アカウントの状態であって不具合では
          // ないので、Sentry のイベントにはしない。
          final notFunctional = notFunctionalLoginMessage(completeResult.error);
          if (notFunctional != null) {
            final error = completeResult.error as MastodonAccountNotFunctional;
            _logLoginStep(
              'completeLogin.not_functional',
              data: {
                'error_code': error.errorCode,
                // 発行したトークンを無効にできたか (#1372 / #1379)。
                'token_revoke': ?error.tokenRevoke,
              },
            );
            if (mounted) setState(() => _error = notFunctional);
            return;
          }
          // MiAuth ポーリング枯渇 (#276): 承認がまだ反映されていない／ユーザーが
          // 拒否した場合は Misskey が `{ok:false}` を返し続け、poll が尽きて
          // MisskeyMiAuthPending で失敗する。ジェネリック失敗と区別し、再試行を
          // 促す文言にする（Sentry は例外クラスで既に区別可能だが、枯渇率を
          // 追えるよう breadcrumb も残す）。
          final pollExhausted = completeResult.error is MisskeyMiAuthPending;
          if (pollExhausted) {
            _logLoginStep('completeLogin.miauth_poll_exhausted');
          }
          Sentry.captureException(
            scrubException(completeResult.error),
            stackTrace: completeResult.stackTrace,
          );
          if (mounted) {
            setState(
              () => _error = pollExhausted
                  ? '承認がまだ反映されていないか、承認が完了していません。'
                        'もう一度お試しください。'
                  : 'ログインに失敗しました',
            );
          }
        }
      } else if (startResult is LoginFailure) {
        debugPrint('Login start failed: ${startResult.error}');
        Sentry.captureException(
          scrubException(startResult.error),
          stackTrace: startResult.stackTrace,
        );
        final errorMsg = startResult.error;
        if (mounted) {
          setState(
            () => _error = errorMsg is String ? errorMsg : 'ログインの開始に失敗しました',
          );
        }
      }
    } catch (e, st) {
      // 追い越された試行は黙って降りる (#1144)。⚠ cancel の経路へ流さない ——
      // Misskey では cancel が MiAuth のフォールバック（セッションの確認）を
      // 起こし、生きている試行と同じログインを 2 本目が完了させうる。
      // ⚠ **例外の型だけで見ない**（v1.66 リリース前レビュー）。認可を待っている
      // 間に追い越された試行は、サーバーを閉じられて 5 分後に cancel として
      // 戻ってくる。そこで cancel の経路へ流すと、生きている画面に手入力の
      // ダイアログが出たり、client の資格情報を消して作り直したりする。
      if (e is _AttemptSupersededException || _isAttemptSuperseded) {
        _logLoginStep('login.superseded');
        return;
      }
      // 自前 loopback サーバの bind がリトライを使い切った (#813)。ポート占有を
      // ユーザーに伝わる文言へ昇格させ、cancel/フォールバック経路には流さない
      // （OOB 手貼り等に落ちる前に原因を提示する）。
      if (e is LoopbackPortOccupiedException) {
        // 最後の bind エラーの errno / OS メッセージを取り出す（非 PII・#859）。
        // EADDRINUSE(errno98) か EACCES 等かで対策が正反対（リトライ窓の延長か
        // UX 手当てか）になるため、計装で切り分け材料を回収する。
        final lastError = e.lastError;
        final osError = lastError is SocketException ? lastError.osError : null;
        final errno = osError?.errorCode;
        final osMessage = osError?.message ?? lastError?.toString();
        _logLoginStep(
          'oauth_server.bind_exhausted',
          data: {'port': e.port, 'errno': ?errno, 'os_error': ?osMessage},
        );
        // #813 で堅牢化した bind リトライが枯渇した実頻度を計測する (#822)。UX は
        // 友好エラーで良好だが、breadcrumb だけでは後続の captured event に
        // 相乗りしない限り送られず、ポート占有でログインがブロックされる頻度が
        // 見えない。warning を 1 発上げる。生 URL / トークンは載せず、既存 scrub
        // 方針どおり host / backend / port の非 PII タグのみ。
        // 計測のために友好エラー表示 (下) を巻き添えにしない。restore 系の
        // captureMessage (account_manager_provider) と同じく try/catch で保護
        // する (#828 parity)。Sentry は初期化済みで同期 throw しない設計だが、
        // 観測のための計装が UX 経路を壊さないことを構造で担保する。
        try {
          Sentry.captureMessage(
            'oauth_server.bind_exhausted (port=${e.port})',
            level: SentryLevel.warning,
            withScope: (scope) {
              scope.setTag('service', 'oauth_loopback');
              scope.setTag('login.host', widget.host);
              scope.setTag('login.backend', widget.backendType.name);
              scope.setTag('oauth.port', e.port.toString());
              // 最後の bind エラーの errno / OS メッセージ（非 PII・#859）。
              // EADDRINUSE(98) か EACCES 等かで対策が分かれるため切り分け用に載せる。
              if (errno != null) scope.setTag('oauth.errno', errno.toString());
              if (osMessage != null) scope.setTag('oauth.os_error', osMessage);
              // ポートは固定・errno はタグでの切り分けに留め、文面ゆらぎで分裂
              // させず 1 グループに集約する（#859: fingerprint は現状どおり）。
              scope.fingerprint = ['oauth_server.bind_exhausted'];
            },
          );
        } catch (_) {
          // 計装失敗は握りつぶす（友好エラー表示を優先）。
        }
        if (mounted) {
          setState(
            () => _error =
                'OAuth コールバック用ポート ${e.port} が他プロセスに占有されています。'
                '占有中のアプリを閉じてから再試行してください。',
          );
        }
        return;
      }
      final isCancelled =
          e.toString().contains('CANCELED') ||
          e.toString().contains('cancelled');
      _logLoginStep(
        'login.exception',
        data: {
          'type': e.runtimeType.toString(),
          'isCancelled': isCancelled,
          'reachedAuthenticate': reachedAuthenticate,
          'authenticateReturned': authenticateReturned,
          'usedCachedCreds': usedCachedCreds,
          'isRetry': isRetry,
        },
      );

      // #620 silent recovery: cached client_id が古い redirect_uri (例:
      // capsicum://oauth) で登録されていると、新版 (http://localhost:7099/
      // oauth/callback) で /oauth/authorize を叩いた瞬間に Mastodon が
      // 「invalid_redirect_uri」エラーページを返し、ユーザーには CANCEL
      // としてしか観測できない。cache 由来かつ初回の cancel に限って、
      // cache を破棄して POST /api/v1/apps からやり直す。retry 後の cancel
      // は usedCachedCreds=false (isRetry=true 経路は cache 読みを skip)
      // なのでループしない。
      if (isCancelled &&
          usedCachedCreds &&
          _isMastodon &&
          !isRetry &&
          reachedAuthenticate &&
          !authenticateReturned) {
        _logLoginStep('login.silent_retry.begin');
        try {
          // error_retry と同じ理由で `ref` を使わない (#955)。この経路は
          // 「ブラウザ往復が cancel として観測された」後なので、Android が
          // 往復中にアクティビティを再生成していた場合に State が生きていない。
          await _accountStorage.deleteHostClientCredentials(widget.host);
        } catch (clearErr) {
          _logLoginStep(
            'login.silent_retry.clear_failed',
            data: {'type': clearErr.runtimeType.toString()},
          );
        }
        // ⚠⚠ **再試行だけは画面が生きているときに限る。**5 分の認可待ち
        // timeout は `_OAuthCancelledException` へ変換される（`:503`）ので、
        // **戻るで離れた試行も 5 分後にここへ落ちてくる**。`_login` は冒頭で
        // 無条件に `setState` を呼ぶため、dispose 済みでは `_element!` が null で
        // 必ず例外になり、**未処理例外として Sentry に上がる**（`isRetry` は
        // 多重起動ガードも素通りするので手前でも止まらない）。
        //
        // ⚠ **上の資格情報の削除はガードしない。**あちらは State が死んでいても
        // 走るべき側 —— #620 は「Android が往復中にアクティビティを再生成した」
        // ケースを想定しており、次回の手動ログインを通すために古い creds を
        // 捨てておく必要がある（`ref` を使っていないのはそのため）。
        if (!mounted) {
          _logLoginStep('login.silent_retry.abandoned');
          return;
        }
        await _login(isRetry: true);
        _logLoginStep(
          'login.silent_retry.end',
          data: {'completed': _loginCompleted},
        );
        return;
      }

      // 待っても認証シートを開けなかった (#1260)。⚠ **手入力のフォールバックへ
      // 進めない** —— ブラウザを開いていないので、貼るコードを利用者が持って
      // いるはずがない。🔴 以前はここを素通りして、キャンセルしただけの人に
      // 「認可コードを貼ってください」と出していた。
      if (isWebAuthPresenterBusy(e)) {
        Sentry.captureException(
          scrubException(e),
          stackTrace: st,
          withScope: (scope) {
            scope.setTag('login.failure_kind', 'presenter_busy');
            scope.setTag('login.backend', widget.backendType.name);
          },
        );
        if (mounted) {
          setState(() => _error = 'ログイン画面を開けませんでした。もう一度お試しください。');
        }
        return;
      }

      // User cancelled the browser or redirect failed.
      var fallbackSucceeded = false;
      if (!_loginCompleted && adapter != null && oauthExtra.isNotEmpty) {
        fallbackAttempted = true;
        // For MiAuth, the session may already be approved on the server
        // even when the redirect back to the app fails (Android 12+ Custom Tab
        // issues, etc.). Try completing the login as a fallback.
        if (!_isMastodon) {
          _logLoginStep('fallback.miauth.begin');
          final ok = await _tryMiAuthFallback(adapter, oauthExtra);
          _logLoginStep('fallback.miauth.end', data: {'ok': ok});
          if (ok) {
            fallbackSucceeded = true;
            return;
          }
        }

        // For Mastodon OAuth, prompt the user to manually enter the
        // authorization code from the browser URL bar.
        if (_isMastodon) {
          _logLoginStep('fallback.mastodon.begin');
          final ok = await _tryManualCodeFallback(
            adapter as LoginSupport,
            oauthExtra,
          );
          _logLoginStep('fallback.mastodon.end', data: {'ok': ok});
          if (ok) {
            fallbackSucceeded = true;
            return;
          }
        }
      }

      if (isCancelled) {
        // User cancelled (or redirect failed). Only report to Sentry when a
        // fallback was attempted and also failed — that is the #276 signal
        // we actually want to investigate.
        if (fallbackAttempted && !fallbackSucceeded) {
          Sentry.captureException(
            scrubException(e),
            stackTrace: st,
            withScope: (scope) {
              scope.setTag('login.stage', 'fallback_failed_after_cancel');
              scope.setTag('login.backend', widget.backendType.name);
              scope.setTag(
                'login.reachedAuthenticate',
                reachedAuthenticate.toString(),
              );
            },
          );
        }
      } else {
        // #644: キャンセル以外の例外を例外種別で分類し、文言を出し分ける。
        // 旧実装はすべて「通信に失敗しました」とし、Keychain 保存失敗
        // (#643) 等を通信エラーと誤診させていた。
        final failure = classifyLoginFailure(e);
        debugLogException('Login error (${failure.kind.name})', e);
        // ⚠⚠ **もう一度押せるように戻す (#1394)。**`_finishLogin` は先頭で
        // `_loginCompleted` を立てるので、その後の保存（キーリング）が失敗すると
        // 旗が立ったまま残り、**次に押しても `_login` の 1 行目で黙って抜けて
        // いた**（エラーの表示だけが残り、起動し直すまで戻らない）。
        // ⚠ **ここで戻す。**上の手入力のフォールバックは `!_loginCompleted` で
        // 判定するので、それより前に戻すと保存の失敗で認可コードの入力を求める。
        // `addAccount` まで終わっていれば `context.go` で画面を離れているので、
        // この分岐に来るのは保存しきれていないときだけ。
        _loginCompleted = false;
        Sentry.captureException(
          scrubException(e),
          stackTrace: st,
          withScope: (scope) =>
              scope.setTag('login.failure_kind', failure.kind.name),
        );
        if (mounted) setState(() => _error = failure.message);
      }
    } finally {
      if (mounted) setState(() => _isLoggingIn = false);
      // ⚠⚠ **keep-alive を下ろすのはここ (#1117-A)。**callback を受けた直後では
      // なく、トークン交換と `addAccount`（＋モロヘイヤ検出）まで終わってから。
      // ⚠ `stop` は世代を見るので、2 本目が始まっていれば何もしない。
      await OAuthKeepAlive.stop(_keepAlive);
      // ⚠ **mounted に関わらず降りる (#1112)。**画面が消えていても登録簿は
      // プロセスに残るので、降りないと次の試行が毎回「重なった」と記録され、
      // 死んだ State の後片づけを呼びに行くことになる。
      if (sequence != null) LoginAttempts.release(sequence);
    }
  }

  /// Attempt to complete MiAuth login when the browser redirect failed.
  /// MiAuth sessions can be checked by session ID alone, so the callback
  /// URL parameters are not needed.
  Future<bool> _tryMiAuthFallback(
    DecentralizedBackendAdapter adapter,
    Map<String, String> extra,
  ) async {
    try {
      final loginSupport = adapter as LoginSupport;
      final result = await loginSupport.completeLogin(Uri(), extra);
      _logLoginStep(
        'fallback.miauth.completeLogin',
        data: {'result': result.runtimeType.toString()},
      );
      if (result is LoginSuccess) {
        await _finishLogin(adapter, result);
        return true;
      }
    } catch (e) {
      _logLoginStep(
        'fallback.miauth.exception',
        data: {'type': e.runtimeType.toString()},
      );
      // Fallback failed — let the original error handling proceed.
      if (_releaseAfterFallbackFailure() && mounted) {
        setState(() => _error = classifyLoginFailure(e).message);
      }
    }
    return false;
  }

  /// Prompt the user to manually paste the authorization code when the
  /// browser redirect back to the app failed (Mastodon OAuth only).
  ///
  /// Opens a new browser with `urn:ietf:wg:oauth:2.0:oob` as the redirect
  /// URI so that Mastodon displays the authorization code on screen instead
  /// of redirecting to the custom scheme.
  Future<bool> _tryManualCodeFallback(
    LoginSupport loginSupport,
    Map<String, String> extra,
  ) async {
    if (!mounted) return false;

    const oobRedirect = 'urn:ietf:wg:oauth:2.0:oob';
    final adapter = loginSupport as MastodonAdapter;

    // Show the dialog immediately; re-register the app (to add OOB support)
    // only when the user taps the button.
    var clientId = extra['client_id']!;
    var clientSecret = extra['client_secret']!;
    var oobReady = false;

    Future<void> ensureOobRegistration() async {
      if (oobReady) return;
      try {
        final app = await adapter.client.createApplication(
          clientName: AppConstants.appName,
          redirectUris: '$_redirectUri\n$oobRedirect',
          scopes: extra['scopes']!,
          website: AppConstants.websiteUrl.toString(),
        );
        clientId = app.clientId!;
        clientSecret = app.clientSecret!;
        adapter.setCachedClientCredentials(
          ClientSecretData(clientId: clientId, clientSecret: clientSecret),
        );
        final storage = ref.read(accountStorageProvider);
        // OOB 再登録は `$_redirectUri\n$oobRedirect` の両方を登録するので、
        // 通常フローの redirect_uri (_redirectUri) でも再利用可能。
        await storage.saveHostClientCredentials(
          widget.host,
          clientId,
          clientSecret,
          _redirectUri,
        );
      } catch (e) {
        debugLogException('capsicum: OOB app re-registration failed', e);
      }
      oobReady = true;
    }

    final code = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        final controller = TextEditingController();
        var isLoading = false;
        return StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            return AlertDialog(
              title: const Text('認証コードの入力'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'ブラウザから戻れない場合は、スワイプで'
                      '戻ってください。多くの場合、認証は完了'
                      'しています。\n\n'
                      'ログインできない場合は、下のボタンで'
                      '認証コードを取得して貼り付けてください。',
                    ),
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      child: isLoading
                          ? const Center(
                              child: SizedBox(
                                height: 24,
                                width: 24,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            )
                          : OutlinedButton.icon(
                              onPressed: () async {
                                setDialogState(() => isLoading = true);
                                await ensureOobRegistration();
                                if (!dialogContext.mounted) return;
                                setDialogState(() => isLoading = false);
                                final oobUrl = Uri.https(
                                  widget.host,
                                  '/oauth/authorize',
                                  {
                                    'response_type': 'code',
                                    'client_id': clientId,
                                    'redirect_uri': oobRedirect,
                                    'scope': extra['scopes']!,
                                    // 本経路と同じ判定を使う (#1109)。⚠ ここで
                                    // ref を読まないのは #955（往復後に ref を
                                    // 使わない）のため。
                                    if (_forceLogin) 'force_login': 'true',
                                  },
                                );
                                // 失敗時の SnackBar は共通ヘルパーへ寄せた
                                // (#976)。
                                await launchUrlOrToast(
                                  dialogContext,
                                  oobUrl,
                                  mode: LaunchMode.externalApplication,
                                );
                              },
                              icon: const Icon(Icons.open_in_browser),
                              label: const Text('ブラウザで認証コードを取得'),
                            ),
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: controller,
                      decoration: const InputDecoration(
                        labelText: '認証コード',
                        border: OutlineInputBorder(),
                      ),
                      autofocus: true,
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('キャンセル'),
                ),
                FilledButton(
                  onPressed: () =>
                      Navigator.pop(dialogContext, controller.text.trim()),
                  child: const Text('ログイン'),
                ),
              ],
            );
          },
        );
      },
    );

    _logLoginStep(
      'fallback.mastodon.codeInput',
      data: {'hasCode': code != null && code.isNotEmpty},
    );
    if (code == null || code.isEmpty) return false;

    try {
      // Accept either a bare code or a full callback URL.
      //
      // 旧実装は「capsicum:// 以外は OOB と決め打ち」にしていたが、Linux で
      // `_redirectUri` が `http://localhost:7099/oauth/callback` (#507) に
      // なった結果、ユーザーがブラウザのアドレスバーから localhost callback
      // URL をそのまま貼ると OOB 強制で `invalid_grant` を踏む (#528)。
      // 「元の redirect_uri (custom scheme or localhost) と一致するか」で
      // 判定する形に変更。それ以外 (裸コード含む) は OOB 経由扱い。
      final String extractedCode;
      final bool codeFromOriginalRedirect;
      if (code.contains('code=')) {
        final uri = Uri.parse(code);
        extractedCode = uri.queryParameters['code'] ?? code;
        final isCustomScheme = uri.scheme == 'capsicum';
        final isLocalhostCallback =
            _useLocalhostCallback && uri.toString().startsWith(_redirectUri);
        codeFromOriginalRedirect = isCustomScheme || isLocalhostCallback;
      } else {
        extractedCode = code;
        // 裸コードは OOB ボタン経由とみなす (ブラウザに表示された 6 桁等)。
        codeFromOriginalRedirect = false;
      }

      // 元の redirect_uri 由来のコードなら同じ redirect_uri で交換 (Mastodon
      // の厳格 match 要件)。OOB 経由なら oobRedirect で交換。
      final exchangeExtra = Map<String, String>.from(extra);
      exchangeExtra['redirect_uri'] = codeFromOriginalRedirect
          ? _redirectUri
          : oobRedirect;
      exchangeExtra['client_id'] = clientId;
      exchangeExtra['client_secret'] = clientSecret;
      final callbackUri = Uri(queryParameters: {'code': extractedCode});
      final result = await loginSupport.completeLogin(
        callbackUri,
        exchangeExtra,
      );

      if (result is LoginSuccess) {
        final adapter = loginSupport as DecentralizedBackendAdapter;
        await _finishLogin(adapter, result);
        return true;
      } else if (result is LoginFailure) {
        debugPrint('Manual code login failed: ${result.error}');
        // 承認待ち・メール未確認 (#1320) は、コードの交換までは成功している。
        // 呼び出し側は false を「補助手段も失敗した」として Sentry へ送る
        // (#276 の信号) ので、決着したものとして true を返す。
        final notFunctional = notFunctionalLoginMessage(result.error);
        if (notFunctional != null) {
          final error = result.error as MastodonAccountNotFunctional;
          _logLoginStep(
            'completeLogin.not_functional',
            data: {
              'error_code': error.errorCode,
              // 発行したトークンを無効にできたか (#1372 / #1379)。
              'token_revoke': ?error.tokenRevoke,
            },
          );
          if (mounted) setState(() => _error = notFunctional);
          return true;
        }
        if (mounted) setState(() => _error = '認証コードが正しくありません');
      }
    } catch (e) {
      // DioException の場合 requestOptions.uri に client_secret が載る
      // Mastodon サーバ実装があるため、そのまま debugPrint すると AppImage
      // の AppRun ログ (~/.local/share/capsicum/logs/) に平文で残る (#499)。
      // util/exception_scrub.dart で URL を含まない安全な表現に詰め替える。
      debugLogException('Manual code fallback error', e);
      final savingFailed = _releaseAfterFallbackFailure();
      if (mounted) {
        setState(
          () => _error = savingFailed
              ? classifyLoginFailure(e).message
              : '認証コードが正しくありません',
        );
      }
    }
    return false;
  }

  /// フォールバックの中で投げられたときの後始末（#1394 の取り残し）。
  ///
  /// ⚠⚠ **`_finishLogin` は先頭で `_loginCompleted` を立てる。**フォールバックから
  /// 呼んで保存（キーリング）が失敗すると、ここの `catch` が握るので、`_login` の
  /// エラー分岐（キャンセル以外の側）で戻す処理を通らない。キャンセル扱いの側へ
  /// 進んで旗が立ったまま残り、**次に押しても `_login` の 1 行目で黙って抜ける。**
  ///
  /// 戻り値は「保存の段階で失敗したか」（旗が立っていたか）。true なら原因は
  /// 認可コードではないので、呼び出し側は「認証コードが正しくありません」を出さない。
  bool _releaseAfterFallbackFailure() {
    final savingFailed = _loginCompleted;
    _loginCompleted = false;
    return savingFailed;
  }

  Future<void> _finishLogin(
    DecentralizedBackendAdapter adapter,
    LoginSuccess result,
  ) async {
    _loginCompleted = true;
    final account = Account(
      key: AccountKey(
        type: widget.backendType,
        host: widget.host,
        username: result.user.username,
      ),
      adapter: adapter,
      user: result.user,
      userSecret: result.userSecret,
      clientSecret: result.clientSecret,
      softwareVersion: widget.softwareVersion,
    );

    // Persist client credentials at the host level so they survive
    // account deletion (avoids POST /api/v1/apps on re-login).
    //
    // ここから `addAccount` までは **widget の生死に依存させない** (#930)。
    // 認可は既に成功しているので、画面が消えていても保存は完走させる。
    // `ref` を使わず initState で掴んだ参照を使うのはそのため。
    //
    // ⚠ **保存の直前にも「応答しない」の記憶を捨てる (#1394)。**ブラウザを開く
    // 前の保存でキーリングの作成の画面が出て打ち切られ、ブラウザで認可している
    // 間に作成を済ませた場合、ここで捨てないとトークンを手にしたまま保存を
    // 試さずに失敗し、認可をやり直させることになる。
    SecretServiceProbe.forgetUnresponsive();
    if (result.clientSecret != null) {
      await _accountStorage.saveHostClientCredentials(
        widget.host,
        result.clientSecret!.clientId,
        result.clientSecret!.clientSecret,
        _redirectUri,
      );
    }

    await _accountManager.addAccount(account);
    // 以降は UI 操作なので mounted でガードする。
    //
    // ⚠ **ここで抜けても遷移は落ちない (#1057)。**Android は OAuth のあいだ
    // freezer に凍結されるので、解凍されてトークン交換が完走したときには
    // この画面が消えていることがある。以前はそこで黙って抜け、**アカウント
    // だけ増えて画面はサーバー選択のまま**になっていた。今は `addAccount` が
    // 立てた旗を `routerProvider` の listener が拾って `/home` へ送る（⚠ redirect
    // ではない。`resolveRedirect` の doc のとおり、push で積んだ location は
    // redirect に見えない）。
    // タブの既定（`timeline:home`）も `addAccount` 側へ移してある。
    //
    // ⚠ **画面が生き残ったかを残す (#1057)。**この 1 行が無いと、実機の確認で
    // 「凍結を再現できたのか（＝フォールバックを踏んだのか）」が分からない。
    debugPrint('capsicum: login: addAccount done (screen alive=$mounted)');
    if (!mounted) return;

    context.go('/home');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.host)),
      body: BottomSafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // Server thumbnail
            // 横長ビューポート (macOS / タブレット landscape) で box が
            // 極端に横長になり上下がクリップされていたため、maxWidth 480 で
            // 頭打ちにして中央寄せする (#479)。
            // 候補にバナー(横長)だけでなく iconUrl(正方形ロゴ/favicon)も
            // 含む。バナーは cover で枠を埋め、アイコンは contain で天地を切らない
            // ように、選んだ画像種別に応じて fit を切り替える (#658)。
            if (_serverThumbnail != null)
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Image.network(
                      _serverThumbnail!,
                      height: 160,
                      width: double.infinity,
                      fit: _serverThumbnailFit,
                      errorBuilder: (_, _, _) => const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
            const SizedBox(height: 16),
            // Server name + type
            Center(
              child: Text(
                _serverName ?? widget.host,
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            Center(
              child: Text(
                widget.backendType.displayName,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            // Server description
            if (_serverDescription != null &&
                _serverDescription!.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                _serverDescription!,
                style: Theme.of(context).textTheme.bodyMedium,
                textAlign: TextAlign.center,
                maxLines: 5,
                overflow: TextOverflow.ellipsis,
              ),
            ],
            const SizedBox(height: 24),
            if (_error != null) ...[
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
            ],
            Center(
              child: _isLoggingIn
                  ? const CircularProgressIndicator()
                  : FilledButton.icon(
                      onPressed: _login,
                      icon: const Icon(Icons.open_in_browser),
                      label: const Text('ブラウザでログイン'),
                    ),
            ),
            // ⚠ **待っているあいだも「何をすればいいか」を出す (#1111)。**3 分の
            // 打ち切り通知をタップして戻ってきた人のうち、**まだ承認していない
            // 人**にはここしか手がかりが無く、従来はホイールが回っているだけの
            // 画面だった（実機検証で pooza が実際にそうした）。⚠ **前面に出た
            // ことで凍結は解けている**ので、ブラウザに戻って承認すればそのまま
            // 完了する——それを伝えていなかっただけ。
            //
            // ⚠ **「もう一度ボタンを押してください」とは書かない。**待機中は
            // 多重起動ガード (#813) が弾くので、押しても何も起きない。
            if (_isLoggingIn) ...[
              const SizedBox(height: 16),
              Text(
                'ブラウザで承認すると、この画面に戻ります。\n'
                'まだ承認していない場合は、ブラウザに戻って承認してください。',
                style: Theme.of(context).textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
            ],
            // ⚠ **3 分の制限を隠さずに書く (#1108)。**認可を待つあいだ
            // capsicum を凍結させないための foreground service は
            // `shortService` 型で、**OS が約 3 分で打ち切る**。超えると凍結され
            // 得るので、承認しても自動で戻らない（＝ #1108 以前の挙動）。
            // ⚠ この文はブラウザへ移った瞬間に見えなくなるので、**これだけに
            // 頼らない**。打ち切りの瞬間に通知でも案内する
            // （`OAuthKeepAliveService.postReturnHint`）。
            // ⚠ Akkoma は、ブラウザでログインしているアカウントで欄を出さずに
            // 入る (#1464)。システムブラウザを使う端末（デスクトップ・Android）
            // では、別のアカウントを足す前にブラウザでログアウトしてもらう。
            if (_useLocalhostCallback && _akkomaHostWithAccount) ...[
              const SizedBox(height: 16),
              Text(
                'Akkoma では、ブラウザでログインしているアカウントで、そのまま'
                '入ります。別のアカウントを追加するときは、先にブラウザで'
                ' ${widget.host} からログアウトしてください。',
                style: Theme.of(context).textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
            ],
            if (OAuthKeepAlive.isSupported && !_isLoggingIn) ...[
              const SizedBox(height: 16),
              Text(
                'ブラウザでの承認は 3 分以内に済ませてください。'
                '時間がかかると、承認しても自動で戻れないことがあります。',
                style: Theme.of(context).textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
