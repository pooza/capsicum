import 'dart:async';
import 'dart:io';

import 'package:capsicum/src/service/store_update_checker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/dart_source.dart';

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

  group('#1417 iOS / macOS（iTunes の lookup）', () {
    final now = DateTime.utc(2026, 12, 7, 12);
    Map<String, dynamic> lookup({
      String version = '2.17.0',
      String? released = '2026-12-05T18:39:49Z',
      String minimumOs = '15.0',
    }) => {
      'version': version,
      'currentVersionReleaseDate': ?released,
      'minimumOsVersion': minimumOs,
    };
    bool available(
      Map<String, dynamic> l, {
      String current = '2.16.0',
      String os = 'Version 18.1 (Build 22B83)',
    }) => StoreUpdateChecker.appleUpdateAvailable(
      l,
      currentVersion: current,
      osVersion: os,
      now: now,
    );

    test('ストアの版が新しく、公開から 24 時間経っていれば出す', () {
      expect(available(lookup()), isTrue);
    });

    test('同じ版・古い版では出さない（TestFlight の新しい版を含む）', () {
      expect(available(lookup(), current: '2.17.0'), isFalse);
      expect(available(lookup(), current: '2.18.0'), isFalse);
    });

    test('⚠ 公開から 24 時間経つまでは出さない（lookup のずれ）', () {
      expect(available(lookup(released: '2026-12-06T13:00:00Z')), isFalse);
      expect(available(lookup(released: '2026-12-06T12:00:00Z')), isTrue);
    });

    test('公開日時が読めなければ出さない', () {
      expect(available(lookup(released: null)), isFalse);
      expect(available(lookup(released: 'yesterday')), isFalse);
    });

    test('⚠ 端末の OS が最低版に届かなければ出さない（開いても更新できない）', () {
      expect(available(lookup(minimumOs: '19.0')), isFalse);
      expect(available(lookup(minimumOs: '18.1')), isTrue);
      // macOS の形。
      expect(
        available(lookup(minimumOs: '12.0'), os: 'Version 15.1 (Build 24B83)'),
        isTrue,
      );
      // OS の版が読めなければ、この条件では止めない。
      expect(available(lookup(minimumOs: '19.0'), os: 'unknown'), isTrue);
    });

    group('check()', () {
      final asked = <bool>[];
      final originalRelease = StoreUpdateChecker.isReleaseBuild;
      final originalLookup = StoreUpdateChecker.appleLookup;
      final originalVersion = StoreUpdateChecker.currentVersion;
      final originalOs = StoreUpdateChecker.osVersion;
      setUp(() {
        asked.clear();
        StoreUpdateChecker.isReleaseBuild = () => true;
        StoreUpdateChecker.currentVersion = () async => '2.16.0';
        StoreUpdateChecker.osVersion = () => 'Version 18.1 (Build 22B83)';
        StoreUpdateChecker.appleLookup = ({required bool mac}) async {
          asked.add(mac);
          return lookup(released: '2026-11-01T00:00:00Z');
        };
      });
      tearDown(() {
        StoreUpdateChecker.isReleaseBuild = originalRelease;
        StoreUpdateChecker.appleLookup = originalLookup;
        StoreUpdateChecker.currentVersion = originalVersion;
        StoreUpdateChecker.osVersion = originalOs;
      });

      test(
        'iOS は App Store、macOS は Mac App Store（desktopSoftware）を引く',
        () async {
          StoreUpdateChecker.platformOverride = TargetPlatform.iOS;
          expect(StoreUpdateChecker.isSupported, isTrue);
          expect(StoreUpdateChecker.storeName, 'App Store');
          expect(
            await StoreUpdateChecker.check(),
            StoreUpdateChecker.iosNotice,
          );
          StoreUpdateChecker.platformOverride = TargetPlatform.macOS;
          expect(StoreUpdateChecker.storeName, 'Mac App Store');
          expect(
            await StoreUpdateChecker.check(),
            StoreUpdateChecker.macNotice,
          );
          expect(asked, [false, true]);
          expect(StoreUpdateChecker.macNotice.url.scheme, 'macappstore');
        },
      );

      test('⚠ debug ビルドでは聞かない', () async {
        StoreUpdateChecker.platformOverride = TargetPlatform.iOS;
        StoreUpdateChecker.isReleaseBuild = () => false;
        expect(await StoreUpdateChecker.check(), isNull);
        expect(asked, isEmpty);
      });

      test('引けない・落ちるときは黙って出さない', () async {
        StoreUpdateChecker.platformOverride = TargetPlatform.iOS;
        StoreUpdateChecker.appleLookup = ({required bool mac}) async => null;
        expect(await StoreUpdateChecker.check(), isNull);
        StoreUpdateChecker.appleLookup = ({required bool mac}) async =>
            throw Exception('offline');
        expect(await StoreUpdateChecker.check(), isNull);
      });
    });
  });

  group('#1438 失敗の計装（Windows の release ビルドだけ）', () {
    final sent = <(String, int)>[];
    final originalRelease = StoreUpdateChecker.isReleaseBuild;
    final originalSend = StoreUpdateChecker.sendWarning;

    setUp(() {
      sent.clear();
      StoreUpdateChecker.isReleaseBuild = () => true;
      StoreUpdateChecker.sendWarning = (stage, hresult) =>
          sent.add((stage, hresult));
    });
    tearDown(() {
      StoreUpdateChecker.isReleaseBuild = originalRelease;
      StoreUpdateChecker.sendWarning = originalSend;
    });

    test('Windows の exception は hresult を添えて送る', () async {
      StoreUpdateChecker.platformOverride = TargetPlatform.windows;
      answer(
        windows,
        (_) async => {
          'available': false,
          'stage': 'exception',
          'hresult': -2143330041,
        },
      );
      expect(await StoreUpdateChecker.check(), isNull);
      expect(sent, [('exception', -2143330041)]);
    });

    test('Windows の timeout も送る', () async {
      StoreUpdateChecker.platformOverride = TargetPlatform.windows;
      answer(
        windows,
        (_) async => {'available': false, 'stage': 'timeout', 'hresult': 0},
      );
      await StoreUpdateChecker.check();
      expect(sent, [('timeout', 0)]);
    });

    test('⚠ no_context と成功は送らない', () async {
      StoreUpdateChecker.platformOverride = TargetPlatform.windows;
      answer(
        windows,
        (_) async => {'available': false, 'stage': 'no_context', 'hresult': 0},
      );
      await StoreUpdateChecker.check();
      answer(
        windows,
        (_) async => {'available': true, 'stage': 'ok', 'hresult': 0},
      );
      await StoreUpdateChecker.check();
      expect(sent, isEmpty);
    });

    test('#1461 Dart 側の timeout / PlatformException も送る', () {
      StoreUpdateChecker.reportWindowsDartFailure(TimeoutException('x'));
      StoreUpdateChecker.reportWindowsDartFailure(PlatformException(code: 'e'));
      expect(sent, [('dart_timeout', 0), ('platform_exception', 0)]);
    });

    test('⚠ Dart 側でも、口が無い（MissingPlugin）は送らない', () async {
      StoreUpdateChecker.platformOverride = TargetPlatform.windows;
      answer(windows, (_) async => throw MissingPluginException());
      expect(await StoreUpdateChecker.check(), isNull);
      expect(sent, isEmpty);
    });

    test('Windows で PlatformException が来たら check から送る', () async {
      StoreUpdateChecker.platformOverride = TargetPlatform.windows;
      answer(windows, (_) async => throw PlatformException(code: 'boom'));
      expect(await StoreUpdateChecker.check(), isNull);
      expect(sent, [('platform_exception', 0)]);
    });

    test('⚠ debug ビルドでは送らない', () async {
      StoreUpdateChecker.isReleaseBuild = () => false;
      StoreUpdateChecker.platformOverride = TargetPlatform.windows;
      answer(
        windows,
        (_) async => {'available': false, 'stage': 'exception', 'hresult': 5},
      );
      await StoreUpdateChecker.check();
      expect(sent, isEmpty);
    });

    test('⚠ Android の失敗は送らない（Play の無い端末で定常的に起きる）', () async {
      StoreUpdateChecker.platformOverride = TargetPlatform.android;
      answer(
        android,
        (_) async => {
          'available': false,
          'stage': 'failure',
          'error': 'InstallException',
        },
      );
      await StoreUpdateChecker.check();
      answer(
        android,
        (_) async => {'available': false, 'stage': 'exception', 'error': 'X'},
      );
      await StoreUpdateChecker.check();
      expect(sent, isEmpty);
    });
  });

  // #1461: 設定の説明は 1 か所で組む。名前が無いときに「null に…」と出さない。
  group('settingSubtitle', () {
    test('ストアの名前を入れる', () {
      StoreUpdateChecker.platformOverride = TargetPlatform.android;
      expect(
        StoreUpdateChecker.settingSubtitle(),
        'Google Play に新しいバージョンがあれば通知します',
      );
    });

    test('⚠ 名前が無いビルドでも null と出さない', () {
      StoreUpdateChecker.platformOverride = TargetPlatform.linux;
      expect(StoreUpdateChecker.storeName, isNull, reason: '前提');
      expect(StoreUpdateChecker.settingSubtitle(), isNot(contains('null')));
    });

    test('直配のビルドは GitHub Releases と書く (#1473)', () {
      expect(
        StoreUpdateChecker.settingSubtitle(direct: true),
        startsWith('GitHub Releases'),
      );
    });

    test('⚠ 2 つの設定画面は、どちらもここの文言を出す (#1473)', () {
      for (final path in const [
        'lib/src/ui/screen/settings_screen.dart',
        'lib/src/ui/screen/settings/desktop_settings_screen.dart',
      ]) {
        final source = maskComments(File(path).readAsStringSync());
        expect(source, contains("Text('起動時に新しいバージョンを確認')"), reason: path);
        expect(
          source,
          contains('StoreUpdateChecker.settingSubtitle()'),
          reason: path,
        );
        expect(source, isNot(contains('があれば通知します')), reason: path);
      }
    });
  });
}
