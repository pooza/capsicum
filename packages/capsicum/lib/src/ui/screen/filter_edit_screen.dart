import 'package:capsicum_core/capsicum_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../model/account.dart';
import '../../provider/account_manager_provider.dart';
import '../../provider/server_config_provider.dart';
import '../../service/akkoma_filter_report.dart';
import '../../service/sentry_op_failure.dart';
import '../../util/upstream_error_message.dart';
import '../util/filter_labels.dart';
import '../widget/bottom_safe_area.dart';

/// フィルターの作成 / 編集 (#1047)。[filter] が null なら作成。
///
/// 保存できたら `true` を返して閉じる（一覧が取り直す）。設計は
/// `docs/filter-management-plan.md` 決定済み事項 5。
class FilterEditScreen extends ConsumerStatefulWidget {
  const FilterEditScreen({super.key, this.filter});

  final ServerFilter? filter;

  @override
  ConsumerState<FilterEditScreen> createState() => _FilterEditScreenState();
}

class _KeywordRow {
  _KeywordRow({this.id, String text = '', this.wholeWord = true})
    : controller = TextEditingController(text: text);

  final String? id;
  final TextEditingController controller;
  bool wholeWord;
}

class _FilterEditScreenState extends ConsumerState<FilterEditScreen> {
  late final TextEditingController _title;
  late final List<_KeywordRow> _keywords;
  final _removedKeywordIds = <String>[];
  late Set<FilterContext> _contexts;
  late FilterAction _action;

  /// 動作を画面で選び直したか（PR #1303 の締めの Codex P2）。⚠ 値の比較では
  /// 分からない —— 知らない値（`shout` など）は `warn` として出すので、利用者が
  /// 改めて「警告」を選んでも元の値と同じに見え、知らない値を送り返してしまう。
  var _actionEdited = false;

  /// [filterExpiryChoices] の添字。⚠ **-1 は「変えない」**（編集で期限が付いて
  /// いるときだけ選べる）。
  late int _expiryIndex;
  bool _saving = false;

  /// 編集を始めたときのアカウント。⚠ 保存中にアカウントを切り替えられても、
  /// 始めたアカウントのアダプターで保存する（別アカウントへ書き込まない）。
  FilterSupport? _support;
  Account? _account;

  bool get _isNew => widget.filter == null;

  /// サーバーで作れる形 (#1445)。Akkoma は 1 件 1 語・名前なし。
  FilterShape get _shape => _support?.filterShape ?? FilterShape.mastodonV2;

  @override
  void initState() {
    super.initState();
    final filter = widget.filter;
    _title = TextEditingController(text: filter?.title ?? '');
    _keywords = [
      for (final k in filter?.keywords ?? const <FilterKeyword>[])
        _KeywordRow(id: k.id, text: k.keyword, wholeWord: k.wholeWord),
    ];
    if (_keywords.isEmpty) _keywords.add(_KeywordRow());
    // 新規の適用先は Mastodon Web の既定と同じくホーム・通知・公開・会話。
    _contexts =
        filter?.contexts.toSet() ??
        {
          FilterContext.home,
          FilterContext.notifications,
          FilterContext.public,
          FilterContext.thread,
        };
    _action = filter?.action ?? FilterAction.warn;
    _expiryIndex = filter?.expiresAt != null ? -1 : 0;
    final adapter = ref.read(currentAdapterProvider);
    _support = adapter is FilterSupport ? adapter as FilterSupport : null;
    _account = ref.read(currentAccountProvider);
    // ⚠ 選べない適用先は外しておく（Akkoma は `account` を送ると 422・#1445）。
    _contexts = _contexts.where(_shape.contexts.contains).toSet();
  }

  @override
  void dispose() {
    _title.dispose();
    for (final row in _keywords) {
      row.controller.dispose();
    }
    super.dispose();
  }

  FilterDraft _draft() {
    final keywords = <FilterKeyword>[];
    final removed = [..._removedKeywordIds];
    for (final row in _keywords) {
      final text = row.controller.text.trim();
      if (text.isEmpty) {
        // 既存のキーワードを空にしたら消す扱い。新規の空行は送らない。
        if (row.id != null) removed.add(row.id!);
        continue;
      }
      keywords.add(
        FilterKeyword(id: row.id, keyword: text, wholeWord: row.wholeWord),
      );
    }
    final filter = widget.filter;
    return FilterDraft(
      // 名前の欄が無い形（Akkoma）は、語そのものが名前 (#1445)。
      title: _shape.hasTitle
          ? _title.text.trim()
          : (keywords.firstOrNull?.keyword ?? ''),
      contexts: _contexts,
      action: _action,
      // ⚠ capsicum が知らない値は送り返す（読み捨てると保存のたびに消える・
      // #1293）。動作は、画面で変えていなければ元の値のまま。
      unknownContexts: filter?.unknownContexts ?? const [],
      rawAction: _actionEdited ? null : filter?.unknownAction,
      expiry: switch (_expiryIndex) {
        -1 => const KeepFilterExpiry(),
        _ => switch (filterExpiryChoices[_expiryIndex].$2) {
          null => const NoFilterExpiry(),
          final duration => FilterExpiresIn(duration),
        },
      },
      keywords: keywords,
      removedKeywordIds: removed,
    );
  }

  String? _validate(FilterDraft draft) {
    if (_shape.hasTitle && draft.title.isEmpty) return '名前を入れてください';
    if (draft.contexts.isEmpty && draft.unknownContexts.isEmpty) {
      return '適用先を 1 つ以上選んでください';
    }
    // ⚠ 投稿単位のフィルター（Web の「この投稿をフィルター」）はキーワードを
    // 持たない。名前や期限を変えられるように、投稿があれば通す (#1293)。
    final hasStatuses = (widget.filter?.statusCount ?? 0) > 0;
    if (draft.keywords.isEmpty && !hasStatuses) {
      return _shape.singleKeyword ? 'キーワードを入れてください' : 'キーワードを 1 つ以上入れてください';
    }
    return null;
  }

  /// 保存の後の読み直しに失敗していたら記録する (#1471)。保存は済んでいるので、
  /// 画面には出さない。
  void _reportReload() {
    final adapter = _account?.adapter;
    if (adapter != null) reportAkkomaFilterErrors(adapter, 'filter saved');
  }

  Future<void> _save() async {
    final support = _support;
    if (support == null || _saving) return;
    final draft = _draft();
    final messenger = ScaffoldMessenger.of(context);
    final invalid = _validate(draft);
    if (invalid != null) {
      messenger.showSnackBar(SnackBar(content: Text(invalid)));
      return;
    }
    final reblogLabel = ref.read(reblogLabelProvider);
    setState(() => _saving = true);
    try {
      if (_isNew) {
        await support.createFilter(draft);
      } else {
        await support.updateFilter(widget.filter!.id, draft);
      }
      _reportReload();
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e, st) {
      // ⚠ 422 は入力の検証で弾かれたもの（理由は下の SnackBar に出す）。
      // 障害ではないので送らない（#1047 のリリース前レビュー）。Akkoma は、要求の
      // 形の検証（OpenApiSpex）で弾くと 400 を返す (#1473)。
      final status = e is DioException ? e.response?.statusCode : null;
      final rejected =
          status == 422 ||
          (status == 400 && support.filterShape == FilterShape.akkomaV1);
      if (!rejected) {
        reportOpFailure(
          tagKey: 'filter.op',
          operation: _isNew ? 'create' : 'update',
          error: e,
          stackTrace: st,
          account: _account,
        );
      }
      if (!mounted) return;
      setState(() => _saving = false);
      // ⚠ Mastodon の 422 は人間向けの文で返る（「メディアをぼかす」を知らない
      // 古い版など）。版で分岐せず、理由をそのまま添える。
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            upstreamFailureText('フィルターの保存に失敗しました', e, reblogLabel: reblogLabel),
          ),
        ),
      );
    }
  }

  Future<void> _delete() async {
    final support = _support;
    final filter = widget.filter;
    if (support == null || filter == null || _saving) return;
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('フィルターを削除'),
        content: Text('「${filter.title}」を削除しますか？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('キャンセル'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('削除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _saving = true);
    try {
      await support.deleteFilter(filter.id);
      _reportReload();
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e, st) {
      reportOpFailure(
        tagKey: 'filter.op',
        operation: 'delete',
        error: e,
        stackTrace: st,
        account: _account,
      );
      if (!mounted) return;
      setState(() => _saving = false);
      messenger.showSnackBar(const SnackBar(content: Text('フィルターの削除に失敗しました')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final existingExpiry = widget.filter?.expiresAt;
    final shape = _shape;
    return Scaffold(
      appBar: AppBar(
        title: Text(_isNew ? 'フィルターを作成' : 'フィルターを編集'),
        actions: [
          if (!_isNew)
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: '削除',
              onPressed: _saving ? null : _delete,
            ),
          TextButton(
            onPressed: _saving ? null : _save,
            child: const Text('保存'),
          ),
        ],
      ),
      body: BottomSafeArea(
        child: AbsorbPointer(
          absorbing: _saving,
          child: ListView(
            padding: const EdgeInsets.symmetric(vertical: 8),
            children: [
              // ⚠ Akkoma（v1）は 1 件 1 語で名前を持たない (#1445)。
              if (shape.hasTitle)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: TextField(
                    controller: _title,
                    decoration: const InputDecoration(labelText: '名前'),
                    maxLength: kFilterTitleMaxLength,
                  ),
                ),
              _SectionHeader('キーワード'),
              for (final row in _keywords) _keywordTile(row),
              if (!shape.singleKeyword)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    icon: const Icon(Icons.add),
                    label: const Text('キーワードを追加'),
                    onPressed: () =>
                        setState(() => _keywords.add(_KeywordRow())),
                  ),
                ),
              _SectionHeader('適用先'),
              for (final context in FilterContext.values.where(
                shape.contexts.contains,
              ))
                CheckboxListTile(
                  value: _contexts.contains(context),
                  title: Text(filterContextLabel(context)),
                  subtitle: Text(filterContextHint(context)),
                  onChanged: (checked) => setState(() {
                    if (checked == true) {
                      _contexts.add(context);
                    } else {
                      _contexts.remove(context);
                    }
                  }),
                ),
              _SectionHeader('フィルターの動作'),
              RadioGroup<FilterAction>(
                groupValue: _action,
                onChanged: (value) {
                  if (value == null) return;
                  setState(() {
                    _action = value;
                    _actionEdited = true;
                  });
                },
                child: Column(
                  children: [
                    for (final action in FilterAction.values.where(
                      shape.actions.contains,
                    ))
                      RadioListTile<FilterAction>(
                        value: action,
                        title: Text(filterActionLabel(action)),
                        subtitle: Text(filterActionHint(action)),
                      ),
                  ],
                ),
              ),
              _SectionHeader('有効期限'),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: DropdownButton<int>(
                  isExpanded: true,
                  value: _expiryIndex,
                  items: [
                    if (existingExpiry != null)
                      DropdownMenuItem(
                        value: -1,
                        child: Text(
                          '変えない（${formatFilterExpiry(existingExpiry.toLocal())} まで）',
                        ),
                      ),
                    for (var i = 0; i < filterExpiryChoices.length; i++)
                      DropdownMenuItem(
                        value: i,
                        child: Text(filterExpiryChoices[i].$1),
                      ),
                  ],
                  onChanged: (value) {
                    if (value != null) setState(() => _expiryIndex = value);
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text(
                  '保存した内容は、次に読み込んだ投稿から効きます。',
                  style: theme.textTheme.bodySmall,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _keywordTile(_KeywordRow row) => Padding(
    padding: const EdgeInsets.only(left: 16, right: 4),
    child: Row(
      children: [
        Expanded(
          child: TextField(
            controller: row.controller,
            decoration: const InputDecoration(hintText: 'キーワード'),
            maxLength: kFilterKeywordMaxLength,
          ),
        ),
        const SizedBox(width: 8),
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Checkbox(
              value: row.wholeWord,
              onChanged: (value) =>
                  setState(() => row.wholeWord = value ?? true),
            ),
            Text('単語全体', style: Theme.of(context).textTheme.labelSmall),
          ],
        ),
        // ⚠ 1 語の形（Akkoma）では外せない（外すとフィルターごと消える意味に
        // なるので、消すのは右上の削除で）。
        if (!_shape.singleKeyword)
          IconButton(
            icon: const Icon(Icons.remove_circle_outline),
            tooltip: 'このキーワードを外す',
            onPressed: () => setState(() {
              _keywords.remove(row);
              if (row.id != null) _removedKeywordIds.add(row.id!);
              row.controller.dispose();
              if (_keywords.isEmpty) _keywords.add(_KeywordRow());
            }),
          ),
      ],
    ),
  );
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.label);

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
