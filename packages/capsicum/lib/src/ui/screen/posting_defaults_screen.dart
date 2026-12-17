import 'package:capsicum_core/capsicum_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../model/account.dart';
import '../../provider/account_manager_provider.dart';
import '../../service/sentry_op_failure.dart';
import '../util/compose_settings_display.dart';
import '../util/post_scope_display.dart';
import '../widget/bottom_safe_area.dart';

/// サーバー側の投稿の既定 (#1210・Mastodon)。
///
/// 公開範囲・閲覧注意・CW 欄・言語・引用の許可。**投稿フォームは新規の投稿を開くとき
/// これを読んで使う**（#1185 / #1194）ので、端末側に別の既定は無い。保存すると
/// 次に開く投稿フォームから効き、Web など他のクライアントにも同じ値が出る。
///
/// ⚠ 置き場所（2026-10-18 pooza 判断）: 設定の一覧の「投稿の既定」。
class PostingDefaultsScreen extends ConsumerStatefulWidget {
  const PostingDefaultsScreen({super.key});

  @override
  ConsumerState<PostingDefaultsScreen> createState() =>
      _PostingDefaultsScreenState();
}

/// Mastodon が既定にできる公開範囲（`UserSettings` の `default_privacy`）。
/// ⚠ DM は既定にできない。
const _scopes = [PostScope.public, PostScope.unlisted, PostScope.followersOnly];

/// 言語を「指定しない」（端末・Web の表示言語に任せる）の値。上流は空文字で外す。
const _noLanguage = '';

/// 保存する引用の許可 (#1304・2026-10-20 pooza 判断: Web と同じく寄せる)。
///
/// ⚠ **公開範囲がフォロワーのみなら、引用は「許可しない」にする。**Mastodon の
/// Web（`Settings::Preferences::PostingDefaultsController#user_params`）は
/// `default_privacy == 'private'` のとき `default_quote_policy` を `nobody` へ
/// 書き換えて保存する。API は強制しないので、capsicum からは「フォロワーのみ・
/// 誰でも」をそのまま保存でき、Web で開くと値がずれて見えていた。
///
/// [policy] が null（サーバーが引用の許可を返さない・4.5 より前）なら null のまま。
@visibleForTesting
String? effectiveDefaultQuotePolicy(PostScope scope, String? policy) {
  if (policy == null) return null;
  return scope == PostScope.followersOnly ? 'nobody' : policy;
}

class _PostingDefaultsScreenState extends ConsumerState<PostingDefaultsScreen> {
  late PostScope _scope;

  /// 既定が「ローカルのみ」か (#1440・Akkoma)。⚠⚠ **読み込んで持っておかないと、
  /// 保存し直しで公開へ書き換える**（#1440 の 4）。
  bool _localOnly = false;
  late bool _sensitive;
  late String _language;
  String? _quotePolicy;

  /// CW 欄を最初から開くか (#1322)。null はサーバーが返さない（4.7 以前）。
  bool? _spoilerField;
  bool _saving = false;

  /// 開いたときのアカウント。⚠ 保存中に切り替えられても、開いたアカウントへ書く。
  Account? _account;
  PostingDefaultsSupport? _support;

  @override
  void initState() {
    super.initState();
    _account = ref.read(currentAccountProvider);
    final adapter = _account?.adapter;
    _support = adapter is PostingDefaultsSupport
        ? adapter as PostingDefaultsSupport
        : null;
    final user = _account?.user;
    final scope = user?.defaultScope;
    _scope = scope != null && _scopes.contains(scope)
        ? scope
        : PostScope.public;
    _localOnly = accountDefaultScope(user, adapter).localOnly;
    _sensitive = user?.defaultSensitive ?? false;
    _language = user?.defaultLanguage ?? _noLanguage;
    // ⚠ 引用の許可は、サーバーが返したときだけ出す（4.5 より前は無い）。
    final policy = user?.defaultQuotePolicy;
    _quotePolicy = policy != null && quoteApprovalLabels.containsKey(policy)
        ? policy
        : null;
    // ⚠ CW 欄の既定も、サーバーが返したときだけ出す（5.0 より前は無い）。
    _spoilerField = user?.defaultSpoilerField;
  }

  Future<void> _save() async {
    final support = _support;
    if (support == null || _saving) return;
    final account = _account;
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final accountManager = ref.read(accountManagerProvider.notifier);
    setState(() => _saving = true);
    try {
      final user = await support.updatePostingDefaults(
        scope: _scope,
        // ⚠ 保存できない項目は送らない (#1443・Akkoma)。
        sensitive: support.supportsDefaultSensitive ? _sensitive : null,
        language: support.supportsDefaultLanguage ? _language : null,
        quotePolicy: effectiveDefaultQuotePolicy(_scope, _quotePolicy),
        spoilerField: _spoilerField,
        localOnly: _localOnly,
      );
      // ⚠ 開いたアカウントの手元の `User` を差し替える（現在のアカウントでなくても・#1361）。
      // 差し替えないと、次の取り直し（#1185 の TTL）まで投稿フォームが古い既定で
      // 開く。⚠ ここで `ref` を使わない（待つ間に戻られると破棄済みで投げる）。
      if (account != null) accountManager.updateUserOf(account.key, user);
      if (!mounted) return;
      navigator.maybePop();
      messenger.showSnackBar(
        const SnackBar(content: Text('保存しました。次に開く投稿から効きます')),
      );
    } catch (e, st) {
      reportOpFailure(
        tagKey: 'posting_defaults.op',
        operation: 'save',
        error: e,
        stackTrace: st,
        account: account,
      );
      if (!mounted) return;
      setState(() => _saving = false);
      messenger.showSnackBar(const SnackBar(content: Text('保存に失敗しました')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final adapter = _account?.adapter;
    final languages = {
      _noLanguage: '指定しない（表示の言語に合わせる）',
      ...composeLanguageOptions,
      // ⚠ 9 言語の外（`it` など）も保存されうる。選択肢に無い値を渡すと
      // DropdownButton が壊れるので、現在値は必ず含める（投稿画面と同じ守り）。
      if (_language != _noLanguage &&
          !composeLanguageOptions.containsKey(_language))
        _language: _language,
    };
    return Scaffold(
      appBar: AppBar(
        title: const Text('投稿の既定'),
        actions: [
          if (_support != null)
            TextButton(
              onPressed: _saving ? null : _save,
              child: const Text('保存'),
            ),
        ],
      ),
      body: BottomSafeArea(
        child: _support == null
            ? const Center(child: Text('このアカウントでは使えません'))
            : AbsorbPointer(
                absorbing: _saving,
                child: ListView(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: Text(
                        'サーバーに保存される、新しい投稿の既定です。Web など'
                        'ほかのアプリにも同じ値が出ます。投稿ごとに変えたいときは、'
                        '投稿画面で選べます。',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                    const _Header('公開範囲'),
                    // ⚠ Akkoma は 5 つめに「ローカル限定」(#1458・投稿フォームと同じ)。
                    RadioGroup<ScopeChoice>(
                      groupValue: currentScopeChoice(
                        adapter,
                        _scope,
                        localOnly: _localOnly,
                      ),
                      onChanged: (value) {
                        if (value == null) return;
                        setState(() {
                          _scope = value.scope;
                          if (localOnlyShownAsScope(adapter)) {
                            // 排他の選択肢: ほかの範囲を選んだら外れる。
                            _localOnly = value.localOnly;
                          } else if (!localOnlyAllowedWith(
                            adapter,
                            value.scope,
                          )) {
                            _localOnly = false;
                          }
                        });
                      },
                      child: Column(
                        children: [
                          for (final choice in scopeChoices(adapter, _scopes))
                            RadioListTile<ScopeChoice>(
                              value: choice,
                              secondary: Icon(scopeChoiceIcon(choice, adapter)),
                              title: Text(scopeChoiceLabel(choice, adapter)),
                              subtitle: choice.localOnly
                                  ? const Text('ほかのサーバーへは届けません。')
                                  : null,
                            ),
                        ],
                      ),
                    ),
                    // ローカルのみ (#1440)。⚠ 送れるサーバーだけに出す。⚠ 公開範囲の
                    // 選択肢として見せるサーバー（Akkoma）には出さない (#1458)。
                    if (canPostLocalOnly(adapter) &&
                        !localOnlyShownAsScope(adapter))
                      SwitchListTile(
                        key: const ValueKey('posting-defaults-local-only'),
                        title: const Text('ローカルのみ'),
                        subtitle: const Text('ほかのサーバーへは届けません。公開のときだけ選べます。'),
                        value: _localOnly,
                        onChanged: localOnlyAllowedWith(adapter, _scope)
                            ? (value) => setState(() => _localOnly = value)
                            : null,
                      ),
                    // ⚠ 保存できないサーバー（Akkoma）には出さない (#1443)。
                    // 出すと「保存しました」と出て、開き直すと戻っている。
                    if (_support!.supportsDefaultSensitive ||
                        _spoilerField != null)
                      const _Header('閲覧注意'),
                    if (_support!.supportsDefaultSensitive)
                      SwitchListTile(
                        title: const Text('メディアを常に閲覧注意にする'),
                        value: _sensitive,
                        onChanged: (value) =>
                            setState(() => _sensitive = value),
                      ),
                    if (_spoilerField != null)
                      SwitchListTile(
                        title: const Text('CW の欄を最初から開いておく'),
                        subtitle: const Text('警告文は投稿ごとに書きます。書かなければ CW は付きません。'),
                        value: _spoilerField!,
                        onChanged: (value) =>
                            setState(() => _spoilerField = value),
                      ),
                    if (_support!.supportsDefaultLanguage) ...[
                      const _Header('言語'),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: DropdownButton<String>(
                          isExpanded: true,
                          value: _language,
                          items: [
                            for (final entry in languages.entries)
                              DropdownMenuItem(
                                value: entry.key,
                                child: Text(entry.value),
                              ),
                          ],
                          onChanged: (value) {
                            if (value != null) {
                              setState(() => _language = value);
                            }
                          },
                        ),
                      ),
                    ],
                    if (_quotePolicy != null) ...[
                      const _Header('引用の許可'),
                      // ⚠ フォロワーのみの間は「許可しない」で固定する（Web と
                      // 同じ・[effectiveDefaultQuotePolicy]）。選んでいた値は
                      // 持っておき、公開範囲を戻したら戻す。
                      if (_scope == PostScope.followersOnly)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                          child: Text(
                            'フォロワーのみの投稿は、引用を許可できません。',
                            style: theme.textTheme.bodySmall,
                          ),
                        ),
                      RadioGroup<String>(
                        groupValue: effectiveDefaultQuotePolicy(
                          _scope,
                          _quotePolicy,
                        ),
                        onChanged: (value) {
                          if (value != null &&
                              _scope != PostScope.followersOnly) {
                            setState(() => _quotePolicy = value);
                          }
                        },
                        child: Column(
                          children: [
                            for (final entry in quoteApprovalLabels.entries)
                              RadioListTile<String>(
                                value: entry.key,
                                title: Text(entry.value),
                                enabled: _scope != PostScope.followersOnly,
                              ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header(this.label);

  final String label;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
    child: Text(
      label,
      style: Theme.of(context).textTheme.titleSmall?.copyWith(
        color: Theme.of(context).colorScheme.primary,
      ),
    ),
  );
}
