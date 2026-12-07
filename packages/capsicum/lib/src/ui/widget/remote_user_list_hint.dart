import 'package:capsicum_backends/capsicum_backends.dart';
import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';

import '../util/launch_url_toast.dart';

/// 一覧が揃わないことがある投稿の出どころ (#1432)。
@immutable
class RemoteUserListOrigin {
  const RemoteUserListOrigin({required this.domain, required this.url});

  /// 元のサーバー。分からないときは null（元の投稿を引けなかったカラム）。
  final String? domain;

  /// 元の投稿の Web ページ。null なら入口を出さない。
  final Uri? url;

  /// 元の投稿が分からないとき。注記だけを出す。
  static const unknown = RemoteUserListOrigin(domain: null, url: null);
}

/// [tab] の一覧が、件数と食い違いうるか (#1432)。
///
/// Mastodon 系のリモートの投稿では、件数は元のサーバーの申告値
/// （`untrusted_favourites_count` 等）、一覧（`favourited_by` / `reblogged_by`）は
/// 自分のサーバーが知っている人だけになる。⚠ Misskey のリアクションは件数も一覧も
/// 自分のサーバーの値なので当たらない。
bool userListMayBeIncomplete(
  DecentralizedBackendAdapter? adapter,
  UserListTab tab,
) =>
    adapter is MastodonAdapter &&
    (tab.kind == UserListKind.favouritedBy ||
        tab.kind == UserListKind.rebloggedBy);

/// [post] がリモートの投稿なら、その出どころ。ローカルの投稿なら null。
RemoteUserListOrigin? remoteUserListOrigin(
  DecentralizedBackendAdapter? adapter,
  UserListTab tab,
  Post post,
) {
  if (adapter == null || !userListMayBeIncomplete(adapter, tab)) return null;
  final domain = post.author.host;
  if (domain == null || domain == adapter.host) return null;
  final url = switch (post.url) {
    final url? => Uri.tryParse(url),
    null => null,
  };
  return RemoteUserListOrigin(
    domain: domain,
    // ⚠ 文言は「<domain> で正確な情報を見る」なので、開く先が別のホストなら
    // 入口を出さない（#1438）。`url` は相手のサーバーが申告した値で、文言の
    // ホストと違う場所へ連れて行けてしまう。
    url: url != null && urlBelongsToDomain(url, domain) ? url : null,
  );
}

/// [url] が [domain] のサーバーのページか (#1438)。http(s) で、ホストが一致するか、
/// どちらかがもう一方のサブドメイン（アカウントのドメインと Web のホストを分けた
/// 構成: `example.com` と `social.example.com`）のときだけ true。
@visibleForTesting
bool urlBelongsToDomain(Uri url, String domain) {
  if (url.scheme != 'https' && url.scheme != 'http') return false;
  final host = url.host.toLowerCase();
  final d = domain.toLowerCase();
  if (host.isEmpty) return false;
  return host == d ||
      host.endsWith('.$d') ||
      // ⚠ 逆向きは、`com` のような 1 段のホストに当てない。
      (host.contains('.') && d.endsWith('.$host'));
}

/// 「一覧は不正確な場合があります」の注記と、元のサーバーで見る入口 (#1432)。
///
/// 文言は Mastodon の Web 版のフォロワー一覧（`hints.profiles.followers_may_be_missing`
/// / `see_more_followers`）に揃えてある。⚠ Web 版のいいね / ブーストの一覧には
/// この注記が無く、空だと「まだ誰も…」と言い切る。
class RemoteUserListHint extends StatelessWidget {
  const RemoteUserListHint({
    super.key,
    required this.label,
    required this.origin,
  });

  /// 「いいね」「ブースト」（サーバーごとの呼び名）。
  final String label;

  final RemoteUserListOrigin origin;

  @override
  Widget build(BuildContext context) {
    final domain = origin.domain;
    final url = origin.url;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '$labelした人の一覧は不正確な場合があります。',
            style: Theme.of(context).textTheme.bodySmall,
            textAlign: TextAlign.center,
          ),
          if (domain != null && url != null)
            TextButton(
              onPressed: () => launchUrlOrToast(context, url),
              child: Text('$domain で正確な情報を見る', textAlign: TextAlign.center),
            ),
        ],
      ),
    );
  }
}
