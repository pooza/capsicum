import 'package:capsicum/src/model/account.dart';
import 'package:capsicum/src/model/account_key.dart';
import 'package:capsicum/src/provider/account_manager_provider.dart';
import 'package:capsicum/src/provider/annual_report_provider.dart';
import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _Mastodon extends Mock implements MastodonAdapter {}

class _Accounts extends AccountManagerNotifier {
  _Accounts(this.account);
  final Account account;

  @override
  AccountManagerState build() =>
      AccountManagerState(accounts: [account], current: account);
}

/// #1473: Wrapstodon の状態は年ごとに引く。
void main() {
  test('⚠ 年が替わったら、前の年の「見られる」を使い回さない', () async {
    final adapter = _Mastodon();
    when(
      () => adapter.getAnnualReportState(2026),
    ).thenAnswer((_) async => AnnualReportState.available);
    when(
      () => adapter.getAnnualReportState(2027),
    ).thenAnswer((_) async => AnnualReportState.ineligible);
    const key = AccountKey(
      type: BackendType.mastodon,
      host: 'local.example',
      username: 'pooza',
    );
    final container = ProviderContainer(
      overrides: [
        accountManagerProvider.overrideWith(
          () => _Accounts(
            Account(
              key: key,
              adapter: adapter,
              user: const User(id: '1', username: 'pooza'),
              userSecret: const UserSecret(accessToken: 'token'),
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    Future<AnnualReportState?> state(int year) => container.read(
      annualReportStateProvider((
        storageKey: key.toStorageKey(),
        year: year,
      )).future,
    );
    expect(await state(2026), AnnualReportState.available);
    expect(await state(2027), AnnualReportState.ineligible);
  });
}
