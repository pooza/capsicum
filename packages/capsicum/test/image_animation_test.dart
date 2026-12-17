import 'dart:async';

import 'package:battery_plus/battery_plus.dart';
import 'package:capsicum/src/provider/image_animation_provider.dart';
import 'package:capsicum/src/provider/preferences_provider.dart';
import 'package:capsicum/src/ui/widget/animated_image_gate.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// #1427: 動く画像を、設定と電源の状態に合わせて止める。
class _FakeSource implements PowerStateSource {
  final controller = StreamController<BatteryState>.broadcast();
  bool saving = false;
  bool savingThrows = false;

  @override
  Stream<BatteryState> get stateChanges => controller.stream;

  @override
  Future<bool> get isSaving async {
    if (savingThrows) throw UnimplementedError();
    return saving;
  }
}

/// battery_plus の Linux 実装 + upower と同じ形の偽物 (#1469)。
///
/// 購読の開始時（`onListen`）に「機器が足された」シグナルの購読を始め、
/// 足された機器の読み込みが非同期で投げる（HID 機器の電池にプロパティの口が
/// 無い）。その例外は購読のストリームに流れず、購読を始めたゾーンの未処理
/// エラーになる。
class _UPowerLikeSource implements PowerStateSource {
  final devices = StreamController<String>.broadcast();
  late final controller = StreamController<BatteryState>.broadcast(
    onListen: () {
      devices.stream.listen((path) async {
        await Future<void>.delayed(Duration.zero);
        throw StateError('$path に org.freedesktop.DBus.Properties が無い');
      });
    },
  );

  @override
  Stream<BatteryState> get stateChanges => controller.stream;

  @override
  Future<bool> get isSaving async => false;
}

/// `isSaving` の答えを、テストが好きな順で返す偽物 (#1461)。
class _SlowSource implements PowerStateSource {
  final controller = StreamController<BatteryState>.broadcast();
  final pending = <Completer<bool>>[];

  @override
  Stream<BatteryState> get stateChanges => controller.stream;

  @override
  Future<bool> get isSaving {
    final c = Completer<bool>();
    pending.add(c);
    return c.future;
  }
}

/// [TickerMode] を読み取るだけの子。
class _Probe extends StatelessWidget {
  const _Probe();

  @override
  Widget build(BuildContext context) =>
      Text(TickerMode.valuesOf(context).enabled ? 'moving' : 'still');
}

void main() {
  group('shouldAnimateImages', () {
    const battery = PowerState(onBattery: true, saving: false);
    const saving = PowerState(onBattery: false, saving: true);

    test('自動: 電源につながっていれば動かし、バッテリ・省電力では止める', () {
      expect(
        shouldAnimateImages(AnimatedImagePolicy.auto, PowerState.unknown),
        isTrue,
        reason: 'バッテリの無いデスクトップ（分からない）は動かす側',
      );
      expect(shouldAnimateImages(AnimatedImagePolicy.auto, battery), isFalse);
      expect(shouldAnimateImages(AnimatedImagePolicy.auto, saving), isFalse);
    });

    test('常に動かす / 常に止めるは電源を見ない', () {
      expect(shouldAnimateImages(AnimatedImagePolicy.always, battery), isTrue);
      expect(
        shouldAnimateImages(AnimatedImagePolicy.never, PowerState.unknown),
        isFalse,
      );
    });

    test('バッテリ動作と読むのは discharging だけ', () {
      expect(isOnBattery(BatteryState.discharging), isTrue);
      for (final s in [
        BatteryState.charging,
        BatteryState.full,
        BatteryState.connectedNotCharging,
        BatteryState.unknown,
      ]) {
        expect(isOnBattery(s), isFalse, reason: s.name);
      }
    });
  });

  group('imagesAnimateProvider', () {
    late _FakeSource source;
    late ProviderContainer container;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      source = _FakeSource();
      container = ProviderContainer(
        overrides: [powerStateSourceProvider.overrideWithValue(source)],
      );
      addTearDown(container.dispose);
      container.listen(imagesAnimateProvider, (_, _) {});
    });

    test('既定は自動で、電源を抜くと止まり、つなぐと動く', () async {
      expect(
        container.read(animatedImagePolicyProvider),
        AnimatedImagePolicy.auto,
      );
      expect(container.read(imagesAnimateProvider), isTrue);
      source.controller.add(BatteryState.discharging);
      await pumpEventQueue();
      expect(container.read(imagesAnimateProvider), isFalse);
      source.controller.add(BatteryState.charging);
      await pumpEventQueue();
      expect(container.read(imagesAnimateProvider), isTrue);
    });

    test('省電力モードは充電中でも止める', () async {
      source.saving = true;
      source.controller.add(BatteryState.charging);
      await pumpEventQueue();
      expect(container.read(imagesAnimateProvider), isFalse);
    });

    test('⚠ 省電力モードが取れない端末（Linux）は省電力ではない扱い', () async {
      source.savingThrows = true;
      source.controller.add(BatteryState.charging);
      await pumpEventQueue();
      expect(container.read(imagesAnimateProvider), isTrue);
    });

    test('#1461 ⚠ 後から返った古い読み直しで上書きしない', () async {
      final slow = _SlowSource();
      final c = ProviderContainer(
        overrides: [powerStateSourceProvider.overrideWithValue(slow)],
      );
      addTearDown(c.dispose);
      c.listen(powerStateProvider, (_, _) {});
      slow.controller.add(BatteryState.charging);
      await pumpEventQueue();
      slow.controller.add(BatteryState.charging);
      await pumpEventQueue();
      expect(slow.pending, hasLength(2), reason: '前提');
      // 新しい方（省電力ではない）が先に返り、古い方（省電力）が後から返る。
      slow.pending[1].complete(false);
      await pumpEventQueue();
      slow.pending[0].complete(true);
      await pumpEventQueue();
      expect(c.read(powerStateProvider).saving, isFalse);
    });

    test('#1469 ⚠⚠ upower の内部で投げた例外を握り、判定は続ける', () async {
      // ⚠ 握れていないと、この例外はテストのゾーンの未処理エラーになって
      // テストが落ちる（修正前の形）。
      final upower = _UPowerLikeSource();
      final c = ProviderContainer(
        overrides: [powerStateSourceProvider.overrideWithValue(upower)],
      );
      addTearDown(c.dispose);
      c.listen(powerStateProvider, (_, _) {});
      upower.devices.add('/org/freedesktop/UPower/devices/battery_hid');
      await pumpEventQueue();
      upower.controller.add(BatteryState.discharging);
      await pumpEventQueue();
      expect(c.read(powerStateProvider).onBattery, isTrue);
    });

    test('⚠⚠ #1469 のゾーンは、受け取った後の不具合までは握らない', () async {
      // `state =` の先（listener）で投げた capsicum 自身の例外は、購読を
      // 始めた側のゾーンへ届く（breadcrumb に紛れて消えない）。
      final errors = <Object>[];
      await runZonedGuarded(() async {
        final upower = _UPowerLikeSource();
        final c = ProviderContainer(
          overrides: [powerStateSourceProvider.overrideWithValue(upower)],
        );
        addTearDown(c.dispose);
        c.listen(powerStateProvider, (_, _) => throw StateError('mine'));
        upower.controller.add(BatteryState.discharging);
        await pumpEventQueue();
      }, (e, _) => errors.add(e));
      expect(errors.whereType<StateError>().map((e) => e.message), [
        'mine',
      ]);
    });

    test('常に動かすにすると、バッテリでも動かす', () async {
      source.controller.add(BatteryState.discharging);
      await pumpEventQueue();
      await container
          .read(animatedImagePolicyProvider.notifier)
          .setPolicy(AnimatedImagePolicy.always);
      expect(container.read(imagesAnimateProvider), isTrue);
    });
  });

  group('AnimatedImageGate', () {
    Widget host({required bool animate}) => MaterialApp(
      home: ImageAnimationScope(
        animate: animate,
        child: const Center(child: AnimatedImageGate(child: _Probe())),
      ),
    );

    testWidgets('動かすときは TickerMode をそのまま通す', (tester) async {
      await tester.pumpWidget(host(animate: true));
      expect(find.text('moving'), findsOneWidget);
    });

    testWidgets('止めるときは TickerMode を切り、カーソルを乗せている間だけ動かす', (tester) async {
      await tester.pumpWidget(host(animate: false));
      expect(find.text('still'), findsOneWidget);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.byType(_Probe)));
      await tester.pump();
      expect(find.text('moving'), findsOneWidget);

      await mouse.moveTo(Offset.zero);
      await tester.pump();
      expect(find.text('still'), findsOneWidget);
    });

    testWidgets('#1461 ⚠ 乗せたまま動かす側に変わって離れたら、次に止めたとき止まる', (tester) async {
      await tester.pumpWidget(host(animate: false));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.byType(_Probe)));
      await tester.pump();
      final probe = tester.element(find.byType(_Probe));

      await tester.pumpWidget(host(animate: true));
      await mouse.moveTo(Offset.zero);
      await tester.pump();
      await tester.pumpWidget(host(animate: false));
      expect(find.text('still'), findsOneWidget);
      expect(
        tester.element(find.byType(_Probe)),
        same(probe),
        reason: '⚠ 子を作り直さない',
      );
    });

    testWidgets('#1461 ⚠⚠ 止めていても、外側の GestureDetector がタップを拾える', (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: ImageAnimationScope(
            animate: false,
            child: Center(
              child: GestureDetector(
                onTap: () => taps++,
                child: const AnimatedImageGate(
                  child: SizedBox(
                    width: 40,
                    height: 40,
                    child: ColoredBox(color: Colors.red),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(AnimatedImageGate));
      expect(taps, 1);
    });

    testWidgets('⚠ 根元に置かれていなければ動かす（#1427 より前と同じ）', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: AnimatedImageGate(child: _Probe())),
      );
      expect(find.text('moving'), findsOneWidget);
    });
  });
}
