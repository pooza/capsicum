import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';

/// UI representation of a [PostScope] — varies between Mastodon and Misskey.
class PostScopeDisplay {
  final String label;
  final IconData icon;

  const PostScopeDisplay({required this.label, required this.icon});
}

/// Whether the given adapter uses Misskey-style naming/icons for scopes.
bool isMisskeyAdapter(BackendAdapter? adapter) => adapter is ReactionSupport;

const _mastodonScopes = {
  PostScope.public: PostScopeDisplay(label: '公開', icon: Icons.public),
  PostScope.unlisted: PostScopeDisplay(
    label: 'ひかえめな公開',
    icon: Icons.nightlight_outlined,
  ),
  PostScope.followersOnly: PostScopeDisplay(
    label: 'フォロワー',
    icon: Icons.lock_outline,
  ),
  PostScope.direct: PostScopeDisplay(
    label: '非公開の返信',
    icon: Icons.alternate_email,
  ),
};

const _misskeyScopes = {
  PostScope.public: PostScopeDisplay(label: 'パブリック', icon: Icons.public),
  PostScope.unlisted: PostScopeDisplay(label: 'ホーム', icon: Icons.home_outlined),
  PostScope.followersOnly: PostScopeDisplay(
    label: 'フォロワー',
    icon: Icons.lock_outline,
  ),
  PostScope.direct: PostScopeDisplay(label: '指名', icon: Icons.mail_outline),
};

/// Returns the display info for [scope] under the current [adapter]'s conventions.
PostScopeDisplay postScopeDisplay(PostScope scope, BackendAdapter? adapter) {
  final table = isMisskeyAdapter(adapter) ? _misskeyScopes : _mastodonScopes;
  return table[scope]!;
}

String postScopeLabel(PostScope scope, BackendAdapter? adapter) =>
    postScopeDisplay(scope, adapter).label;

IconData postScopeIcon(PostScope scope, BackendAdapter? adapter) =>
    postScopeDisplay(scope, adapter).icon;

/// 投稿フォームで選べる公開範囲 (#1043)。
///
/// ⚠ **`PostScope.values` を直接列挙しないこと。**アダプターが送る手段を持って
/// いない範囲まで選択肢に出てしまう。実際 Misskey の「指名」(`specified`) は
/// `visibleUserIds` を送る導線が無いまま選べる状態になっており、選ぶと**誰にも
/// 届かない投稿**ができていた。
///
/// [adapter] が null（アカウント未確定）のときは全件を返す。判断材料が無い
/// 状態で選択肢を削ると、復元中の下書きで選べる範囲が一瞬変わってしまうため。
///
/// ⚠ **受信側の表示はこの関数と無関係。**届いた「指名」投稿の表示
/// (`post_tile.dart` の `isDirect`) は従来どおり動く。塞ぐのは**送る側だけ**。
List<PostScope> selectableScopes(BackendAdapter? adapter) {
  final supported = adapter?.capabilities.supportedScopes;
  if (supported == null) return PostScope.values;
  return PostScope.values.where(supported.contains).toList(growable: false);
}

/// Scopes selectable when boosting/renoting a post of the given [originalScope].
///
/// Only `public` originals have multiple choices ({public, unlisted}). Other
/// scopes return an empty list, meaning "no choice — use the default boost".
List<PostScope> boostableScopes(PostScope originalScope) {
  if (originalScope == PostScope.public) {
    return const [PostScope.public, PostScope.unlisted];
  }
  return const [];
}

/// 投稿フォームに「ローカルのみ」を出すか (#1440)。
///
/// ⚠⚠ **リアクションの対応（[isMisskeyAdapter]）で代用しない。**Akkoma の
/// リアクション（#1449）を入れると Mastodon の adapter が持つので、本家の
/// Mastodon にも出てしまう（送ると 422）。
bool canPostLocalOnly(BackendAdapter? adapter) =>
    adapter is LocalOnlyPostSupport &&
    (adapter as LocalOnlyPostSupport).supportsLocalOnlyPosts;

/// 「ローカルのみ」と [scope] を組み合わせられるか (#1440)。⚠ Akkoma は公開だけ。
/// 送れないサーバーでは false。
bool localOnlyAllowedWith(BackendAdapter? adapter, PostScope scope) =>
    canPostLocalOnly(adapter) &&
    (adapter! as LocalOnlyPostSupport).localOnlyAllowedWith(scope);

/// 下書きを戻すときの「ローカルのみ」（v2.17 のリリース PR #1460 の Codex P2）。
///
/// ⚠⚠ **選んでいない値は戻さない。**公開範囲・閲覧注意と同じ扱い（#1195）。
/// 戻すと、既定を「ローカルのみ」にしたあとも、それより前の下書きの `false`
/// が既定を上書きし、**公開で送られる**。#1440 より前の版は Akkoma の既定を
/// 読めず、下書きに `false` が入っているので、更新した直後に当たる。
///
/// [chosen] は利用者が自分で切り替えたか（印が無い旧スロットは true に倒す）、
/// [saved] は下書きの値、[current] はいまの既定から入れた値、
/// [allowedWithScope] は戻したあとの公開範囲と組み合わせられるか。
/// ⚠ 組み合わせられないなら、どちらの場合も外す（Akkoma は公開だけ）。
bool localOnlyToRestore({
  required bool chosen,
  required bool saved,
  required bool current,
  required bool allowedWithScope,
}) => (chosen ? saved : current) && allowedWithScope;

/// アカウントの既定の公開範囲と「ローカルのみ」(#1457)。
///
/// ⚠⚠ **投稿フォームと簡易投稿バーは必ずこれを通す。**簡易投稿バーは既定を読まず
/// `PostDraft` の初期値（公開）のまま送っていたので、既定をひかえめ・フォロワー
/// 限定・ローカルのみにしている Mastodon / Akkoma の利用者の投稿が公開で出ていた
/// （#53 の仕様は「公開範囲はデフォルト値」）。
///
/// サーバーが既定を返さない（Misskey・#1185）ときは [fallback]。
({PostScope scope, bool localOnly}) accountDefaultScope(
  User? user,
  BackendAdapter? adapter, {
  PostScope fallback = PostScope.public,
}) => (
  scope: user?.defaultScope ?? fallback,
  // 既定が「ローカルのみ」(#1440・Akkoma の `source.privacy == local`)。
  localOnly: (user?.defaultLocalOnly ?? false) && canPostLocalOnly(adapter),
);
