import 'dart:async';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import 'preferences_provider.dart';

/// 電源の状態 (#1427)。分からないときは [unknown]（動かす側に倒す）。
@immutable
class PowerState {
  const PowerState({required this.onBattery, required this.saving});

  /// バッテリで動作している（電源につながっていない）。
  final bool onBattery;

  /// 省電力モード（iOS の低電力モード・Android のバッテリーセーバー・Windows の
  /// 節電機能・macOS の低電力モード）。⚠ Linux は取れない（battery_plus が
  /// 実装していない）ので常に false。
  final bool saving;

  /// バッテリの無いデスクトップ・取れない端末。
  static const unknown = PowerState(onBattery: false, saving: false);

  @override
  bool operator ==(Object other) =>
      other is PowerState &&
      other.onBattery == onBattery &&
      other.saving == saving;

  @override
  int get hashCode => Object.hash(onBattery, saving);

  @override
  String toString() => 'PowerState(onBattery: $onBattery, saving: $saving)';
}

/// 電源の状態を読む口。テストで差し替える。
abstract class PowerStateSource {
  /// 充電の状態が変わるたびに流れる（購読した直後に 1 回流れる）。
  Stream<BatteryState> get stateChanges;

  /// 省電力モードか。取れなければ例外。
  Future<bool> get isSaving;
}

class _BatteryPlusSource implements PowerStateSource {
  final _battery = Battery();

  @override
  Stream<BatteryState> get stateChanges => _battery.onBatteryStateChanged;

  @override
  Future<bool> get isSaving => _battery.isInBatterySaveMode;
}

/// テストで差し替える（`overrideWithValue`）。
final powerStateSourceProvider = Provider<PowerStateSource>(
  (ref) => _BatteryPlusSource(),
);

/// [state] がバッテリで動作中を指すか。
///
/// ⚠ `unknown` はバッテリの無いデスクトップ（Windows の `NoBattery`・Linux で
/// UPower の表示用デバイスが無い）でも返るので、**電源につながっている側**に
/// 数える（2026-11-26 pooza「バッテリの無いデスクトップは動かす側に倒す」）。
@visibleForTesting
bool isOnBattery(BatteryState state) => state == BatteryState.discharging;

/// 電源の状態 (#1427)。アプリの寿命のあいだ購読し続ける。
///
/// ⚠ **購読を途中で切らない。**battery_plus（7.1.2）の Linux 実装は
/// `asBroadcastStream()` を `onCancel` なしで返すので、こちらが購読を切っても
/// 元の購読（UPower の監視）は止まらない。切って節約にはならない。
///
/// 省電力モードは変化を受け取れない（battery_plus に流れが無い）ので、充電の
/// 状態が変わったときと、アプリが前面に戻ったときに読み直す。
final powerStateProvider = NotifierProvider<PowerStateNotifier, PowerState>(
  PowerStateNotifier.new,
);

class PowerStateNotifier extends Notifier<PowerState>
    with WidgetsBindingObserver {
  StreamSubscription<BatteryState>? _sub;
  BatteryState _battery = BatteryState.unknown;

  @override
  PowerState build() {
    final source = ref.watch(powerStateSourceProvider);
    // ⚠⚠ **購読は自前のエラーゾーンの中で始める** (#1469)。battery_plus の
    // Linux 実装は購読の開始時（`onListen`）に UPowerClient を作り、upower は
    // 「機器が足された」シグナルごとに内部で非同期の処理を走らせる。HID 機器の
    // 電池（ワイヤレスのマウスなど）がプロパティの口を持たないと、そこで投げた
    // 例外は**購読のストリームに流れず**、クライアントを作ったゾーンの未処理
    // エラーとして `PlatformDispatcher.onError` に届いていた（CAPSICUM-7P）。
    // ゾーンで握れば、ここで始めた非同期の処理の失敗はすべてこちらに来る。
    // 握っても状態は変えない（判定は表示用デバイスで続く）。購読そのものが
    // 同期で投げる実装も、ここで握られる。
    //
    // ⚠⚠ **受け取った後の処理はゾーンの外へ出す**（v2.18 のリリース前レビュー）。
    // listen のコールバックは登録したゾーンで走るので、そのままだと
    // `state =` の先（`ref.listen` しているコールバックなど）で起きた
    // capsicum 自身の不具合まで、型名だけの breadcrumb にして握りつぶす。
    // ゾーンに残すのは「購読の開始」と、そこから upower が始める処理だけ。
    final outer = Zone.current;
    runZonedGuarded(
      () {
        _sub = source.stateChanges.listen(
          (s) => outer.run(() {
            _battery = s;
            unawaited(_refresh(source));
          }),
          // UPower が無い・プラットフォームの実装が無いなど。分からないまま。
          onError: (Object _) {},
        );
      },
      (error, _) {
        // 第三者の機器の都合なので、イベントにはしない（#1469）。
        Sentry.addBreadcrumb(
          Breadcrumb(
            category: 'power.state',
            level: SentryLevel.warning,
            message: error.runtimeType.toString(),
          ),
        );
      },
    );
    WidgetsBinding.instance.addObserver(this);
    ref.onDispose(() {
      _sub?.cancel();
      WidgetsBinding.instance.removeObserver(this);
    });
    return PowerState.unknown;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refresh(ref.read(powerStateSourceProvider)));
    }
  }

  /// 読み直しの世代 (#1461)。充電の状態の変化と前面への復帰が重なったとき、
  /// 後から返った古い `isSaving` で上書きしないため。
  int _generation = 0;

  Future<void> _refresh(PowerStateSource source) async {
    final generation = ++_generation;
    var saving = false;
    try {
      saving = await source.isSaving;
    } catch (_) {
      // Linux など取れない端末。省電力ではない扱い。
    }
    if (generation != _generation) return;
    state = PowerState(onBattery: isOnBattery(_battery), saving: saving);
  }
}

/// [policy] と [power] から、動く画像を動かすかを決める (#1427)。
@visibleForTesting
bool shouldAnimateImages(AnimatedImagePolicy policy, PowerState power) =>
    switch (policy) {
      AnimatedImagePolicy.always => true,
      AnimatedImagePolicy.never => false,
      AnimatedImagePolicy.auto => !power.onBattery && !power.saving,
    };

/// 動く画像を、いま動かすか (#1427)。`AnimatedImageGate` が読む。
final imagesAnimateProvider = Provider<bool>((ref) {
  final policy = ref.watch(animatedImagePolicyProvider);
  // ⚠ 「常に」の 2 つは電源の状態を見ない（購読も始めない）。
  if (policy != AnimatedImagePolicy.auto) {
    return shouldAnimateImages(policy, PowerState.unknown);
  }
  return shouldAnimateImages(policy, ref.watch(powerStateProvider));
});
