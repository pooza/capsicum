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

    testWidgets('⚠ 根元に置かれていなければ動かす（#1427 より前と同じ）', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: AnimatedImageGate(child: _Probe())),
      );
      expect(find.text('moving'), findsOneWidget);
    });
  });
}
