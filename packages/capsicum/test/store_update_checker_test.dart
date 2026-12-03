import 'package:capsicum/src/service/store_update_checker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// #1416: ストア版の Windows / Android で、ストアに新しい版があれば知らせる。
///
/// ⚠ ストア以外から入れた版・debug ビルド・ネイティブが古い版では、どれも黙って
/// 出さない（起動の経路で騒がない）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const windows = MethodChannel('capsicum/store_iap');
  const android = MethodChannel('net.shrieker.capsicum/store_update');

  void answer(
    MethodChannel channel,
    Future<Object?> Function(MethodCall call) handler,
  ) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, handler);
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
  }

  tearDown(() => StoreUpdateChecker.platformOverride = null);

  group('Windows', () {
    setUp(() => StoreUpdateChecker.platformOverride = TargetPlatform.windows);

    test('Store に更新があれば、ストア名の入った文面で知らせる', () async {
      final calls = <String>[];
      answer(windows, (call) async {
        calls.add(call.method);
        return {'available': true, 'stage': 'ok', 'hresult': 0};
      });

      final info = await StoreUpdateChecker.check();

      expect(calls, ['checkAppUpdate']);
      expect(info?.message, 'Microsoft Store に新しいバージョンがあります');
      expect(info?.actionLabel, 'ストアを開く');
      expect(
        info?.url.toString(),
        'ms-windows-store://pdp/?productid=9NP2GR7M2W6P',
      );
    });

    test('更新が無ければ出さない', () async {
      answer(windows, (_) async => {'available': false, 'stage': 'ok'});
      expect(await StoreUpdateChecker.check(), isNull);
    });

    test('⚠ Store が取れない（自前で配った版など）なら出さない', () async {
      answer(
        windows,
        (_) async => {'available': false, 'stage': 'no_context', 'hresult': 0},
      );
      expect(await StoreUpdateChecker.check(), isNull);
    });

    test('⚠ ネイティブが古い（口が無い）なら黙って出さない', () async {
      answer(windows, (_) async => throw MissingPluginException());
      expect(await StoreUpdateChecker.check(), isNull);
    });
  });

  group('Android', () {
    setUp(() => StoreUpdateChecker.platformOverride = TargetPlatform.android);

    test('Play に更新があれば、Play のページへの導線で知らせる', () async {
      answer(android, (_) async => {'available': true, 'stage': 'ok'});

      final info = await StoreUpdateChecker.check();

      expect(info?.message, 'Google Play に新しいバージョンがあります');
      expect(info?.actionLabel, 'ストアを開く');
      expect(
        info?.url.toString(),
        'https://play.google.com/store/apps/details?id=net.shrieker.capsicum',
      );
    });

    test('⚠ Play 以外から入れた版（失敗で返る）なら出さない', () async {
      answer(
        android,
        (_) async => {
          'available': false,
          'stage': 'failure',
          'error': 'InstallException',
        },
      );
      expect(await StoreUpdateChecker.check(), isNull);
    });

    test('⚠ 例外でも黙って出さない', () async {
      answer(android, (_) async => throw PlatformException(code: 'boom'));
      expect(await StoreUpdateChecker.check(), isNull);
    });
  });

  test('iOS / macOS では確かめない（#1417）', () async {
    StoreUpdateChecker.platformOverride = TargetPlatform.iOS;
    expect(StoreUpdateChecker.isSupported, isFalse);
    expect(await StoreUpdateChecker.check(), isNull);
  });
}
