import 'dart:async';
import 'dart:convert';

import 'package:capsicum_core/capsicum_core.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../util/exception_scrub.dart';
import 'compose_draft_attachment.dart';

/// 入力中の投稿をローカルに自動保存する内容 (#966 / #964 / #1130)。
///
/// **ローカル添付はパスで覚える (#1130)。** ⚠ **実体を持つわけではない** ——
/// ファイルパス依存で OS の一時領域が消えると失効する、という前提は変わって
/// いない。消えていたぶんは復元時に落として数を伝える
/// （[resolveComposeDraftAttachments]）。⚠ **ドライブ添付は対象外**（戻すには
/// id から取り直す API 呼び出しが要り、レイヤも乗らない）。
///
/// パスまで覚えるようにしたのは #1129 でレイヤ列（[ComposeDraftAttachment.layers]）
/// を持つようになったため。**レイヤだけ覚えても、重ねる相手が戻らなければ
/// 戻せない。**アンケート・予約時刻は従来どおり対象外 (#964)。
class ComposeDraft {
  final String text;
  final String cwText;
  final bool cwEnabled;

  /// 保存時点の添付の**総数**（ドライブ添付を含む）。
  ///
  /// ⚠ [attachments] の長さと一致しない。差は「戻せないぶん」で、復元時の
  /// 注記に使う。
  final int attachmentCount;

  /// 戻せる見込みのあるローカル添付 (#1130)。⚠ **実在は復元時に確かめる。**
  final List<ComposeDraftAttachment> attachments;

  /// 公開範囲 (#964)。旧スロット（保存していなかった頃）から読んだときは null。
  final PostScope? scope;

  /// 閲覧注意 (#964)。CW とは独立したトグル（`_sensitiveEnabled`）。
  final bool sensitive;

  /// ローカルのみ (#964)。
  final bool localOnly;

  /// 最後に保存した時刻 (#964)。画面に「自動保存 12:34」として出す。
  /// 旧スロットから読んだときは null。
  final DateTime? savedAt;

  /// 利用者が**自分で選んだ**設定の名前 (#1195)。いまは `scope` だけ。
  ///
  /// ⚠⚠ **[scope] が入っていることは「選んだ」を意味しない。**フォームを開いた
  /// 時点でアカウントの既定が `_scope` に入るので、**公開範囲に一度も触らずに
  /// 本文だけ打っても保存される**。それを「選択」として戻すと、サーバー側で
  /// 既定を変えても古い値が残り続ける（[#1185](https://github.com/pooza/capsicum/issues/1185)
  /// が反映されない）。
  ///
  /// ⚠ **null は「分からない」**（旧スロット由来でキーが無い）。⚠⚠ **安全側＝
  /// 「全部選んだ」として扱う** —— #964 の守り（本文だけ戻して公開範囲が既定へ
  /// 戻る事故を防ぐ）を、互換の都合で外さないため。空の集合は「何も選んでいない」。
  ///
  /// ⚠ [#1194](https://github.com/pooza/capsicum/issues/1194) で `sensitive` /
  /// `language` もサーバー既定を読むようになったら、**ここに名前を足すだけ**で
  /// 同じ扱いにできる（bool を増やさず集合にしてあるのはそのため）。
  final Set<String>? chosen;

  /// 投稿言語と引用の許可。⚠ **選んだものだけ戻す**（[chosen]）。値が無ければ
  /// 触らない。保存しないと、再編集で「許可しない」が既定へ広がる。
  final String? language;
  final String? quoteApprovalPolicy;

  /// 返信・引用の置き場から退避したものなら、元の置き場の名前
  /// （[ComposeDraftStore.slotFor]）。返信・引用として開き直すために使う。
  final String? origin;

  /// 本文が入った状態で開いたフォームなら、開いたときの本文
  /// （[ComposeDraftStore.restoreContinuing]）。
  final String? seed;

  /// 指名（Misskey の `specified`）の宛先の利用者 id (#1264)。足した順。
  ///
  /// ⚠ **id だけ持つ。**表示名とアイコンは復元のあとで取り直す（サーバー側の
  /// 下書きの `visibleUserIds` と同じ扱い・#1165）。⚠ 宛先を一覧で渡さない
  /// サーバー（Mastodon）では常に空。
  ///
  /// ⚠ **公開範囲が指名でなくても持つ。**宛先は範囲を切り替えても画面に残る
  /// ので、保存だけ範囲で落とすと「指名へ戻したら宛先が消えた」になる。送るか
  /// どうかは送信時に決める（`directRecipientIdsToSend`）。
  final List<String> recipientIds;

  const ComposeDraft({
    required this.text,
    this.cwText = '',
    this.cwEnabled = false,
    this.attachmentCount = 0,
    this.attachments = const [],
    this.scope,
    this.sensitive = false,
    this.localOnly = false,
    this.savedAt,
    this.chosen,
    this.recipientIds = const [],
    this.language,
    this.quoteApprovalPolicy,
    this.origin,
    this.seed,
  });

  bool get hasText => text.isNotEmpty;

  /// [field] を利用者が選んだか (#1195)。⚠ **旧スロット（[chosen] が null）は
  /// 「選んだ」に倒す**（上の doc）。
  bool isChosen(String field) => chosen == null || chosen!.contains(field);

  /// 入力の中身が同じか (#1480)。開いたときから何も変えていないフォームを
  /// 保存しないために使う（返信は開いた時点でメンションが入っている）。
  ///
  /// ⚠ [savedAt] は見ない。添付は件数だけを見る（開いた時点で添付があるのは
  /// 「削除して再編集」だけで、そちらは変えていなくても保存する）。言語と引用の
  /// 許可は、選んだときだけ見る（既定は開いたあとに決まることがある）。
  bool sameInputAs(ComposeDraft other) =>
      text == other.text &&
      cwText == other.cwText &&
      cwEnabled == other.cwEnabled &&
      attachmentCount == other.attachmentCount &&
      scope == other.scope &&
      sensitive == other.sensitive &&
      localOnly == other.localOnly &&
      _sameSet(chosen ?? const {}, other.chosen ?? const {}) &&
      (!isChosen(ComposeDraftStore.chosenLanguage) ||
          language == other.language) &&
      (!isChosen(ComposeDraftStore.chosenQuotePolicy) ||
          quoteApprovalPolicy == other.quoteApprovalPolicy) &&
      _sameSet(recipientIds.toSet(), other.recipientIds.toSet());

  static bool _sameSet(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);

  /// 戻すものが何も無い (#1195)。
  ///
  /// ⚠⚠ **これを「下書きなし」として扱う。**`PopScope` の離脱時保存は無条件に
  /// 走るので、**フォームを開いて何も打たずに閉じるだけで空の下書きが書かれて
  /// いた**。`''` は `null` ではないため、以後ずっと「下書きあり」と判定され、
  /// 触っていない公開範囲が固定されていた（#1195）。
  ///
  /// ⚠ **選んだ設定があるなら空ではない** —— 公開範囲だけ変えて本文を書かずに
  /// 閉じた場合、それは**選択なので残す**。
  ///
  /// ⚠ 本文が無ければ #964 の守り（本文だけ戻して公開範囲が既定へ戻る事故）は
  /// そもそも当たらないので、丸ごと捨ててよい。
  ///
  /// ⚠ **宛先があるなら空ではない** (#1264)。返信のように開いた時点で宛先が
  /// 入っている画面では、何も変えていないことを画面側が見る（[sameInputAs]）。
  bool get isEmpty =>
      text.isEmpty &&
      cwText.isEmpty &&
      !cwEnabled &&
      attachmentCount == 0 &&
      attachments.isEmpty &&
      recipientIds.isEmpty &&
      !(chosen?.isNotEmpty ?? false);
}

/// 退避してある書きかけ (#1480)。[slot] は開く・捨てるときに渡す。
typedef StashedComposeDraft = ({String slot, ComposeDraft draft});

/// 下書きの書き込みが拒まれた (#1011)。
///
/// `SharedPreferences` の setter は失敗しても投げず false を返すので、ここで
/// 例外へ翻訳する。**意図的な no-op（破棄済み・別の画面が片づけた）と同じ null にしない**
/// ため — 呼び出し側が区別できないと、失敗が観測も通知もされないまま古い保存
/// 時刻が表示に残る（Codex P2 / PR #1013）。
///
/// ⚠ **メッセージに本文を載せない。** Sentry へ出る。
class ComposeDraftSaveException implements Exception {
  const ComposeDraftSaveException(this.message);

  final String message;

  @override
  String toString() => 'ComposeDraftSaveException: $message';
}

/// 投稿フォームのローカル自動保存の永続化 (#966 / #964)。
///
/// UI から切り離してあるのは、「破棄したあとは書き戻さない」という副作用の順序
/// が壊れやすく、テストで固定しておきたいため。
///
/// ## スロットはアカウント別 (#964)
///
/// 以前は `compose_draft_text` 等の**単一グローバルスロット**で、A アカウントで
/// 書きかけた本文が B アカウントの新規投稿画面に出てきていた。キーに
/// `AccountKey.toStorageKey()` を後置して分離する。[accountKey] が null（アカ
/// ウント未確定）のときは旧キーをそのまま使う。
///
/// 旧スロットに残っている入力は、**最初に読んだアカウントへ引き取る**
/// （[restore] 内で移行し、旧キーは消す）。捨てる選択肢もあったが、書きかけを
/// 黙って失うほうが害が大きい。
///
/// ## 書きかけの身元 (#969 / #1480)
///
/// **インスタンスは 1 コンポーズ画面につき 1 つ**だが、置き場は共有される。
/// デスクトップではショートカットやメニューバーからコンポーズ画面を重ねて開ける。
/// そこで、置き場の中身が**どの書きかけのものか**を [_owners] で覚える。
///
/// - 同じ書きかけを 2 枚で開いていて、片方が [clear]（投稿・サーバー下書き保存）
///   したら、もう片方は書き戻さない（[superseded]）。消したはずの本文が復活すると
///   二重投稿の種になる (#969)
/// - 別の書きかけが置き場に入っていたら、上書きせずに退避する
/// - 退避された側の画面は、**退避先に続けて保存する**。投稿したら退避先を消す
/// - 消してよいのは、自分の書きかけだけ
///
/// ⚠ 身元は端末に残さない。守る相手は「同時に開いている画面」だけなので、アプリが
/// 動いている間だけ分かればよい。
///
/// ## 返信・引用は相手の投稿ごとの置き場 (#1480)
///
/// [slot] を渡すと、新規投稿の置き場とは別の場所に保存する（[slotFor]）。同じ投稿に
/// もう一度返信・引用するフォームを開くと戻る。⚠ 溜まり続けないよう、[maxSlots] 件・
/// [slotLifetime] で古いものから消す。
///
/// ## 本文が入った状態で開いたフォーム (#1480)
///
/// 投稿バーから広げた・共有・テンプレートなどは [restore] を呼ばない。新規投稿の置き場を
/// 使うが、先にあった書きかけは読まない。最初に保存するときに退避する
/// （[stashed]）。保存するまでは置き場に触らない —— 開いて閉じただけ・投稿した
/// だけで、関係のない書きかけを消さないため。
class ComposeDraftStore {
  /// [accountKey] は `AccountKey.toStorageKey()`。null なら旧グローバルスロット。
  ComposeDraftStore({this.accountKey, String? slot})
    : _slot = slot,
      _epoch = _accountEpochs[accountKey] ?? 0;

  /// スロットを分けるアカウント識別子 (#964)。
  final String? accountKey;

  /// 相手の投稿ごとの置き場 (#1480・[slotFor])。null なら新規投稿の置き場。
  String? get slot => _slot;
  String? _slot;

  /// 置き場を替える（再編集で返信をやめたとき）。次の [save] で移る。
  ///
  /// ⚠ 替えないと、消えた投稿の置き場に残り、開き直す手段が無い。
  void moveTo(String? slot) => _slot = slot;

  /// この画面が書いている書きかけ。まだ保存も復元もしていなければ null。
  _DraftIdentity? _identity;

  /// 置き場（[_ownerKey]）に入っている書きかけの身元。
  static final _owners = <String, _DraftIdentity>{};

  /// アカウントを消した回数。消したあとに、開いたままの画面が書き戻さないため。
  static final _accountEpochs = <String?, int>{};
  final int _epoch;

  String? _seed;
  bool _restoreAbandoned = false;

  /// 返信先・引用元から置き場の名前を決める (#1480)。どちらも無ければ null
  /// （新規投稿の置き場）。
  ///
  /// ⚠ 削除して再編集も同じ関数を通す。元の投稿は消えているので「同じ投稿を
  /// もう一度再編集する」ことはできないが、返信・引用なら相手の投稿から開き直せる。
  static String? slotFor({String? replyToId, String? quoteId}) {
    if (replyToId != null) return 'reply:$replyToId';
    if (quoteId != null) return 'quote:$quoteId';
    return null;
  }

  static const _stashPrefix = 'stash:';

  /// 新規投稿以外の置き場を、アカウントごとに何件まで持つか (#1480)。
  static const maxSlots = 30;

  /// 新規投稿以外の置き場を、最後の保存からどれだけ持つか (#1480)。
  static const slotLifetime = Duration(days: 30);

  /// 使っている置き場の一覧 (#1480)。⚠ **最後に保存した順**（末尾が新しい）。
  static const slotsKey = 'compose_draft_slots';

  static const textKey = 'compose_draft_text';
  static const cwTextKey = 'compose_draft_cw_text';
  static const cwEnabledKey = 'compose_draft_cw_enabled';
  static const attachmentCountKey = 'compose_draft_attachment_count';

  /// ローカル添付の記述 (#1130)。JSON の配列を 1 本の文字列で持つ。
  ///
  /// ⚠ **件数 ([attachmentCountKey]) と別キーにしてある。**旧スロットには件数
  /// しか無いので、こちらが無い＝「戻せる添付は無い」として素直に読める。
  static const attachmentsKey = 'compose_draft_attachments';
  static const scopeKey = 'compose_draft_scope';
  static const sensitiveKey = 'compose_draft_sensitive';
  static const localOnlyKey = 'compose_draft_local_only';
  static const savedAtKey = 'compose_draft_saved_at';

  /// 利用者が自分で選んだ設定の名前 (#1195)。⚠ **キーが無い＝旧スロット**で、
  /// [ComposeDraft.isChosen] が「全部選んだ」に倒す。
  static const chosenKey = 'compose_draft_chosen';

  /// 指名の宛先の利用者 id (#1264)。⚠ **キーが無い＝宛先なし**（旧スロットも
  /// 同じに読める）。
  static const recipientsKey = 'compose_draft_recipients';

  /// [chosenKey] に入る名前 (#1195)。⚠ **文字列を直に書かない** —— 保存した値と
  /// 読む値がずれると、黙って「選んでいない」扱いになる。
  ///
  /// ⚠ [#1194](https://github.com/pooza/capsicum/issues/1194) で `sensitive` /
  /// `language` もサーバー既定を読むようになったら、ここに足す。
  static const chosenScope = 'scope';
  static const chosenLanguage = 'language';
  static const chosenQuotePolicy = 'quote_policy';
  static const chosenSensitive = 'sensitive';

  /// 「ローカルのみ」を自分で切り替えたか（v2.17 の PR #1460 の Codex P2）。
  /// ⚠ 印が無いと、下書きを戻したときにいまの既定を使う（`localOnlyToRestore`）。
  static const chosenLocalOnly = 'local_only';

  /// 以前の版が使っていた世代印。いまは書かない。⚠ 端末に残っているので、
  /// アカウントの掃除 ([clearForAccount]) では消す。
  static const generationKey = 'compose_draft_generation';

  static const languageKey = 'compose_draft_language';
  static const quotePolicyKey = 'compose_draft_quote_policy';
  static const originKey = 'compose_draft_origin';
  static const seedKey = 'compose_draft_seed';

  /// このスロットが使う全キー。アカウント別スロットの掃除 ([clearForAccount])
  /// と、旧スロットからの移行で使う。
  static const _allKeys = <String>[
    textKey,
    cwTextKey,
    cwEnabledKey,
    attachmentCountKey,
    attachmentsKey,
    scopeKey,
    sensitiveKey,
    localOnlyKey,
    savedAtKey,
    chosenKey,
    recipientsKey,
    languageKey,
    quotePolicyKey,
    originKey,
    seedKey,
  ];

  bool _discarded = false;
  bool _superseded = false;

  /// [save] / [clear] / [restore] を**アカウントごとに直列化する**
  /// (Codex P2 / PR #1016)。
  ///
  /// ⚠⚠ **「割り込みを検出して後始末する」設計は破綻する。**それぞれが
  /// `SharedPreferences` への往復を何度も挟むので、片方の書き込みがもう片方の
  /// 削除の合間に着地しうる。v1.60 のリリース前レビューでこれを見つけ、
  /// 「取消に追い越された save は自分の書き込みを消す」形で塞いだが、**その
  /// 片づけ自体が次の破壊を作った**:
  ///
  /// 1. save#1 が走行中
  /// 2. 取消 (`clear(discard: false)`) が完走
  /// 3. ユーザーが書き直し、save#2 が**新しい本文を保存して完了**
  /// 4. そこへ save#1 が追いつき、`_removeAll` が**save#2 のぶんごと消す**
  ///
  /// 画面は save#2 の「自動保存 hh:mm」を出したまま、再起動すると何も戻らない。
  ///
  /// 検出して直すのではなく**重ならないようにする**。順番に流せば、どの操作も
  /// 「直前の操作が終わった状態」だけを見ればよくなり、上の分岐そのものが
  /// 起きなくなる。
  ///
  /// ⚠ 画面ごとではなくアカウントごと (#1480)。別の画面の書きかけを退避するので、
  /// 相手の保存と重なると、書いている途中の中身を移してしまう。
  static final _queues = <String?, Future<void>>{};

  /// [body] を、同じアカウントの直前の操作が終わってから実行する。
  Future<T> _serialized<T>(Future<T> Function() body) =>
      _serializedFor(accountKey, body);

  static Future<T> _serializedFor<T>(
    String? accountKey,
    Future<T> Function() body,
  ) {
    final previous = _queues[accountKey] ?? Future<void>.value();
    final done = Completer<void>();
    _queues[accountKey] = done.future;
    // ⚠ 前の操作が投げても列を止めない（[save] は書き込み拒否で投げる）。
    return previous.catchError((_) {}).then((_) => body()).whenComplete(() {
      if (identical(_queues[accountKey], done.future)) {
        _queues.remove(accountKey);
      }
      done.complete();
    });
  }

  /// [clear] を通ったあとかどうか。
  bool get discarded => _discarded;

  /// **別の画面が、同じ書きかけを [clear] した**あとかどうか (#1012)。
  ///
  /// ⚠ **恒久ではない。**この画面自身の「取消」(`clear(discard: false)`) のあとは
  /// 新しい書きかけになり、保存が復活する。[save] が書けたら false へ戻す。
  ///
  /// ⚠ **[discarded] と混ぜない。**どちらも [save] が null を返すが、意味が
  /// 正反対:
  ///
  /// - [discarded] — **この画面が**投稿 / サーバー下書き保存を終えた。直後に
  ///   画面が閉じるので、保存されないことに実害は無い
  /// - [superseded] — **別の画面が**片づけた。こちらの画面はまだ開いていて、
  ///   ユーザーは書き続けられる。**なのに保存されない**
  ///
  /// 呼び出し側はこれを見て「自動保存 hh:mm」を下ろすこと。残すと、**書けて
  /// いないのに最後に成功した時刻が出たまま固まる**（#964 の主目的が
  /// 「保存タイミングの可視化」である以上、表示が実態と食い違うと効果が反転
  /// する）。#1011 が書き込み拒否で同じ判断をしたのと同型。
  bool get superseded => _superseded;

  String _k(String base) => _slotKey(base, slot);

  String _slotKey(String base, String? slot) => _keyFor(base, accountKey, slot);

  static String _keyFor(String base, String? accountKey, String? slot) {
    final account = accountKey == null ? base : '${base}_$accountKey';
    return slot == null ? account : '$account#$slot';
  }

  String _ownerKey(String? slot) => _slotKey(textKey, slot);

  /// 自分の書きかけがいま入っている置き場。どこにも無ければ null。
  ///
  /// ⚠ 別の画面に退避されていれば、[slot] とは違う場所になる。
  ({String? slot})? _home(SharedPreferences prefs) {
    final identity = _identity;
    if (identity == null) return null;
    for (final candidate in [slot, null, ..._slots(prefs)]) {
      if (identical(_owners[_ownerKey(candidate)], identity)) {
        return (slot: candidate);
      }
    }
    return null;
  }

  /// [slot] の中身と身元、一覧の登録を消す。すべて消せたら true。
  Future<bool> _removeSlot(SharedPreferences prefs, String? slot) async {
    _owners.remove(_ownerKey(slot));
    final removed = await _removeAll(prefs, (base) => _slotKey(base, slot));
    if (slot == null) return removed;
    return await _forgetSlot(prefs, slot) && removed;
  }

  List<String> _slots(SharedPreferences prefs) =>
      prefs.getStringList(_slotKey(slotsKey, null)) ?? const [];

  /// [slot] が期限を過ぎたか (#1480)。
  ///
  /// ⚠ 退避した書きかけは**退避した時刻**から数える。中の保存時刻は書いたときの
  /// ものなので、そちらで数えると、前から置いてあった書きかけが退避した途端に
  /// 期限切れになる。
  bool _expired(SharedPreferences prefs, String slot, DateTime now) {
    final DateTime? since;
    if (slot.startsWith(_stashPrefix)) {
      final stamp = int.tryParse(slot.substring(_stashPrefix.length));
      since = stamp == null ? null : DateTime.fromMicrosecondsSinceEpoch(stamp);
    } else {
      since = DateTime.tryParse(
        prefs.getString(_slotKey(savedAtKey, slot)) ?? '',
      );
    }
    return since == null || now.difference(since) > slotLifetime;
  }

  /// [slot] を「いちばん新しい」にし、多すぎる・古すぎる置き場を消す (#1480)。
  ///
  /// ⚠ 一覧の読み書きの間に await を挟まない。別の画面の更新と重なると、片方の
  /// 登録が一覧から消えて、消す機会の無いキーが残る。
  Future<bool> _touchSlot(
    SharedPreferences prefs,
    String slot,
    DateTime now,
  ) async {
    final kept = <String>[];
    final dropped = <String>[];
    for (final other in _slots(prefs)) {
      if (other == slot) continue;
      (_expired(prefs, other, now) ? dropped : kept).add(other);
    }
    kept.add(slot);
    while (kept.length > maxSlots) {
      dropped.add(kept.removeAt(0));
    }
    final ok = await prefs.setStringList(_slotKey(slotsKey, null), kept);
    for (final other in dropped) {
      _owners.remove(_ownerKey(other));
      await _removeAll(prefs, (base) => _slotKey(base, other));
    }
    return ok;
  }

  Future<bool> _forgetSlot(SharedPreferences prefs, String slot) {
    final slots = _slots(prefs);
    if (!slots.contains(slot)) return Future.value(true);
    return prefs.setStringList(_slotKey(slotsKey, null), [
      for (final other in slots)
        if (other != slot) other,
    ]);
  }

  /// [from] にある書きかけを、退避の置き場へ移す (#1480)。
  ///
  /// ⚠ 移し先に書けなければ投げる（元は消さない）。書きかけた移し先は消す ——
  /// 残すと、自動保存のたびに同じ書きかけが増え、古いものを押し出す。
  Future<void> _stash(
    SharedPreferences prefs,
    String? from,
    DateTime now,
  ) async {
    final ComposeDraft? existing;
    try {
      existing = _read(prefs, (base) => _slotKey(base, from));
    } catch (e) {
      // 読めない書きかけは移せない。止めると、この画面の保存が永久に失敗する。
      debugLogException('capsicum: unreadable compose draft overwritten', e);
      return;
    }
    if (existing == null) return;
    // ⚠ 名前は重ねない。[openStashed] では、開くものと退避するものが同時に在る。
    final slots = _slots(prefs);
    var stamp = now.microsecondsSinceEpoch;
    while (slots.contains('$_stashPrefix$stamp')) {
      stamp++;
    }
    final target = '$_stashPrefix$stamp';
    // ⚠ 時刻は元の保存時刻のまま。一覧に「いつ書いたか」を出すため。
    final written = await _write(
      prefs,
      (base) => _slotKey(base, target),
      existing,
      savedAt: existing.savedAt ?? now,
      origin: from ?? existing.origin,
      seed: existing.seed,
    );
    if (!written || !await _touchSlot(prefs, target, now)) {
      await _removeSlot(prefs, target);
      throw const ComposeDraftSaveException(
        'shared preferences rejected stash',
      );
    }
    // 書いている画面があれば、続きは移し先に保存する。
    final owner = _owners[_ownerKey(from)];
    if (owner != null) _owners[_ownerKey(target)] = owner;
    await _removeSlot(prefs, from);
  }

  /// 退避してある書きかけの一覧 (#1480)。新しいものが先。
  ///
  /// 期限を過ぎた置き場は、ここで消す（返信・引用のぶんも）。
  Future<List<StashedComposeDraft>> stashed({required DateTime now}) =>
      _serialized(() async {
        final prefs = await SharedPreferences.getInstance();
        final result = <StashedComposeDraft>[];
        for (final slot in _slots(prefs)) {
          if (_expired(prefs, slot, now)) {
            await _removeSlot(prefs, slot);
            continue;
          }
          if (!slot.startsWith(_stashPrefix)) continue;
          // ⚠ いまこの画面が書いているものは「ほか」ではない。
          final identity = _identity;
          if (identity != null &&
              identical(_owners[_ownerKey(slot)], identity)) {
            continue;
          }
          final draft = _read(prefs, (base) => _slotKey(base, slot));
          if (draft == null) continue;
          result.add((slot: slot, draft: draft));
        }
        return result.reversed.toList();
      });

  /// 退避してある書きかけを捨てる (#1480)。消し切れなければ投げる。
  Future<void> deleteStashed(String slot) => _serialized(() async {
    final prefs = await SharedPreferences.getInstance();
    if (await _removeSlot(prefs, slot)) return;
    throw const ComposeDraftSaveException('shared preferences rejected delete');
  });

  /// 退避してある書きかけを [into] へ戻す (#1480)。null なら新規投稿の置き場、
  /// 返信・引用として開き直すなら [ComposeDraft.origin]。いまそこにある書きかけは、
  /// 入れ替わりに退避する。戻せたら true。
  ///
  /// ⚠ このあと呼び出し側はフォームを開き直す。この画面からはもう保存しない。
  Future<bool> openStashed(
    String slot, {
    required DateTime now,
    String? into,
  }) => _serialized(() async {
    final prefs = await SharedPreferences.getInstance();
    final draft = _read(prefs, (base) => _slotKey(base, slot));
    if (draft == null) return false;
    await _stash(prefs, into, now);
    final written = await _write(
      prefs,
      (base) => _slotKey(base, into),
      draft,
      savedAt: draft.savedAt ?? now,
      seed: draft.seed,
    );
    if (!written || (into != null && !await _touchSlot(prefs, into, now))) {
      throw const ComposeDraftSaveException(
        'shared preferences rejected write',
      );
    }
    final owner = _owners[_ownerKey(slot)];
    if (owner != null) _owners[_ownerKey(into)] = owner;
    await _removeSlot(prefs, slot);
    _discarded = true;
    return true;
  });

  /// 現在の入力を保存する。[clear] 済みなら何もしない。
  ///
  /// 投稿成功・サーバー下書き保存はどちらも [clear] の直後に画面を閉じるため、
  /// 離脱時の自動保存 (#966) がそのまま走ると**消したはずの本文が書き戻る**。
  /// 破棄済みを覚えて no-op にすることで、経路の順序に依存しなくなる。
  ///
  /// さらに、**別の画面が同じ書きかけを [clear] していたら**書き戻さない (#969)。
  ///
  /// 保存した時刻を返す（画面の「自動保存 12:34」に使う）。**意図的な no-op**
  /// （破棄済み・別の画面が片づけた）では null。⚠ **時刻は呼び出し側が渡す** —
  /// `DateTime.now()` を内部で呼ぶとテストで固定できない。
  ///
  /// ⚠ **書き込みが拒まれたら [ComposeDraftSaveException] を投げる (#1011)。**
  /// null と混ぜると、呼び出し側が「意図した no-op」と区別できず、失敗が観測も
  /// 通知もされないまま**古い保存時刻が表示に残る**（Codex P2 / PR #1013）。
  Future<DateTime?> save(ComposeDraft draft, {required DateTime now}) =>
      _serialized(() => _save(draft, now: now));

  Future<DateTime?> _save(ComposeDraft draft, {required DateTime now}) async {
    if (_discarded) return null;
    if ((_identity?.closed ?? false) ||
        _epoch != (_accountEpochs[accountKey] ?? 0)) {
      // ⚠ 黙って null を返すだけだと、呼び出し側は「保存できた最後の時刻」を
      // 出したまま固まる (#1012)。
      _superseded = true;
      return null;
    }
    final prefs = await SharedPreferences.getInstance();
    final home = _home(prefs);
    // ⚠⚠ **空の下書きは書かずに消す (#1195)。**`PopScope` の離脱時保存は無条件に
    // 走るので、**フォームを開いて何も打たずに閉じるだけ**でここへ来る。本文に
    // `''` を書くと、触っていない公開範囲が固定されていた。
    //
    // ⚠ **自分が保存したぶんは消す。**書かないだけだと、前回までの本文が残って
    // 「消したのに戻る」になる。⚠ 自分のものでなければ触らない (#1480)。
    if (draft.isEmpty) {
      if (home != null) await _removeSlot(prefs, home.slot);
      _identity = null;
      return null;
    }

    // 退避されていれば、その場所に続けて書く。まだ場所が無い・置き場を替えた
    // （[moveTo]）なら、先にある書きかけを退避して [slot] を使う。
    final stay =
        home != null &&
        (home.slot == slot || (home.slot?.startsWith(_stashPrefix) ?? false));
    final target = stay ? home.slot : slot;
    if (!stay) {
      await _stash(prefs, slot, now);
      _owners[_ownerKey(slot)] = _identity ??= _DraftIdentity();
    }

    // ⚠ **書けたかどうかを見る (#1011)。**`setString` 等は失敗しても throw せず
    // false を返す。捨てていたため、**書けていないのに画面へ「自動保存 12:34」**
    // が出ていた。ユーザーはそれを信じてアプリを終了し、本文を失う。
    // 拒否は下で例外へ翻訳する（意図的な no-op と同じ null にしない）。
    var ok = await _write(
      prefs,
      (base) => _slotKey(base, target),
      draft,
      savedAt: now,
      origin: target == slot ? null : slot,
      seed: _seed,
    );
    if (target != null) ok = await _touchSlot(prefs, target, now) && ok;
    if (!ok) {
      throw const ComposeDraftSaveException(
        'shared preferences rejected write',
      );
    }
    // 置き場を替えたなら、書けてから元を消す。
    if (!stay && home != null) await _removeSlot(prefs, home.slot);
    _superseded = false;
    return now;
  }

  /// [draft] を [key] の置き場へ書く。拒まれた書き込みがあれば false。
  ///
  /// ⚠⚠ [origin] があるのは、返信・引用の書きかけを退避の置き場に書くとき。元の
  /// 投稿から引き継いだ公開範囲も「選んだ」として残す —— 印が無いと、新規投稿と
  /// して開いたときにアカウントの既定になり、DM の文面が公開で出る。
  Future<bool> _write(
    SharedPreferences prefs,
    String Function(String) key,
    ComposeDraft draft, {
    required DateTime savedAt,
    String? origin,
    String? seed,
  }) async {
    var ok = true;
    for (final (base, value) in [
      (languageKey, draft.language),
      (quotePolicyKey, draft.quoteApprovalPolicy),
      (originKey, origin),
      (seedKey, seed),
    ]) {
      if (value == null) {
        await prefs.remove(key(base));
      } else {
        ok = await prefs.setString(key(base), value) && ok;
      }
    }
    ok = await prefs.setString(key(textKey), draft.text) && ok;
    ok = await prefs.setString(key(cwTextKey), draft.cwText) && ok;
    ok = await prefs.setBool(key(cwEnabledKey), draft.cwEnabled) && ok;
    ok =
        await prefs.setInt(key(attachmentCountKey), draft.attachmentCount) &&
        ok;
    // ⚠ **空なら書かずに消す (#1130)。**前回のぶんが残ると、添付を全部外した
    // あとの復元で消したはずの画像が戻る。
    if (draft.attachments.isEmpty) {
      await prefs.remove(key(attachmentsKey));
    } else {
      ok =
          await prefs.setString(
            key(attachmentsKey),
            jsonEncode([for (final a in draft.attachments) a.toJson()]),
          ) &&
          ok;
    }
    ok = await prefs.setBool(key(sensitiveKey), draft.sensitive) && ok;
    ok = await prefs.setBool(key(localOnlyKey), draft.localOnly) && ok;
    ok =
        await prefs.setString(key(savedAtKey), savedAt.toIso8601String()) && ok;
    if (draft.scope != null) {
      ok = await prefs.setString(key(scopeKey), draft.scope!.name) && ok;
    } else {
      await prefs.remove(key(scopeKey));
    }
    // 利用者が自分で選んだ設定 (#1195)。⚠ **null（旧スロット）では書かない** ——
    // 消すと「分からない＝全部選んだ」に戻ってしまい、せっかく立てた印が消える。
    if (draft.chosen != null) {
      ok =
          await prefs.setStringList(
            key(chosenKey),
            {
              ...draft.chosen!,
              if (origin != null) ...[
                chosenScope,
                chosenSensitive,
                chosenLocalOnly,
              ],
            }.toList()..sort(),
          ) &&
          ok;
    }
    // 指名の宛先 (#1264)。⚠ **空なら書かずに消す** —— 前回のぶんが残ると、
    // 外したはずの宛先が次の復元で戻る（添付と同じ形・#1130）。
    if (draft.recipientIds.isEmpty) {
      await prefs.remove(key(recipientsKey));
    } else {
      ok =
          await prefs.setStringList(key(recipientsKey), draft.recipientIds) &&
          ok;
    }
    return ok;
  }

  /// 投稿バーから広げたときの復元 (#1480)。置き場にあるのが、同じ本文 [seed] で
  /// 開いて書き進めたものなら、その続きとして読む。別の書きかけなら null を返し、
  /// 触らない。
  ///
  /// ⚠ 投稿バーは、投稿せずに戻ると打ちかけの本文を残している。もう一度広げた
  /// ときにバーの本文だけから始めると、フォームで書き足したぶんが消えて見える。
  ///
  /// ⚠ 前方が一致するかでは決めない。「今日」と打っただけで、無関係な
  /// 「今日の…」の長文を開いてしまう。
  Future<ComposeDraft?> restoreContinuing(String seed) => _serialized(() async {
    _seed = seed;
    final prefs = await SharedPreferences.getInstance();
    final draft = _read(prefs, _k);
    if (draft == null || seed.trim().isEmpty || draft.seed != seed) return null;
    _adopt(draft);
    return draft;
  });

  /// 保存済みの入力を読む。何も保存されていなければ null。
  ///
  /// アカウント別スロットが空で旧グローバルスロットに中身があれば、**このアカ
  /// ウントへ引き取る** (#964)。移行は 1 度きり（旧キーを消すため）。
  ///
  /// [now] を渡すと、期限を過ぎた返信・引用の書きかけは戻さずに消す。
  Future<ComposeDraft?> restore({DateTime? now}) =>
      _serialized(() => _restore(now));

  /// 復元を諦めた（時間切れ・失敗）。遅れて読めても、自分のものとしない。
  ///
  /// ⚠ 画面には出ていない書きかけなので、次の [save] が上書きしてはいけない。
  void abandonRestore() {
    _restoreAbandoned = true;
    _identity = null;
  }

  void _adopt(ComposeDraft draft) {
    if (_restoreAbandoned) return;
    _identity = _owners[_ownerKey(slot)] ??= _DraftIdentity();
    _seed = draft.seed;
  }

  Future<ComposeDraft?> _restore(DateTime? now) async {
    final prefs = await SharedPreferences.getInstance();
    if (slot case final slot? when now != null && _expired(prefs, slot, now)) {
      await _removeSlot(prefs, slot);
      return null;
    }

    var draft = _read(prefs, _k);
    if (draft == null && accountKey != null && slot == null) {
      final legacy = _read(prefs, (k) => k);
      if (legacy != null) {
        await _removeAll(prefs, (k) => k);
        // ⚠ **公開 [save] を呼ばない (Codex P2 / PR #1016)。**直列化を入れた
        // ので、列の中から公開 API を呼ぶと**自分が持っている順番を待って
        // デッドロックする**。内部呼び出しは private 側へ向ける。
        await _save(legacy, now: legacy.savedAt ?? DateTime.now());
        draft = legacy;
      }
    }
    if (draft != null) _adopt(draft);
    return draft;
  }

  ComposeDraft? _read(SharedPreferences prefs, String Function(String) key) {
    final text = prefs.getString(key(textKey));
    final cwText = prefs.getString(key(cwTextKey));
    final cwEnabled = prefs.getBool(key(cwEnabledKey)) ?? false;
    if (text == null && cwText == null && !cwEnabled) return null;
    final scopeName = prefs.getString(key(scopeKey));
    final savedAt = prefs.getString(key(savedAtKey));
    final chosen = prefs.getStringList(key(chosenKey));
    final draft = ComposeDraft(
      text: text ?? '',
      cwText: cwText ?? '',
      cwEnabled: cwEnabled,
      attachmentCount: prefs.getInt(key(attachmentCountKey)) ?? 0,
      attachments: _readAttachments(prefs.getString(key(attachmentsKey))),
      // 旧スロット由来や、未知の値（enum の増減）では null に落とす。落として
      // 困るのは既定値へ戻ることだけで、本文は失わない。
      scope: scopeName == null
          ? null
          : PostScope.values.where((s) => s.name == scopeName).firstOrNull,
      sensitive: prefs.getBool(key(sensitiveKey)) ?? false,
      localOnly: prefs.getBool(key(localOnlyKey)) ?? false,
      savedAt: savedAt == null ? null : DateTime.tryParse(savedAt),
      // ⚠ **キーが無ければ null のまま**（旧スロット＝「分からない」）。
      chosen: chosen?.toSet(),
      recipientIds: prefs.getStringList(key(recipientsKey)) ?? const [],
      language: prefs.getString(key(languageKey)),
      quoteApprovalPolicy: prefs.getString(key(quotePolicyKey)),
      origin: prefs.getString(key(originKey)),
      seed: prefs.getString(key(seedKey)),
    );
    // ⚠⚠ **読む側でも空を落とす (#1195)。**[_save] で書かないようにしただけでは、
    // **修正前に書かれてしまった空の下書きが端末に残り続ける**（本文キーが `''`
    // で存在するので上の null 判定を抜ける）。次に保存されるまで直らないので、
    // ここでも落とす。
    return draft.isEmpty ? null : draft;
  }

  /// 添付の記述を読む (#1130)。**読めなければ空**（投げない）。
  ///
  /// ⚠⚠ **1 件が壊れていても本文まで巻き添えにしない。**下書きは前の版が書いた
  /// ものを読むことがあり、ここで投げると `restore` が丸ごと失敗して
  /// **書きかけの本文が戻らなくなる**（呼び出し側は catch して復元を諦める）。
  static List<ComposeDraftAttachment> _readAttachments(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      _reportUnreadableAttachments('format');
      return const [];
    }
    if (decoded is! List) {
      _reportUnreadableAttachments('not_a_list');
      return const [];
    }
    return [
      for (final entry in decoded) ?ComposeDraftAttachment.fromJson(entry),
    ];
  }

  /// 添付の記述が壊れていて、添付を落とした回を残す (#1237)。
  ///
  /// ⚠ 本文を巻き添えにしない判断は変えない。**黙って落とすと、増えても
  /// 気づけない**ので記録だけ足す。⚠ 中身（パス・レイヤの記述）は載せない。
  static void _reportUnreadableAttachments(String kind) {
    unawaited(
      Sentry.captureMessage(
        'compose.draft.attachments_unreadable',
        level: SentryLevel.warning,
        withScope: (scope) {
          scope.setTag('compose.draft.attachments', kind);
          scope.fingerprint = ['compose.draft.attachments_unreadable', kind];
        },
      ),
    );
  }

  Future<bool> _removeAll(
    SharedPreferences prefs,
    String Function(String) key,
  ) async {
    var removed = true;
    for (final base in _allKeys) {
      removed = await prefs.remove(key(base)) && removed;
    }
    return removed;
  }

  /// 保存済みの入力を捨てる（投稿成功・サーバー下書き保存の後）。
  ///
  /// 同じ書きかけを開いている別の画面の [save]（古い本文の書き戻し）は、以降
  /// 無効になる (#969)。⚠ 別の書きかけには触らない (#1480)。
  ///
  /// [discard] は「**このインスタンスの以降の保存も止めるか**」。既定の true は
  /// 投稿成功・サーバー下書き保存向けで、どちらも直後に画面を閉じる。
  ///
  /// ⚠ **画面に留まったまま消す経路は false で呼ぶ (#1008)。**復元の「取消」が
  /// これで、true のままだと [discarded] を戻す手段が無く、`late final` の
  /// ストアを持つその画面の自動保存が**二度と効かない**（取消のあとに書いた
  /// 本文が黙って失われる）。
  /// 完全に永続化できたかを返す。false は「拒まれた書き込みがある」＝ **次の
  /// 起動で消したはずの本文が戻りうる**という意味 (Codex P2 / PR #1013)。
  /// 呼び出し側は観測に残す。投げないのは、投稿成功の直後にも通る経路で、
  /// ここで投げると**投稿は通っているのに失敗と伝える**ことになるため。
  Future<bool> clear({bool discard = true}) =>
      _serialized(() => _clear(discard: discard));

  Future<bool> _clear({required bool discard}) async {
    if (discard) _discarded = true;
    final identity = _identity;
    // ⚠ まだ 1 度も保存も復元もしていないなら、置き場にあるのは別の書きかけ。
    if (identity == null) return true;
    final prefs = await SharedPreferences.getInstance();
    final home = _home(prefs);
    identity.closed = true;
    // この画面に留まるなら、次からは新しい書きかけ (#1008)。
    if (!discard) _identity = null;
    return home == null || await _removeSlot(prefs, home.slot);
  }

  /// アカウント削除時にそのスロットを掃除する (#964)。放っておくと孤児キーが
  /// 溜まり、同じ `@user@host` で入り直したときに他人の書きかけのように見える。
  ///
  /// ⚠ 開いたままの画面が、このあと書き戻さないようにもする。
  static Future<void> clearForAccount(String accountKey) {
    _accountEpochs[accountKey] = (_accountEpochs[accountKey] ?? 0) + 1;
    return _serializedFor(accountKey, () async {
      final prefs = await SharedPreferences.getInstance();
      final slotsOfAccount = _keyFor(slotsKey, accountKey, null);
      // 相手の投稿ごとの置き場と、退避した書きかけも消す (#1480)。
      final slots = prefs.getStringList(slotsOfAccount) ?? const <String>[];
      for (final slot in [null, ...slots]) {
        _owners.remove(_keyFor(textKey, accountKey, slot));
        for (final base in _allKeys) {
          await prefs.remove(_keyFor(base, accountKey, slot));
        }
      }
      await prefs.remove(_keyFor(generationKey, accountKey, null));
      await prefs.remove(slotsOfAccount);
    });
  }
}

/// 1 つの書きかけの身元（[ComposeDraftStore]）。同じ書きかけを開いている画面は
/// 同じものを持つ。
class _DraftIdentity {
  /// 投稿・取消で片づいたか。
  bool closed = false;
}
