import 'package:capsicum/src/provider/annual_report_provider.dart';
import 'package:capsicum/src/ui/util/annual_report_link.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_test/flutter_test.dart';

/// #1467: 年間まとめ（Wrapstodon）を開く流れ。
class _FakeSupport with AnnualReportSupport {
  _FakeSupport(this.states, {this.url});

  /// 問い合わせるたびに先頭から 1 つずつ返す（最後の値は使い回す）。
  final List<AnnualReportState?> states;
  final Uri? url;
  var stateCalls = 0;
  var generateCalls = 0;

  @override
  Future<AnnualReportState?> getAnnualReportState(int year) async {
    final i = stateCalls < states.length ? stateCalls : states.length - 1;
    stateCalls++;
    return states[i];
  }

  @override
  Future<void> generateAnnualReport(int year) async => generateCalls++;

  @override
  Future<Uri?> getAnnualReportShareUrl(int year) async => url;
}

final _url = Uri.parse('https://mstdn.example/@me/wrapstodon/2026/abc');

Future<void> _noWait(Duration _) async {}

void main() {
  group('annualReportYear', () {
    test('12 月はその年', () {
      expect(annualReportYear(DateTime.utc(2026, 12, 31, 23)), 2026);
    });

    test('⚠⚠ 1 月（UTC）は前の年（作成済みのまとめを開けるように）', () {
      expect(annualReportYear(DateTime.utc(2027)), 2026);
      expect(annualReportYear(DateTime.utc(2027, 1, 31, 23)), 2026);
      expect(annualReportYear(DateTime.utc(2027, 2)), 2027, reason: '対照群');
    });

    test('⚠ 端末の地域時刻ではなく UTC で切る', () {
      // JST の 2027-02-01 08:00 は UTC ではまだ 1 月。
      final jst = DateTime.parse('2027-02-01T08:00:00+09:00');
      expect(annualReportYear(jst), 2026);
    });
  });

  group('annualReportVisible', () {
    test('ineligible と null は出さない', () {
      expect(annualReportVisible(null), isFalse);
      expect(annualReportVisible(AnnualReportState.ineligible), isFalse);
    });

    test('作成済み・作れる・作成中は出す', () {
      expect(annualReportVisible(AnnualReportState.available), isTrue);
      expect(annualReportVisible(AnnualReportState.eligible), isTrue);
      expect(annualReportVisible(AnnualReportState.generating), isTrue);
    });
  });

  group('resolveAnnualReportUrl', () {
    test('作成済みなら作成を依頼せずに URL を返す', () async {
      final support = _FakeSupport([AnnualReportState.available], url: _url);
      expect(await resolveAnnualReportUrl(support, 2026, wait: _noWait), _url);
      expect(support.generateCalls, 0);
    });

    test('作れるなら作成を依頼し、できあがりを待ってから URL を返す', () async {
      final support = _FakeSupport([
        AnnualReportState.eligible,
        AnnualReportState.generating,
        AnnualReportState.available,
      ], url: _url);
      expect(await resolveAnnualReportUrl(support, 2026, wait: _noWait), _url);
      expect(support.generateCalls, 1);
      expect(support.stateCalls, 3);
    });

    test('作成中なら依頼し直さずに待つ', () async {
      final support = _FakeSupport([
        AnnualReportState.generating,
        AnnualReportState.available,
      ], url: _url);
      expect(await resolveAnnualReportUrl(support, 2026, wait: _noWait), _url);
      expect(support.generateCalls, 0);
    });

    test('見られない（期間外・口が無い）なら理由を返す', () async {
      for (final state in [AnnualReportState.ineligible, null]) {
        final support = _FakeSupport([state], url: _url);
        await expectLater(
          resolveAnnualReportUrl(support, 2026, wait: _noWait),
          throwsA(isA<AnnualReportUnavailable>()),
        );
      }
    });

    test('⚠ 待ちきれなければ打ち切る（問い合わせ続けない）', () async {
      final support = _FakeSupport([AnnualReportState.generating], url: _url);
      await expectLater(
        resolveAnnualReportUrl(support, 2026, wait: _noWait),
        throwsA(isA<AnnualReportUnavailable>()),
      );
      expect(support.stateCalls, annualReportPollLimit + 1);
    });

    test('キャンセルされたら待つのをやめて null', () async {
      final support = _FakeSupport([AnnualReportState.generating], url: _url);
      var cancelled = false;
      final result = await resolveAnnualReportUrl(
        support,
        2026,
        isCancelled: () => cancelled,
        wait: (_) async => cancelled = true,
      );
      expect(result, isNull);
      expect(support.stateCalls, 1);
    });

    test('作成済みなのに URL が無ければ理由を返す', () async {
      final support = _FakeSupport([AnnualReportState.available]);
      await expectLater(
        resolveAnnualReportUrl(support, 2026, wait: _noWait),
        throwsA(isA<AnnualReportUnavailable>()),
      );
    });
  });
}
