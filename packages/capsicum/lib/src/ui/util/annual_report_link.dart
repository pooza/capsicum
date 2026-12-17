import 'dart:async';

import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../model/account.dart';
import '../../provider/annual_report_provider.dart';
import '../../service/sentry_op_failure.dart';
import '../../url_helper.dart';
import '../../util/oauth_scope_error.dart';
import 'launch_url_toast.dart';
import 'op_error.dart';

/// 作成を待つときの問い合わせの間隔。サーバーの `Mastodon-Async-Refresh` の
/// `retry` と同じ 2 秒。
const annualReportPollInterval = Duration(seconds: 2);

/// 作成を待つ回数の上限（2 秒 × 30 ＝ 最長 1 分）。
const annualReportPollLimit = 30;

/// まとめを開けなかった理由（利用者に見せる文）。
class AnnualReportUnavailable implements Exception {
  const AnnualReportUnavailable(this.message);

  final String message;

  @override
  String toString() => 'AnnualReportUnavailable($message)';
}

/// [year] のまとめの共有ページの URL を求める (#1467)。
///
/// - `available` → URL を引く
/// - `eligible` → 作成を依頼して、`available` になるまで待つ
/// - `generating` → `available` になるまで待つ
/// - `ineligible` / 口が無い → [AnnualReportUnavailable]
///
/// [isCancelled] が true を返したら、待つのをやめて null を返す。
/// [wait] はテストで待ち時間を飛ばすために差し替える。
Future<Uri?> resolveAnnualReportUrl(
  AnnualReportSupport support,
  int year, {
  bool Function()? isCancelled,
  Future<void> Function(Duration)? wait,
}) async {
  final delay = wait ?? Future<void>.delayed;
  var state = await support.getAnnualReportState(year);
  if (state == AnnualReportState.eligible) {
    await support.generateAnnualReport(year);
    state = AnnualReportState.generating;
  }
  var polls = 0;
  while (state != AnnualReportState.available) {
    if (state == null || state == AnnualReportState.ineligible) {
      throw const AnnualReportUnavailable('今は Wrapstodon を見られません');
    }
    if (polls >= annualReportPollLimit) {
      throw const AnnualReportUnavailable(
        'Wrapstodon の作成に時間がかかっています。しばらくしてから、もう一度開いてください',
      );
    }
    if (isCancelled?.call() ?? false) return null;
    await delay(annualReportPollInterval);
    if (isCancelled?.call() ?? false) return null;
    polls++;
    state = await support.getAnnualReportState(year);
  }
  final url = await support.getAnnualReportShareUrl(year);
  if (url == null) {
    throw const AnnualReportUnavailable('Wrapstodon の URL を取得できませんでした');
  }
  return url;
}

/// [account] の今年の Wrapstodon をブラウザで開く (#1467)。ドロワー・メニュー
/// バーの項目と、「年間まとめ」の通知のタップから呼ぶ。
///
/// ⚠ **開くたびに API から URL を取り直す。**Web はホームのお知らせ枠を閉じると
/// 二度と開けなくなる。capsicum には URL を持たせない。
///
/// ⚠ **既読（`POST /:year/read`）は送らない。**Web のお知らせ枠が消える。
///
/// ⚠ 共有ページ（`/@user/wrapstodon/…`）は**本文のリンクの処理に通さない**。
/// `/@user` の形なのでプロフィールとしてアプリ内で開かれうる。
Future<void> openAnnualReport(BuildContext context, Account account) async {
  final adapter = account.adapter;
  if (adapter is! AnnualReportSupport) return;
  final support = adapter as AnnualReportSupport;
  // ⚠ 待っている間にもう一度押されたら無視する（v2.18 のリリース前レビュー）。
  // デスクトップのメニューバーはモーダルの最中でも押せる。
  // ⚠ ダイアログが閉じた時点（キャンセル・戻る）でも外す。後始末（通信の
  // 応答・待ち時間）が終わるまで外さないと、キャンセル直後に押し直しても何も
  // 起きない（2 回目のレビュー）。
  final key = account.key.toStorageKey();
  if (!_openingAnnualReports.add(key)) return;
  // ⚠ 外すのはこの呼び出しにつき 1 回だけ（Codex P2）。閉じた時点で外したあと、
  // 後始末の finally がもう一度外すと、その間に始まった次の呼び出しのガードまで
  // 消してしまう。
  var released = false;
  void release() {
    if (released) return;
    released = true;
    _openingAnnualReports.remove(key);
  }

  try {
    await _openAnnualReport(context, account, support, onDialogClosed: release);
  } finally {
    release();
  }
}

/// 開いている途中のアカウント（ストレージキー）。
final _openingAnnualReports = <String>{};

Future<void> _openAnnualReport(
  BuildContext context,
  Account account,
  AnnualReportSupport support, {
  required void Function() onDialogClosed,
}) async {
  final year = annualReportYear();
  // ⚠ ref ではなくコンテナを先に捕まえる。通知のタイルから呼ぶと、待つ間に
  // タイルが破棄されうる（破棄後の ref は使えない）。
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context, rootNavigator: true);

  var cancelled = false;
  var dialogOpen = true;
  // ⚠ 閉じるときは自分のダイアログの route を外す。一番上を pop すると、待つ
  // 間に上へ積まれた別の画面を閉じてしまう（v2.18 のリリース前レビュー）。
  // ⚠⚠ route は自分で作って積む（showDialog に任せない）。中身の build で
  // 捕まえる形だと、最初のフレームより前に失敗が返ったとき route が手元に無く、
  // ダイアログが閉じずに残る（2 回目のレビュー）。
  final dialogRoute = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    barrierColor: Theme.of(context).dialogTheme.barrierColor ?? Colors.black54,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: (ctx) => AlertDialog(
      content: Row(
        children: [
          const SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(strokeWidth: 3),
          ),
          const SizedBox(width: 16),
          Expanded(child: Text('Wrapstodon $year を準備しています…')),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () {
            cancelled = true;
            Navigator.of(ctx).pop();
          },
          child: const Text('キャンセル'),
        ),
      ],
    ),
  );
  unawaited(
    navigator.push(dialogRoute).whenComplete(() {
      // 戻るボタンで閉じられたときも、待つのをやめる。
      cancelled = true;
      dialogOpen = false;
      onDialogClosed();
    }),
  );

  void closeDialog() {
    if (!dialogOpen) return;
    dialogOpen = false;
    if (dialogRoute.isActive) navigator.removeRoute(dialogRoute);
  }

  Uri? url;
  try {
    url = await resolveAnnualReportUrl(
      support,
      year,
      isCancelled: () => cancelled,
    );
  } on AnnualReportUnavailable catch (e) {
    closeDialog();
    // ⚠ キャンセルしたあとに失敗が返っても、何も出さない（v2.18 のリリース前
    // レビュー）。
    if (cancelled) return;
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
    return;
  } catch (e, st) {
    closeDialog();
    if (cancelled) return;
    final scope = isOAuthScopeError(e);
    if (!scope) {
      reportOpFailure(
        tagKey: 'annual_report.op',
        operation: 'open',
        error: e,
        stackTrace: st,
        account: account,
      );
    }
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          scope
              ? oauthScopeErrorMessage
              : 'Wrapstodon を開けませんでした\n${summarizeOpError(e)}',
        ),
      ),
    );
    return;
  } finally {
    // 作成を依頼したあとは状態が変わっているので、項目の出し分けを引き直す。
    container.invalidate(annualReportStateProvider(account.key.toStorageKey()));
  }
  if (cancelled || url == null) return;
  closeDialog();
  // ⚠ 通知のタイルから呼ぶと、待つ間にタイルが破棄されうる。そのときは root の
  // navigator の context で開く（黙って何も開かないのを避ける・v2.18 の
  // リリース前レビュー）。
  final launchContext = context.mounted
      ? context
      : (navigator.mounted ? navigator.context : null);
  if (launchContext == null || !launchContext.mounted) return;
  await launchUrlOrToast(
    launchContext,
    url,
    mode: LaunchMode.externalApplication,
  );
}
