/// サーバー単位で相手を遮る (#1455)。
///
/// - Mastodon / Akkoma: ドメインブロック（`/api/v1/domain_blocks`）
/// - Misskey: サーバーミュート（`i/update` の `mutedInstances`）
///
/// ⚠ 強さが違う。ブロックはそのサーバーとのフォロー関係を外す（解除しても
/// 戻らない）。ミュートは見えなくなるだけ。
abstract mixin class ServerBlockSupport {
  ServerBlockKind get serverBlockKind;

  /// 遮っているサーバー。[cursor] には前回の `nextCursor` をそのまま渡す。
  Future<({List<String> hosts, String? nextCursor})> getBlockedServers({
    String? cursor,
  });

  Future<void> blockServer(String host);
  Future<void> unblockServer(String host);
}

enum ServerBlockKind { block, mute }

/// 利用者が打った文字列から、サーバーのホスト名を取り出す (#1455)。URL や
/// `@user@host` を貼っても通す。読めなければ null。
String? normalizeServerHost(String input) {
  var text = input.trim().toLowerCase();
  final scheme = text.indexOf('://');
  if (scheme >= 0) text = text.substring(scheme + 3);
  text = text.split(RegExp(r'[/?#]')).first;
  text = text.substring(text.lastIndexOf('@') + 1);
  if (!text.contains('.') ||
      text.startsWith('.') ||
      text.endsWith('.') ||
      text.contains('..') ||
      text.contains(RegExp(r'[\s,*]'))) {
    return null;
  }
  return text;
}
