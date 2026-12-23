import 'dart:async';

import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'account_manager_provider.dart';

/// サーバーのリンク集（`links.json`）をホストごとに持っておく (#1466)。
///
/// メニューバーは同期で組むので、先に取っておいたものを読む。モロヘイヤの無い
/// サーバーでは空。
///
/// ⚠ `getLinks` は失敗しても空を返す。空のまま持ち続けると、起動時に 1 回
/// つまずいただけで終了まで出ないので、空のときは短い間隔で取り直す。
final serverLinksProvider =
    FutureProvider.family<List<ServerLinkGroup>, String>((ref, host) async {
      final mulukhiya = ref.watch(
        accountManagerProvider.select(
          (s) => s.accounts
              .where((a) => a.key.host == host && a.mulukhiya != null)
              .firstOrNull
              ?.mulukhiya,
        ),
      );
      if (mulukhiya == null) return const [];
      var disposed = false;
      Timer? timer;
      ref.onDispose(() {
        disposed = true;
        timer?.cancel();
      });
      final groups = await mulukhiya.getLinks(host);
      if (!disposed) {
        timer = Timer(
          groups.isEmpty
              ? const Duration(minutes: 10)
              : const Duration(hours: 6),
          ref.invalidateSelf,
        );
      }
      return groups;
    });
