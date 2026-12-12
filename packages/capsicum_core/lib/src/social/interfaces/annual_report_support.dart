/// 年間まとめ（Mastodon の Wrapstodon）の状態 (#1467)。
///
/// サーバーの `GET /api/v1/annual_reports/:year/state` の値をそのまま写す。
enum AnnualReportState {
  /// 作成済み。共有ページの URL を引ける。
  available,

  /// まだ作っていないが、作れる。
  eligible,

  /// 作成中。
  generating,

  /// 見られない（期間外・サーバーで機能がオフ・条件を満たさない）。
  ineligible,
}

/// 年間まとめ（Wrapstodon）への導線 (#1467)。
///
/// ⚠ **まとめの中身は capsicum では描かない。**共有ページ（ログイン不要）を
/// ブラウザで開くだけなので、ここが持つのは状態・作成の依頼・URL の 3 つ。
///
/// ⚠ **既読にする `POST /:year/read` は持たない。**呼ぶと Web のホームの
/// お知らせ枠が消える（Web 側で二度と開けなくなる）副作用がある。
abstract mixin class AnnualReportSupport {
  /// [year] のまとめの状態。⚠ **口が無いサーバー（古い Mastodon・Akkoma）では
  /// null を返す**（例外にしない）。呼び出し側は null と
  /// [AnnualReportState.ineligible] を同じく「出さない」と読む。
  Future<AnnualReportState?> getAnnualReportState(int year);

  /// [year] のまとめの作成を依頼する。非同期で、終わりは
  /// [getAnnualReportState] が [AnnualReportState.available] になるのを待つ。
  Future<void> generateAnnualReport(int year);

  /// [year] のまとめの共有ページの URL。作成済みでなければ null。
  Future<Uri?> getAnnualReportShareUrl(int year);
}
