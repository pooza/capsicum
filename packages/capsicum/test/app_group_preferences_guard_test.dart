import 'package:flutter_test/flutter_test.dart';

import 'support/dart_source.dart';
import 'support/source_files.dart';

/// #1438: App Group の `SharedPreferencesAsync` は `appGroupPreferences()` だけが組む。
///
/// 以前は `NotificationLabelCache` / `PushFailureRecorder` / `MastodonPushRefetch` が
/// 同じ実装を 1 つずつ持っていた。片方だけ保存先が変わると、NSE が書いた値を
/// アプリが読めなくなる。⚠ 集約の再発は「壊れる」ではなく「使わなくなる」として
/// 現れる（docs/CLAUDE.md「判定を書くときの原則」）ので、外で組み直していないかを見る。
const _home = 'lib/src/service/app_group_preferences.dart';

/// 集約先へ委ねている既知の利用側 (#1461)。⚠ 「外で組んでいない」だけでは、
/// 利用側が App Group をやめて端末の既定の保存先へ移っても通ってしまう。
const _users = [
  'lib/src/service/notification_label_cache.dart',
  'lib/src/service/push_failure_recorder.dart',
  'lib/src/service/mastodon_push_refetch.dart',
];

/// [source] の中で、App Group の保存先を自前で組んでいるか（コメントは見ない）。
bool buildsAppGroupPrefs(String source) =>
    maskComments(source).contains('SharedPreferencesAsyncFoundationOptions(');

/// [source] が集約先へ委ねているか（コメントで触れているだけなら false）。
bool delegatesToAppGroup(String source) =>
    maskComments(source).contains('appGroupPreferences()');

void main() {
  final files = sourceFiles('lib');

  test('走査の対象が実在する（空振りしない）', () {
    expect(files.length, greaterThan(100));
    final home = files.where((f) => f.path == _home).toList();
    expect(home, hasLength(1), reason: '$_home が列挙に無い');
    expect(
      buildsAppGroupPrefs(home.single.readAsStringSync()),
      isTrue,
      reason: '集約先で組んでいない（形が変わったらこの検査も直す）',
    );
  });

  test('App Group の保存先は appGroupPreferences() だけが組む', () {
    final offenders = [
      for (final f in files)
        if (f.path != _home && buildsAppGroupPrefs(f.readAsStringSync()))
          f.path,
    ];
    expect(offenders, isEmpty);
  });

  test('⚠ 既知の利用側は appGroupPreferences() に委ねている', () {
    for (final path in _users) {
      final file = files.where((f) => f.path == path).toList();
      expect(file, hasLength(1), reason: '$path が列挙に無い（動かしたらここも直す）');
      expect(
        delegatesToAppGroup(file.single.readAsStringSync()),
        isTrue,
        reason: '$path が App Group の保存先を使っていない',
      );
    }
  });

  test('delegatesToAppGroup: コメントで触れているだけなら当たらない', () {
    expect(delegatesToAppGroup('final p = appGroupPreferences();'), isTrue);
    expect(
      delegatesToAppGroup(
        '// appGroupPreferences() に委ねる\n'
        '/* appGroupPreferences() */ final p = SharedPreferencesAsync();',
      ),
      isFalse,
    );
  });

  group('buildsAppGroupPrefs の判定', () {
    test('組んでいれば当たる', () {
      expect(
        buildsAppGroupPrefs(
          'final p = SharedPreferencesAsync(options: '
          "SharedPreferencesAsyncFoundationOptions(suiteName: 'g'));",
        ),
        isTrue,
      );
    });

    test('コメントの中だけなら当たらない', () {
      expect(
        buildsAppGroupPrefs(
          '// SharedPreferencesAsyncFoundationOptions(suiteName: x)\n'
          'final p = appGroupPreferences();',
        ),
        isFalse,
      );
    });
  });
}
